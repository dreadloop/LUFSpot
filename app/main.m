//
//  LUFSpot main.m — native macOS drop-target window.
//
//  This is the app's executable. It:
//    * shows a single drop-target window (a file list with a drop overlay),
//    * accepts file/folder drops both on the app icon (NSApplication openFiles:)
//      and inside the window (ReviewModeView),
//    * offers an "Add More\u2026" action for files and folders,
//    * lets the user analyze to preview changes, then normalize them.
//
//  The UI uses AppKit; the Python worker owns audio processing.
//  Worker protocol v4 uses JSON stdin and JSON Lines stdout. Normal completion
//  requires one result or fatal_error; cancellation terminates by signal.
//  Finalization waits for exit and pipe EOFs, with bounded drain/kill deadlines.
//
#import <Cocoa/Cocoa.h>
#ifndef LUFSPOT_BUNDLED_RUNTIME
#define LUFSPOT_BUNDLED_RUNTIME 0
#endif
#import <signal.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <math.h>
#import <limits.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <UserNotifications/UserNotifications.h>
#import <QuartzCore/QuartzCore.h>

static const NSInteger LUFSpotWorkerProtocolVersion = 4;
static const double LUFSpotDefaultTargetLUFS = -14.0;
static const double LUFSpotMinTargetLUFS = -30.0;
static const double LUFSpotMaxTargetLUFS = -5.0;
static const NSInteger LUFSpotTargetDecimalPlaces = 1;
static const NSUInteger LUFSpotMaxEventBytes = 64 * 1024 * 1024;
static const NSUInteger LUFSpotMaxDiagnosticBytes = 64 * 1024;

static BOOL LUFSpotValidWindowFrameRecord(id record) {
    if (![record isKindOfClass:NSString.class]) return NO;
    NSMutableArray<NSString *> *fields = [NSMutableArray array];
    for (NSString *field in [record componentsSeparatedByCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
        if (field.length) [fields addObject:field];
    }
    // AppKit saves the window rectangle followed by its display rectangle.
    if (fields.count != 8) return NO;
    double values[8];
    // Bound finite but unreasonable coordinates as well as NaN and infinity.
    for (NSUInteger index = 0; index < fields.count; index++) {
        NSScanner *scanner = [NSScanner scannerWithString:fields[index]];
        scanner.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        if (![scanner scanDouble:&values[index]] || !scanner.isAtEnd ||
            !isfinite(values[index]) || values[index] < INT_MIN || values[index] > INT_MAX) return NO;
    }
    for (NSUInteger index = 0; index < 8; index += 4) {
        if (values[index + 2] <= 0 || values[index + 3] <= 0) return NO;
        double maxX = values[index] + values[index + 2];
        double maxY = values[index + 1] + values[index + 3];
        if (maxX > INT_MAX || maxY > INT_MAX) return NO;
    }
    return YES;
}

static NSRect LUFSpotConstrainWindowFrame(NSRect frame, NSSize minimum,
                                        NSArray<NSValue *> *visibleFrames) {
    if (!isfinite(frame.origin.x) || !isfinite(frame.origin.y) ||
        !isfinite(frame.size.width) || !isfinite(frame.size.height) ||
        frame.size.width <= 0 || frame.size.height <= 0) return NSZeroRect;
    frame.size.width = MAX(minimum.width, frame.size.width);
    frame.size.height = MAX(minimum.height, frame.size.height);
    NSRect screen = NSZeroRect;
    CGFloat bestArea = -1;
    CGFloat coveredArea = 0;
    for (NSValue *value in visibleFrames) {
        NSRect candidate = value.rectValue;
        if (NSIsEmptyRect(candidate)) continue;
        NSRect overlap = NSIntersectionRect(frame, candidate);
        CGFloat area = NSWidth(overlap) * NSHeight(overlap);
        if (NSContainsRect(candidate, frame)) return frame;
        coveredArea += area;
        if (area > bestArea) { screen = candidate; bestArea = area; }
    }
    if (NSIsEmptyRect(screen)) return frame;
    // AppKit display rectangles do not overlap. Preserve a window that fits
    // across adjacent displays instead of moving it onto just one of them.
    if (coveredArea >= NSWidth(frame) * NSHeight(frame)) return frame;
    frame.size.width = MAX(minimum.width, MIN(frame.size.width, NSWidth(screen)));
    frame.size.height = MAX(minimum.height, MIN(frame.size.height, NSHeight(screen)));
    frame.origin.x = MAX(NSMinX(screen), MIN(frame.origin.x, NSMaxX(screen) - NSWidth(frame)));
    // On a display smaller than the minimum window, keep the title bar reachable.
    frame.origin.y = MIN(NSMaxY(screen) - NSHeight(frame), MAX(frame.origin.y, NSMinY(screen)));
    return frame;
}

// Keep the sign outside editable text, inside the native field bezel and focus ring.
@interface TargetLUFSCell : NSTextFieldCell
@end

@implementation TargetLUFSCell
- (NSRect)magnitudeFrame:(NSRect)frame {
    frame.origin.x += 10;
    frame.size.width -= 10;
    return frame;
}
- (void)drawInteriorWithFrame:(NSRect)frame inView:(NSView *)view {
    [super drawInteriorWithFrame:[self magnitudeFrame:frame] inView:view];
}
- (void)drawWithFrame:(NSRect)frame inView:(NSView *)view {
    [super drawWithFrame:frame inView:view];
    NSDictionary *attributes = @{NSFontAttributeName: self.font,
        NSForegroundColorAttributeName: self.enabled ? self.textColor : NSColor.disabledControlTextColor};
    NSSize size = [@"−" sizeWithAttributes:attributes];
    [@"−" drawInRect:NSMakeRect(NSMinX(frame) + 5, NSMidY(frame) - size.height / 2,
        size.width, size.height) withAttributes:attributes];
}
- (void)editWithFrame:(NSRect)frame inView:(NSView *)view editor:(NSText *)editor
    delegate:(id)delegate event:(NSEvent *)event {
    [super editWithFrame:[self magnitudeFrame:frame] inView:view editor:editor delegate:delegate event:event];
}
- (void)selectWithFrame:(NSRect)frame inView:(NSView *)view editor:(NSText *)editor
    delegate:(id)delegate start:(NSInteger)start length:(NSInteger)length {
    [super selectWithFrame:[self magnitudeFrame:frame] inView:view editor:editor
        delegate:delegate start:start length:length];
}
@end

@interface TargetLUFSField : NSTextField
@end
@implementation TargetLUFSField
+ (Class)cellClass { return TargetLUFSCell.class; }
- (id)accessibilityValue {
    NSString *text = [self.stringValue stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length || [text hasPrefix:@"-"] || [text hasPrefix:@"−"]) return text;
    return [@"-" stringByAppendingString:text];
}
@end

@interface LUFSpotWindow : NSWindow
@property (nonatomic, weak) NSTextField *targetField;
@end
@implementation LUFSpotWindow
- (void)sendEvent:(NSEvent *)event {
    if ((event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeRightMouseDown ||
         event.type == NSEventTypeOtherMouseDown) && self.targetField.currentEditor) {
        NSPoint point = [self.targetField convertPoint:event.locationInWindow fromView:nil];
        if (!NSPointInRect(point, self.targetField.bounds)) [self makeFirstResponder:nil];
    }
    [super sendEvent:event];
}
@end

static NSDictionary *LUFSpotDependencyRequest(void) {
    return @{@"protocol_version": @(LUFSpotWorkerProtocolVersion), @"operation": @"check_dependencies"};
}

// Bounded probes drain both streams while the child runs. Call off the UI thread.
// A completed probe returns stdout even on a nonzero exit; callers check status.
static NSData *LUFSpotRunProbe(NSTask *task, NSData *input, NSTimeInterval timeout,
                               NSUInteger limit) {
    NSPipe *out = [NSPipe pipe], *err = [NSPipe pipe], *in = [NSPipe pipe];
    task.standardOutput = out;
    task.standardError = err;
    task.standardInput = input ? in : [NSFileHandle fileHandleWithNullDevice];
    if (input && fcntl(in.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == -1) return nil;
    NSArray<NSFileHandle *> *handles = @[out.fileHandleForReading, err.fileHandleForReading];
    for (NSFileHandle *handle in handles) {
        int fd = handle.fileDescriptor;
        int flags = fcntl(fd, F_GETFL);
        if (flags == -1 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) == -1) return nil;
    }
    if (![task launchAndReturnError:nil]) return nil;
    BOOL failed = NO;
    @try {
        if (input) [in.fileHandleForWriting writeData:input];
    } @catch (NSException *exception) {
        (void)exception;
        failed = YES;
    }
    [in.fileHandleForWriting closeFile];
    NSMutableData *output = [NSMutableData data];
    NSUInteger total = 0;
    BOOL eof[2] = {NO, NO};
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + timeout;
    while (!failed) {
        for (NSUInteger i = 0; i < 2; i++) {
            if (eof[i]) continue;
            char bytes[8192];
            ssize_t count = read(handles[i].fileDescriptor, bytes, sizeof(bytes));
            if (count > 0) {
                total += (NSUInteger)count;
                if (total > limit) { failed = YES; break; }
                if (i == 0) [output appendBytes:bytes length:(NSUInteger)count];
            } else if (count == 0) {
                eof[i] = YES;
            } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                failed = YES;
            }
        }
        if (!task.running && eof[0] && eof[1]) break;
        if (NSProcessInfo.processInfo.systemUptime >= deadline) { failed = YES; break; }
        [NSThread sleepForTimeInterval:0.001];
    }
    if (failed && task.running) kill(task.processIdentifier, SIGKILL);
    for (NSFileHandle *handle in handles) [handle closeFile];
    if (failed) {
        // NSTask reaps its child. Give it a bounded interval to observe the
        // forced exit, without an unbounded waitUntilExit on a stuck process.
        NSTimeInterval reapDeadline = NSProcessInfo.processInfo.systemUptime + 1.0;
        while (task.running && NSProcessInfo.processInfo.systemUptime < reapDeadline) {
            [NSThread sleepForTimeInterval:0.001];
        }
    }
    return failed ? nil : output;
}

static BOOL LUFSpotProbeSucceeded(NSTask *task, NSData *output) {
    return output != nil && !task.running &&
        task.terminationReason == NSTaskTerminationReasonExit && task.terminationStatus == 0;
}

static NSString *LUFSpotDependencyFailure(NSTask *task, NSData *output) {
    NSString *text = output ? [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding] : nil;
    NSDictionary *terminal = nil;
    NSUInteger terminals = 0;
    BOOL valid = text != nil;
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        if (!line.length) continue;
        id event = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if (![event isKindOfClass:NSDictionary.class] || terminals ||
            ![event[@"protocol_version"] isEqual:@(LUFSpotWorkerProtocolVersion)] ||
            ![event[@"operation"] isEqual:@"check_dependencies"]) { valid = NO; break; }
        if ([event[@"type"] isEqual:@"result"] || [event[@"type"] isEqual:@"fatal_error"]) {
            terminal = event;
            terminals++;
        }
    }
    if (valid && terminals == 1) {
        if (LUFSpotProbeSucceeded(task, output) && [terminal[@"type"] isEqual:@"result"] &&
            [terminal[@"ok"] isEqual:@YES]) return nil;
        if ([terminal[@"type"] isEqual:@"fatal_error"] &&
            [terminal[@"error"] isKindOfClass:NSString.class] && [terminal[@"error"] length]) {
            return terminal[@"error"];
        }
    }
    return @"The dependency check failed, timed out, or returned an invalid response.";
}

// ---------------------------------------------------------------------------
#pragma mark - Shared pasteboard helpers
// ---------------------------------------------------------------------------

static inline NSArray<NSURL *> *LUFSpotFileURLsFromPasteboard(NSPasteboard *pb) {
    return [pb readObjectsForClasses:@[[NSURL class]]
                            options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
}

static inline BOOL LUFSpotHasUsableContent(NSPasteboard *pb) {
    for (NSURL *url in LUFSpotFileURLsFromPasteboard(pb)) {
        NSString *path = url.path;
        BOOL isDir = NO;
        [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir];
        if (isDir) return YES;
        if ([[path pathExtension].lowercaseString isEqualToString:@"mp3"]) return YES;
    }
    return NO;
}

// ---------------------------------------------------------------------------
#pragma mark - Drop overlay (subtle overlay shown over the file list on hover)
// ---------------------------------------------------------------------------

@interface DropOverlayView : NSView
@property (nonatomic, strong) NSVisualEffectView *effect;
@property (nonatomic, strong) NSImageView *glyph;
@property (nonatomic, strong) NSTextField *label;
@property (nonatomic, assign, getter=isHighlighted) BOOL highlighted;
@end

@implementation DropOverlayView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.hidden = YES;
        self.wantsLayer = YES;

        // Blurred, rounded background — no opaque fill, so the list stays
        // faintly visible and it reads well in light and dark mode.
        _effect = [[NSVisualEffectView alloc] initWithFrame:self.bounds];
        _effect.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        _effect.blendingMode = NSVisualEffectBlendingModeWithinWindow;
        _effect.material = NSVisualEffectMaterialPopover;
        _effect.state = NSVisualEffectStateActive;
        _effect.wantsLayer = YES;
        _effect.layer.cornerRadius = 14;
        _effect.layer.masksToBounds = YES;
        // Border is off by default; only shown during an active drag
        // (see -setHighlighted:). Keeps the empty-state overlay unbordered.
        _effect.layer.borderWidth = 0.0;
        _effect.layer.borderColor = [[NSColor controlAccentColor] colorWithAlphaComponent:0.9].CGColor;
        [self addSubview:_effect];

        // Classic dropzone glyph: a tray with a downward arrow.
        NSImage *img = [NSImage imageWithSystemSymbolName:@"tray.and.arrow.down.fill"
                                 accessibilityDescription:nil];
        _glyph = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _glyph.image = img;
        _glyph.imageScaling = NSImageScaleProportionallyUpOrDown;
        if (@available(macOS 11.0, *)) {
            _glyph.contentTintColor = [NSColor controlAccentColor];
        }
        [_effect addSubview:_glyph];

        _label = [NSTextField labelWithString:@"Drop MP3 files or folders here"];
        [_label setFont:[NSFont systemFontOfSize:15 weight:NSFontWeightMedium]];
        [_label setTextColor:[NSColor labelColor]];
        [_label setAlignment:NSTextAlignmentCenter];
        [_label setBordered:NO];
        [_label setDrawsBackground:NO];
        [_effect addSubview:_label];
    }
    return self;
}
- (BOOL)isOpaque { return NO; }

// The accent border is shown only during an active drag, so the persistent
// empty-state overlay stays unbordered.
- (void)setHighlighted:(BOOL)highlighted {
    if (highlighted == _highlighted) return;
    _highlighted = highlighted;
    _effect.layer.borderWidth = highlighted ? 2.0 : 0.0;
}

- (void)layout {
    [super layout];
    [_label sizeToFit];
    CGFloat glyphSize = 56, gap = 12;
    CGFloat totalH = glyphSize + gap + _label.frame.size.height;
    CGFloat cx = NSMidX(self.bounds);
    CGFloat top = NSMidY(self.bounds) + totalH/2 - glyphSize;
    _glyph.frame = NSMakeRect(cx - glyphSize/2, top, glyphSize, glyphSize);
    CGFloat lw = MIN(_label.frame.size.width, self.bounds.size.width - 24);
    _label.frame = NSMakeRect(cx - lw/2, top - gap - _label.frame.size.height, lw, _label.frame.size.height);
}
@end


// ---------------------------------------------------------------------------
#pragma mark - Review mode view (drop target hosting the list + overlay)
// ---------------------------------------------------------------------------

@class ReviewModeView;

@interface ReviewModeView : NSView
@property (nonatomic, assign) BOOL highlight;
@property (nonatomic, assign) BOOL cachedDragResult;
@property (nonatomic, assign) BOOL listIsEmpty;
@property (nonatomic, assign) BOOL acceptsImports;
@property (nonatomic, strong) DropOverlayView *dropOverlay;
@property (nonatomic, copy) void (^onDrop)(NSArray<NSString *> *);
@end

@implementation ReviewModeView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.acceptsImports = YES;
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    }
    return self;
}
- (BOOL)isOpaque { return NO; }

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    if (self.acceptsImports && LUFSpotHasUsableContent([sender draggingPasteboard])) {
        self.cachedDragResult = YES;
        self.dropOverlay.hidden = NO;
        self.dropOverlay.highlighted = YES;
        // Announce drop zone activation for VoiceOver
        NSDictionary *announcement = @{NSAccessibilityAnnouncementKey: @"Drop MP3 files or folders here"};
        [[NSNotificationCenter defaultCenter] postNotificationName:NSAccessibilityAnnouncementRequestedNotification
                                                            object:self.dropOverlay
                                                          userInfo:announcement];
        return NSDragOperationCopy;
    }
    self.cachedDragResult = NO;
    return NSDragOperationNone;
}
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    return self.acceptsImports && self.cachedDragResult ? NSDragOperationCopy : NSDragOperationNone;
}
- (void)draggingExited:(id)sender {
    self.cachedDragResult = NO;
    self.dropOverlay.highlighted = NO;
    // Keep the overlay visible when the list is empty — it is the empty state.
    self.dropOverlay.hidden = self.listIsEmpty ? NO : YES;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    if (!self.acceptsImports) return NO;
    self.cachedDragResult = NO;
    self.dropOverlay.highlighted = NO;
    self.dropOverlay.hidden = self.listIsEmpty ? NO : YES;
    NSArray<NSURL *> *urls = LUFSpotFileURLsFromPasteboard([sender draggingPasteboard]);
    if (urls.count && self.onDrop) {
        NSMutableArray *paths = [NSMutableArray arrayWithCapacity:urls.count];
        for (NSURL *url in urls) [paths addObject:url.path];
        self.onDrop(paths);
    }
    return YES;
}
@end


// ---------------------------------------------------------------------------
#pragma mark - File entry (one per row in the table)
// ---------------------------------------------------------------------------

@interface FileEntry : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *contentRoot;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *lufs;
@property (nonatomic, copy) NSString *truePeak;
@property (nonatomic, copy) NSString *gain;
@property (nonatomic, copy) NSString *status;
@property (nonatomic, copy) NSString *outputPath;
@property (nonatomic, copy) NSString *publishedOutputPath;
@property (nonatomic, strong) NSNumber *publishedTargetLUFS;
@property (nonatomic, copy) NSString *reason;
@property (nonatomic, copy) NSString *warnings;
@property (nonatomic, copy) NSString *resultingLufs;
@property (nonatomic, copy) NSString *resultingTruePeak;
@property (nonatomic, assign) BOOL analyzed;
@end

@implementation FileEntry
+ (instancetype)withPath:(NSString *)path {
    FileEntry *e = [[FileEntry alloc] init];
    e.path = path;
    e.contentRoot = path.stringByDeletingLastPathComponent;
    e.name = [path lastPathComponent];
    e.lufs = @"";
    e.truePeak = @"";
    e.gain = @"";
    e.status = @"";
    e.outputPath = @"";
    e.publishedOutputPath = @"";
    e.reason = @"";
    e.warnings = @"";
    e.resultingLufs = @"";
    e.resultingTruePeak = @"";
    e.analyzed = NO;
    return e;
}
@end


static NSString *LUFSpotStatusLabel(NSString *status) {
    static NSDictionary<NSString *, NSString *> *labels;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        labels = @{
            @"READY": @"Ready", @"CAP_READY": @"Ready (peak-limited)",
            @"CAP_NORMAL": @"Boost unavailable (no copy)", @"NORMAL": @"Already normal (no copy)",
            @"NORMALIZED": @"Normalized", @"CAP_NORMALIZED": @"Normalized (peak-limited)",
            @"ALREADY_CAP_NORMAL": @"Boost unavailable (no copy)",
            @"ALREADY_NORMAL": @"Already normal (no copy)",
            @"processing": @"Processing", @"FAILED": @"Failed", @"SKIPPED_NOT_MP3": @"Skipped (not MP3)",
            @"SKIPPED_NOT_FOUND": @"Skipped (missing)"
        };
    });
    return labels[status] ?: status ?: @"Unknown";
}

static NSString *LUFSpotFileCount(NSUInteger count) {
    return [NSString stringWithFormat:@"%lu %@", (unsigned long)count, count == 1 ? @"file" : @"files"];
}

static CGFloat LUFSpotMeasurementColumnWidth(NSTableColumn *column, NSString *sample) {
    NSTextFieldCell *cell = [column.dataCell copy];
    cell.stringValue = sample;
    // Native cell sizes include their drawing insets. Keep a little rounding room.
    return ceil(MAX(column.headerCell.cellSize.width, cell.cellSize.width)) + 2;
}

static NSString *LUFSpotJoinSentences(NSString *first, NSString *second) {
    NSString *text = [first stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length) return second ?: @"";
    if (!second.length) return text;
    if ([text rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@".!?…"]
        options:NSBackwardsSearch range:NSMakeRange(text.length - 1, 1)].location == NSNotFound)
        text = [text stringByAppendingString:@"."];
    return [text stringByAppendingFormat:@" %@", second];
}

static NSString *LUFSpotErrorWithDiagnostics(NSString *message, NSString *diagnostics) {
    NSMutableSet<NSString *> *explanations = [NSMutableSet set];
    for (NSString *line in [message componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet])
        [explanations addObject:[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
    NSMutableArray<NSString *> *details = [NSMutableArray array];
    for (NSString *line in [diagnostics componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *detail = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        // The worker repeats its fatal error on stderr with this diagnostic prefix.
        NSString *comparable = [detail hasPrefix:@"worker failure: "] ? [detail substringFromIndex:16] : detail;
        if (detail.length && ![explanations containsObject:comparable] && ![details containsObject:detail])
            [details addObject:detail];
    }
    return details.count ? [message stringByAppendingFormat:@"\n\n%@", [details componentsJoinedByString:@"\n"]] : message;
}

static NSString *LUFSpotStatusMessage(FileEntry *entry) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSString *label = LUFSpotStatusLabel(entry.status);
    if (label.length) [parts addObject:label];
    if (entry.reason.length) [parts addObject:entry.reason];
    if (entry.warnings.length && ![entry.warnings isEqualToString:entry.reason]) {
        [parts addObject:entry.warnings];
    }
    return [parts componentsJoinedByString:@" — "];
}

static NSArray<NSString *> *LUFSpotStatusOrder(void) {
    return @[@"READY", @"CAP_READY", @"CAP_NORMAL", @"NORMAL", @"NORMALIZED",
             @"CAP_NORMALIZED", @"ALREADY_CAP_NORMAL", @"ALREADY_NORMAL",
             @"SKIPPED_NOT_MP3", @"SKIPPED_NOT_FOUND", @"FAILED"];
}

static BOOL LUFSpotValidResultRow(NSDictionary *row, NSString *operation) {
    NSArray<NSString *> *statuses;
    if ([operation isEqualToString:@"analyze"]) {
        statuses = @[@"READY", @"CAP_READY", @"CAP_NORMAL", @"NORMAL",
                     @"SKIPPED_NOT_MP3", @"SKIPPED_NOT_FOUND", @"FAILED"];
    } else if ([operation isEqualToString:@"normalize"]) {
        statuses = @[@"NORMALIZED", @"CAP_NORMALIZED", @"ALREADY_CAP_NORMAL", @"ALREADY_NORMAL",
                     @"SKIPPED_NOT_MP3", @"SKIPPED_NOT_FOUND", @"FAILED"];
    } else {
        return NO;
    }
    for (id value in row.allValues) {
        if (![value isKindOfClass:NSString.class]) return NO;
    }
    NSString *status = row[@"status"];
    if (!status.length || ![statuses containsObject:status]) return NO;
    if ([status isEqualToString:@"NORMALIZED"] || [status isEqualToString:@"CAP_NORMALIZED"]) {
        NSString *output = row[@"output_path"];
        if (!output.length || !output.isAbsolutePath) return NO;
    }
    return YES;
}

static BOOL LUFSpotValidCounts(NSDictionary *event) {
    for (NSString *key in @[@"current", @"total"]) {
        id value = event[key];
        if (![value isKindOfClass:NSNumber.class] ||
            CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return NO;
        double number = [value doubleValue];
        if (!isfinite(number) || number < 1 || number != floor(number) || number >= (double)NSUIntegerMax) return NO;
    }
    return [event[@"current"] doubleValue] <= [event[@"total"] doubleValue];
}

static BOOL LUFSpotValidProgress(NSDictionary *event) {
    return LUFSpotValidCounts(event) &&
        [event[@"status"] isKindOfClass:NSString.class] &&
        [event[@"status"] isEqualToString:@"processing"] &&
        (!event[@"file"] || [event[@"file"] isKindOfClass:NSString.class]);
}

// ---------------------------------------------------------------------------
#pragma mark - AppDelegate
// ---------------------------------------------------------------------------

@interface LUFSpotTableView : NSTableView
@property (nonatomic, copy) NSMenu *(^rowMenu)(NSEvent *);
@end
@implementation LUFSpotTableView
- (NSMenu *)menuForEvent:(NSEvent *)event {
    return self.rowMenu ? self.rowMenu(event) : [super menuForEvent:event];
}
@end

@interface AppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, UNUserNotificationCenterDelegate, NSMenuItemValidation>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSMutableArray *pendingFiles;

// Review mode views
@property (nonatomic, strong) ReviewModeView *reviewModeView;
@property (nonatomic, strong) NSScrollView *scrollView;
@property (nonatomic, strong) NSTableView *tableView;
@property (nonatomic, strong) NSSegmentedControl *filterControl;
@property (nonatomic, strong) NSButton *settingsBtn;
    @property (nonatomic, strong) NSButton *removeBtn;
    @property (nonatomic, strong) NSButton *addMoreBtn;
@property (nonatomic, strong) NSButton *dryRunBtn;
@property (nonatomic, strong) NSButton *dryRunSelectedBtn;
@property (nonatomic, strong) NSButton *applyBtn;
@property (nonatomic, strong) NSButton *applySelectedBtn;
@property (nonatomic, strong) NSTextField *selectionLabel;
@property (nonatomic, strong) NSButton *openOutputBtn;
@property (nonatomic, strong) NSButton *cancelBtn;
@property (nonatomic, strong) NSProgressIndicator *spinner;
@property (nonatomic, strong) NSProgressIndicator *progressBar;
@property (nonatomic, strong) NSTextField *statusLabel;

// Main-window normalization target
@property (nonatomic, strong) NSTextField *targetField;
@property (nonatomic, strong) NSTextField *targetLabel;
@property (nonatomic, strong) NSTextField *targetUnit;
@property (nonatomic, strong) NSTextField *targetErrorLabel;
@property (nonatomic, strong) NSUserDefaults *targetDefaults;
@property (nonatomic, assign) double targetLUFS;
@property (nonatomic, assign) BOOL targetInputValid;
@property (nonatomic, assign) BOOL targetPreviewStale;

// Data
    @property (nonatomic, strong) NSMutableArray<FileEntry *> *fileList;
    @property (nonatomic, strong) NSMutableArray<FileEntry *> *filteredFileList;
    @property (nonatomic, strong) NSMutableSet<NSString *> *pathSet;
    @property (nonatomic, strong) NSMutableSet *fileIdentitySet;
    @property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *pathIndex;
    @property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *filteredPathIndex;
    @property (nonatomic, assign) BOOL dryRunDone;
    @property (nonatomic, assign) BOOL applyDone;
    @property (nonatomic, copy) NSString *lastApplySummary;
    @property (nonatomic, copy) NSString *outputRoot;
    @property (nonatomic, assign) NSInteger filterMode; // 0=All, 1=Failures, 2=Ready

    // Settings
    @property (nonatomic, copy) NSString *defaultOutputDirectory;
    @property (nonatomic, assign) BOOL askBeforeApply;
    @property (nonatomic, assign) BOOL showNotifications;
    @property (nonatomic, strong) NSWindow *settingsWindow;
    @property (nonatomic, strong) NSTextField *settingsDirPathLabel;
    @property (nonatomic, strong) NSButton *settingsAskCheckbox;
    @property (nonatomic, strong) NSButton *settingsNotificationsCheckbox;

    // Streaming task support
    @property (nonatomic, strong) NSTask *activeTask;
    @property (nonatomic, strong) NSMutableData *taskOutputBuffer;
    @property (nonatomic, strong) NSMutableData *taskErrorBuffer;
    @property (nonatomic, assign) BOOL activeTaskIsDryRun;
    @property (nonatomic, copy) NSString *applySummary;
    @property (nonatomic, copy) NSString *applyOutputPath;
    @property (nonatomic, copy) NSString *applyReportPath;
    @property (nonatomic, strong) NSMutableDictionary *analysisCache;
    @property (nonatomic, assign) BOOL operationInProgress;
    @property (nonatomic, strong) NSMutableArray<NSDictionary *> *deferredImports;
    @property (nonatomic, assign) CGFloat maximumStatusWidth;
    @property (nonatomic, copy) NSString *activeOperation;
    @property (nonatomic, copy) NSArray<NSString *> *activeRequestPaths;
    @property (nonatomic, copy) NSSet<NSString *> *activeRequestPathSet;
    @property (nonatomic, strong) NSMutableSet<NSString *> *completedRequestPaths;
    @property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *batchResultStatuses;
    @property (nonatomic, copy) NSSet<NSString *> *unprocessedRequestPaths;
    @property (nonatomic, copy) NSString *workerProtocolError;
    @property (nonatomic, assign) BOOL terminalEventReceived;
    @property (nonatomic, assign) BOOL terminalEventWasFatal;
    @property (nonatomic, assign) BOOL stdoutEOF;
    @property (nonatomic, assign) BOOL stderrEOF;
    @property (nonatomic, assign) BOOL processTerminated;
    @property (nonatomic, strong) NSTask *terminatedTask;
    @property (nonatomic, assign) BOOL terminationPending;
    @property (nonatomic, assign) BOOL cancellationRequested;
    @property (nonatomic, assign) NSUInteger workerLaunchGeneration;
    @end

@implementation AppDelegate

- (instancetype)init {
    self = [super init];
    if (self) {
        _targetLUFS = LUFSpotDefaultTargetLUFS;
        _targetInputValid = YES;
        _targetDefaults = [NSUserDefaults standardUserDefaults];
    }
    return self;
}

static BOOL LUFSpotValidTarget(double value) {
    double scale = pow(10, LUFSpotTargetDecimalPlaces);
    return isfinite(value) && value >= LUFSpotMinTargetLUFS && value <= LUFSpotMaxTargetLUFS &&
        fabs(value * scale - round(value * scale)) <= 1e-9;
}

static double LUFSpotCanonicalTarget(double value) {
    double scale = pow(10, LUFSpotTargetDecimalPlaces);
    return round(value * scale) / scale;
}

static NSString *LUFSpotTargetRangeHelp(void) {
    return [NSString stringWithFormat:@"Target: -%g to -%g LUFS, with up to one decimal place.",
        -LUFSpotMinTargetLUFS, -LUFSpotMaxTargetLUFS];
}

- (void)loadTargetPreference {
    id saved = [self.targetDefaults objectForKey:@"LUFSpotTargetLUFS"];
    BOOL numeric = [saved isKindOfClass:[NSNumber class]] &&
        CFGetTypeID((__bridge CFTypeRef)saved) != CFBooleanGetTypeID();
    self.targetLUFS = numeric && LUFSpotValidTarget([saved doubleValue]) ?
        LUFSpotCanonicalTarget([saved doubleValue]) : LUFSpotDefaultTargetLUFS;
    self.targetInputValid = YES;
}

- (NSString *)targetMagnitudeString {
    return [NSString stringWithFormat:@"%g", -self.targetLUFS];
}

- (NSString *)targetInputError:(double *)value {
    if (!self.targetField) { *value = self.targetLUFS; return nil; }
    NSString *text = [self.targetField.stringValue stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    // Accept a single pasted sign while keeping the committed field magnitude-only.
    if ([text hasPrefix:@"-"] || [text hasPrefix:@"−"]) text = [text substringFromIndex:1];
    if (!text.length) return @"Enter a target loudness.";
    static NSRegularExpression *pattern;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        pattern = [NSRegularExpression regularExpressionWithPattern:
            @"^[0-9]+(?:[.,][0-9]+)?$" options:0 error:nil];
    });
    if ([pattern numberOfMatchesInString:text options:0 range:NSMakeRange(0, text.length)] != 1)
        return @"Enter a valid number.";
    double target = -[[text stringByReplacingOccurrencesOfString:@"," withString:@"."] doubleValue];
    // Resolve range first, even when the same input also has excessive precision.
    if (!isfinite(target) || target < LUFSpotMinTargetLUFS || target > LUFSpotMaxTargetLUFS)
        return [NSString stringWithFormat:@"Target must be between %g and %g LUFS.",
            LUFSpotMinTargetLUFS, LUFSpotMaxTargetLUFS];
    NSRange separator = [text rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithCharactersInString:@".,"]];
    if (separator.location != NSNotFound && text.length - separator.location - 1 >
        (NSUInteger)LUFSpotTargetDecimalPlaces)
        return @"Use up to one decimal place.";
    *value = LUFSpotCanonicalTarget(target);
    return nil;
}

- (BOOL)readTargetInput:(double *)value {
    return [self targetInputError:value] == nil;
}

- (void)updateTargetValidation {
    double value;
    NSString *previousError = self.targetErrorLabel.stringValue;
    NSString *error = [self targetInputError:&value];
    self.targetInputValid = error == nil;
    self.targetErrorLabel.stringValue = error ?: @"";
    self.targetField.accessibilityHelp = error ?: [LUFSpotTargetRangeHelp()
        stringByAppendingString:@" Enter a value from 5 to 30. A minus sign is optional."];
    if (error && ![previousError isEqualToString:error] && self.targetField.window.isVisible) {
        NSAccessibilityPostNotificationWithUserInfo(self.targetField,
            NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey: error,
              NSAccessibilityPriorityKey: @(NSAccessibilityPriorityHigh)});
    }
    [self updateNormalizationControls];
}

- (BOOL)isReadyEntry:(FileEntry *)entry {
    return [entry.status isEqualToString:@"READY"] || [entry.status isEqualToString:@"CAP_READY"];
}

- (NSSet<NSString *> *)selectedInputPaths {
    NSMutableSet *paths = [NSMutableSet set];
    [self.tableView.selectedRowIndexes enumerateIndexesUsingBlock:^(NSUInteger index, BOOL *stop) {
        (void)stop;
        if (index < self.filteredFileList.count) [paths addObject:self.filteredFileList[index].path];
    }];
    return paths;
}

- (NSArray<NSString *> *)readyInputPathsSelectedOnly:(BOOL)selectedOnly {
    NSSet *selected = selectedOnly ? [self selectedInputPaths] : nil;
    NSMutableArray *paths = [NSMutableArray array];
    for (FileEntry *entry in self.fileList) {
        if ([self isReadyEntry:entry] && (!selectedOnly || [selected containsObject:entry.path]))
            [paths addObject:entry.path];
    }
    return paths;
}

- (void)updateNormalizationControls {
    if (self.operationInProgress) {
        self.applyBtn.enabled = NO;
        self.applySelectedBtn.enabled = NO;
        self.dryRunBtn.enabled = NO;
        self.dryRunSelectedBtn.enabled = NO;
        // Readiness changes during a batch. Show only the live selection count
        // rather than rescan the file list for every streamed result.
        self.selectionLabel.stringValue = [NSString stringWithFormat:@"%lu selected",
            (unsigned long)[self selectedInputPaths].count];
        return;
    }
    NSSet *selected = [self selectedInputPaths];
    self.dryRunBtn.enabled = self.targetInputValid && self.fileList.count > 0;
    self.dryRunSelectedBtn.enabled = self.targetInputValid && selected.count > 0;
    NSUInteger ready = [self readyInputPathsSelectedOnly:NO].count;
    NSUInteger selectedReady = [self readyInputPathsSelectedOnly:YES].count;
    BOOL previewValid = self.targetInputValid && self.dryRunDone && !self.targetPreviewStale;
    self.applyBtn.enabled = previewValid && ready > 0;
    self.applySelectedBtn.enabled = previewValid && selectedReady > 0;
    self.selectionLabel.stringValue = [NSString stringWithFormat:@"%lu selected, %lu ready",
        (unsigned long)selected.count, (unsigned long)(previewValid ? selectedReady : 0)];
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    (void)notification;
    [self updateNormalizationControls];
}

- (BOOL)commitTargetInput {
    if (self.operationInProgress) return NO;
    [self updateTargetValidation];
    if (!self.targetInputValid) return NO;
    double value;
    if (![self readTargetInput:&value]) return NO;
    if (value != LUFSpotCanonicalTarget(self.targetLUFS)) {
        self.targetLUFS = value;
        [self.targetDefaults setDouble:value forKey:@"LUFSpotTargetLUFS"];
        self.targetPreviewStale = self.fileList.count > 0;
        self.dryRunDone = NO;
        self.applyDone = NO;
        self.lastApplySummary = nil;
        for (FileEntry *entry in self.fileList) {
            [self clearPreviewForEntry:entry reason:@""];
        }
        [self updateFilteredFileList];
        [self updateStatusForCount];
    }
    self.targetField.stringValue = [self targetMagnitudeString];
    [self updateTargetValidation];
    return YES;
}

- (void)targetEdited:(id)sender {
    (void)sender;
    [self commitTargetInput];
}

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == self.targetField) [self updateTargetValidation];
}

- (void)controlTextDidEndEditing:(NSNotification *)notification {
    if (notification.object == self.targetField) [self commitTargetInput];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView
    doCommandBySelector:(SEL)command {
    (void)textView;
    if (control != self.targetField) return NO;
    if (command == @selector(cancelOperation:)) {
        self.targetField.stringValue = [self targetMagnitudeString];
        [self updateTargetValidation];
        [self.window makeFirstResponder:self.tableView];
        return YES;
    }
    if (command == @selector(insertNewline:)) {
        if ([self commitTargetInput]) [self.window makeFirstResponder:self.tableView];
        return YES;
    }
    return NO;
}

// ---------------------------------------------------------------------------
#pragma mark - Tooling helpers
// ---------------------------------------------------------------------------

- (NSString *)findPython {
#if LUFSPOT_BUNDLED_RUNTIME
    NSString *contents = NSBundle.mainBundle.bundlePath;
    contents = [contents stringByAppendingPathComponent:@"Contents"];
    NSMutableArray<NSString *> *cands = [NSMutableArray arrayWithObject:
        [contents stringByAppendingPathComponent:@"Frameworks/Python.framework/Versions/Current/bin/python3"]];
#else
    NSMutableArray<NSString *> *cands = [NSMutableArray arrayWithArray:
        @[@"/opt/homebrew/bin/python3", @"/usr/local/bin/python3", @"/usr/bin/python3"]];
    for (NSString *dir in [[[[NSProcessInfo processInfo] environment] objectForKey:@"PATH"]
                               componentsSeparatedByString:@":"]) {
        if (dir.length) [cands addObject:[dir stringByAppendingPathComponent:@"python3"]];
    }
#endif

    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 10.0;
    for (NSString *candidate in cands) {
        if (NSProcessInfo.processInfo.systemUptime >= deadline) break;
        NSString *path = [candidate stringByStandardizingPath];
        if ([seen containsObject:path] ||
            ![[NSFileManager defaultManager] isExecutableFileAtPath:path]) continue;
        [seen addObject:path];

        NSTask *probe = [[NSTask alloc] init];
        probe.executableURL = [NSURL fileURLWithPath:path];
        probe.arguments = @[@"-I", @"-B", @"-c", @"import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)"];
        probe.environment = [self workerEnvironment];
        NSData *output = LUFSpotRunProbe(probe, nil, 2.0, LUFSpotMaxDiagnosticBytes);
        if (LUFSpotProbeSucceeded(probe, output)) return path;
    }
    return nil;
}

- (NSString *)workerScript {
    return [[[NSBundle mainBundle] resourcePath]
            stringByAppendingPathComponent:@"lufspot/lufspot_worker.py"];
}

- (NSArray<NSString *> *)workerArguments {
#if LUFSPOT_BUNDLED_RUNTIME
    return @[@"-I", @"-B", [self workerScript]];
#else
    return @[[self workerScript]];
#endif
}

- (NSDictionary<NSString *, NSString *> *)workerEnvironment {
    NSMutableDictionary *environment = [NSProcessInfo.processInfo.environment mutableCopy];
#if LUFSPOT_BUNDLED_RUNTIME
    for (NSString *key in environment.allKeys) {
        if ([key hasPrefix:@"PYTHON"] || [key hasPrefix:@"DYLD_"]) {
            [environment removeObjectForKey:key];
        }
    }
    environment[@"PATH"] = @"/usr/bin:/bin";
    environment[@"LUFSPOT_BUNDLED_RUNTIME"] = @"1";
#else
    [environment removeObjectForKey:@"LUFSPOT_BUNDLED_RUNTIME"];
#endif
    environment[@"PYTHONDONTWRITEBYTECODE"] = @"1";
    return environment;
}

- (void)checkDependenciesOnLaunch {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *py = [weakSelf findPython];
        NSString *failure = nil;
        if (!py.length) {
            failure = @"Python 3.10 or newer was not found or did not respond.";
        } else {
            NSTask *task = [NSTask new];
            task.executableURL = [NSURL fileURLWithPath:py];
            task.arguments = [weakSelf workerArguments];
            task.environment = [weakSelf workerEnvironment];
            NSData *request = [NSJSONSerialization dataWithJSONObject:LUFSpotDependencyRequest() options:0 error:nil];
            NSData *output = LUFSpotRunProbe(task, request, 15.0, LUFSpotMaxDiagnosticBytes);
            failure = LUFSpotDependencyFailure(task, output);
        }
        if (failure) dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf showSetupAlertWithError:failure];
        });
    });
}

- (void)showSetupAlertWithError:(NSString *)error {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"LUFSpot setup required";
#if LUFSPOT_BUNDLED_RUNTIME
    alert.messageText = @"LUFSpot could not start";
    alert.informativeText = [NSString stringWithFormat:
        @"%@\n\nLUFSpot could not verify its bundled components. Replace the app with a complete copy or rebuild it.", error];
#else
    alert.informativeText = [NSString stringWithFormat:
        @"%@\n\nIn the downloaded LUFSpot folder, run ./setup.sh in Terminal, then reopen the app.", error];
#endif
    alert.alertStyle = NSAlertStyleWarning;
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

// ---------------------------------------------------------------------------
#pragma mark - App lifecycle
// ---------------------------------------------------------------------------

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    // Register default settings
    NSString *defaultDesktop = [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"];
    NSDictionary *defaults = @{
        @"LUFSpotDefaultOutputDirectory": defaultDesktop,
        @"LUFSpotAskBeforeApply": @NO,
        @"LUFSpotShowNotifications": @NO
    };
    [[NSUserDefaults standardUserDefaults] registerDefaults:defaults];
    
    // Load settings
    self.defaultOutputDirectory = [[NSUserDefaults standardUserDefaults] stringForKey:@"LUFSpotDefaultOutputDirectory"];
    if (!self.defaultOutputDirectory.length) {
        self.defaultOutputDirectory = defaultDesktop;
        [[NSUserDefaults standardUserDefaults] setObject:defaultDesktop forKey:@"LUFSpotDefaultOutputDirectory"];
    }
    self.askBeforeApply = [[NSUserDefaults standardUserDefaults] boolForKey:@"LUFSpotAskBeforeApply"];
    self.showNotifications = [[NSUserDefaults standardUserDefaults] boolForKey:@"LUFSpotShowNotifications"];
    
    [self loadTargetPreference];
    if (self.showNotifications) [self setupNotifications];
    [self buildMenu];
    [self buildWindow];
    
    // Check for required dependencies on launch
    [self checkDependenciesOnLaunch];
    
    if (self.pendingFiles.count) {
        NSArray *p = [self.pendingFiles copy];
        self.pendingFiles = nil;
        [self addFiles:p];
    }
}

- (void)setupNotifications {
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    center.delegate = self;
    [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound
                          completionHandler:^(BOOL granted, NSError * _Nullable error) {
        (void)error;
        if (!granted) {
            NSLog(@"LUFSpot: Notification permission denied");
        }
    }];
    UNNotificationAction *openFolderAction = [UNNotificationAction actionWithIdentifier:@"OPEN_FOLDER"
        title:@"Open Output Folder" options:UNNotificationActionOptionForeground];
    UNNotificationAction *openReportAction = [UNNotificationAction actionWithIdentifier:@"OPEN_REPORT"
        title:@"Open Report" options:UNNotificationActionOptionForeground];
    UNNotificationAction *showAppAction = [UNNotificationAction actionWithIdentifier:@"SHOW_APP"
        title:@"Show App" options:UNNotificationActionOptionForeground];
    UNNotificationAction *applyAction = [UNNotificationAction actionWithIdentifier:@"DO_APPLY"
        title:@"Normalize All" options:UNNotificationActionOptionForeground];
    UNNotificationCategory *applyCategory = [UNNotificationCategory categoryWithIdentifier:@"APPLY_COMPLETE"
        actions:@[showAppAction, openFolderAction, openReportAction] intentIdentifiers:@[] options:UNNotificationCategoryOptionCustomDismissAction];
    UNNotificationCategory *dryRunCategory = [UNNotificationCategory categoryWithIdentifier:@"DRY_RUN_COMPLETE"
        actions:@[showAppAction, applyAction] intentIdentifiers:@[] options:UNNotificationCategoryOptionCustomDismissAction];
    [center setNotificationCategories:[NSSet setWithObjects:applyCategory, dryRunCategory, nil]];
}

- (void)buildMenu {
    NSMenu *mainMenu = [[NSMenu alloc] initWithTitle:@"MainMenu"];

    // --- Application menu ---
    NSMenuItem *appMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:appMenuItem];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"LUFSpot"];
    [appMenuItem setSubmenu:appMenu];
    [appMenu addItemWithTitle:@"About LUFSpot"
                        action:@selector(orderFrontStandardAboutPanel:)
                 keyEquivalent:@""];
    [appMenu addItemWithTitle:@"Settings\u2026"
                        action:@selector(showSettings:)
                 keyEquivalent:@","];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Hide LUFSpot"
                        action:@selector(hide:)
                 keyEquivalent:@"h"];
    NSMenuItem *hideOthers = [appMenu addItemWithTitle:@"Hide Others"
                                                action:@selector(hideOtherApplications:)
                                         keyEquivalent:@"h"];
    hideOthers.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [appMenu addItemWithTitle:@"Show All"
                        action:@selector(unhideAllApplications:)
                 keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Quit LUFSpot"
                        action:@selector(terminate:)
                 keyEquivalent:@"q"];

    // --- File menu ---
    NSMenuItem *fileMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:fileMenuItem];
    NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
    [fileMenuItem setSubmenu:fileMenu];
    [fileMenu addItemWithTitle:@"Add Files\u2026"
                         action:@selector(addMoreFiles:)
                  keyEquivalent:@"o"];
    [fileMenu addItem:[NSMenuItem separatorItem]];
    [fileMenu addItemWithTitle:@"Close Window"
                         action:@selector(performClose:)
                  keyEquivalent:@"w"];

    // Standard first-responder text editing for the target field and Settings.
    NSMenuItem *editMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:editMenuItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    editMenuItem.submenu = editMenu;
    NSMenuItem *undo = [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    undo.target = self;
    NSMenuItem *redo = [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"Z"];
    redo.target = self;
    redo.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];

    // --- Window menu ---
    NSMenuItem *windowMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:windowMenuItem];
    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    [windowMenuItem setSubmenu:windowMenu];
    [windowMenu addItemWithTitle:@"Minimize"
                           action:@selector(performMiniaturize:)
                    keyEquivalent:@"m"];
    [windowMenu addItemWithTitle:@"Zoom"
                           action:@selector(performZoom:)
                    keyEquivalent:@""];
    [NSApp setWindowsMenu:windowMenu];

    // --- Help menu ---
    NSMenuItem *helpMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:helpMenuItem];
    NSMenu *helpMenu = [[NSMenu alloc] initWithTitle:@"Help"];
    [helpMenuItem setSubmenu:helpMenu];
    [helpMenu addItemWithTitle:@"LUFSpot Help"
                         action:@selector(showHelp:)
                  keyEquivalent:@"?"];
    [NSApp setHelpMenu:helpMenu];

    [NSApp setMainMenu:mainMenu];
}

- (void)application:(NSApplication *)app openFiles:(NSArray<NSString *> *)filenames {
    if (self.window) {
        [self addFiles:filenames];
    } else {
        self.pendingFiles = [NSMutableArray arrayWithArray:filenames];
    }
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app {
    (void)app;
    return YES;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    if (!self.activeTask.isRunning) {
        self.workerLaunchGeneration++;
        return NSTerminateNow;
    }
    if (self.terminationPending) return NSTerminateLater;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = self.activeTaskIsDryRun ? @"Analysis is in progress" : @"Normalization is in progress";
    alert.informativeText = @"Cancel the run and quit, or keep LUFSpot open until it finishes.";
    [alert addButtonWithTitle:@"Keep Working"];
    [alert addButtonWithTitle:@"Cancel Run and Quit"];
    if ([alert runModal] == NSAlertFirstButtonReturn) {
        [self.window makeKeyAndOrderFront:nil];
        return NSTerminateCancel;
    }

    self.terminationPending = YES;
    self.cancellationRequested = YES;
    [self terminateWorker:self.activeTask];
    return NSTerminateLater;
}

// ---------------------------------------------------------------------------
#pragma mark - Window construction

- (void)showHelp:(id)sender {
    (void)sender;
    [self alertWithTitle:@"LUFSpot Help" message:
        @"Add MP3 files or folders. Analyze All or Analyze Selected previews the gain changes. "
         "Normalize All or Normalize Selected saves verified copies in a LUFSpot Normalized Audio folder inside your chosen folder. "
         "Original files stay unchanged.\n\n"
         "The default target is -14 LUFS. You can choose -30 to -5 LUFS with up to one decimal place. "
         "MP3 gain changes in steps of about 1.5 dB. Boosted output must stay at or below -1 dBTP. "
         "Files that need no gain change produce no copy."];
}
// ---------------------------------------------------------------------------

- (NSString *)mainWindowFrameAutosaveName {
    return @"LUFSpotMainWindow";
}

- (void)restoreMainWindowFrame {
    NSRect defaultFrame = self.window.frame;
    NSString *name = [self mainWindowFrameAutosaveName];
    if (name.length) {
        id record = [NSUserDefaults.standardUserDefaults objectForKey:
            [@"NSWindow Frame " stringByAppendingString:name]];
        // Invalid geometry can trap inside native code before an exception is
        // raised. Reject it before restoration and autosave registration.
        if (record && !LUFSpotValidWindowFrameRecord(record)) [NSWindow removeFrameUsingName:name];
    }
    BOOL restored = NO;
    @try {
        restored = name.length && [self.window setFrameUsingName:name];
    } @catch (NSException *exception) {
        // Keep the default frame if AppKit rejects an otherwise valid record.
        (void)exception;
        [NSWindow removeFrameUsingName:name];
        [self.window setFrame:defaultFrame display:NO];
    }
    if (name.length) [self.window setFrameAutosaveName:name];
    if (restored) {
        NSMutableArray<NSValue *> *screens = [NSMutableArray array];
        // Prefer the main display when the saved display has disappeared.
        if (NSScreen.mainScreen) [screens addObject:[NSValue valueWithRect:NSScreen.mainScreen.visibleFrame]];
        for (NSScreen *screen in NSScreen.screens) {
            if (screen != NSScreen.mainScreen) [screens addObject:[NSValue valueWithRect:screen.visibleFrame]];
        }
        NSRect frame = LUFSpotConstrainWindowFrame(self.window.frame, self.window.minSize, screens);
        if (!NSIsEmptyRect(frame)) {
            [self.window setFrame:frame display:NO];
            return;
        }
    }
    [self.window setFrame:defaultFrame display:NO];
    [self.window center];
}

- (void)buildWindow {
    NSRect r = NSMakeRect(0, 0, 580, 480);
    NSUInteger style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
                     | NSWindowStyleMaskResizable;
    self.window = [[LUFSpotWindow alloc] initWithContentRect:r
                                              styleMask:style
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"LUFSpot";
    self.window.releasedWhenClosed = NO;
    self.window.minSize = NSMakeSize(560, 380);
    NSView *content = self.window.contentView;

    self.fileList = [NSMutableArray array];
    self.pathSet = [NSMutableSet set];
    self.fileIdentitySet = [NSMutableSet set];
    self.pathIndex = [NSMutableDictionary dictionary];
    self.dryRunDone = NO;
    self.applyDone = NO;
    self.lastApplySummary = nil;

    // --- Review mode view (always visible; drop overlay doubles as empty state) ---
    self.reviewModeView = [[ReviewModeView alloc] initWithFrame:NSMakeRect(0, 0, 580, 440)];
    self.reviewModeView.translatesAutoresizingMaskIntoConstraints = NO;

    NSTextField *targetLabel = [NSTextField labelWithString:@"Target loudness:"];
    self.targetLabel = targetLabel;
    targetLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.reviewModeView addSubview:targetLabel];
    self.targetField = [[TargetLUFSField alloc] initWithFrame:NSZeroRect];
    ((LUFSpotWindow *)self.window).targetField = self.targetField;
    self.targetField.translatesAutoresizingMaskIntoConstraints = NO;
    self.targetField.stringValue = [self targetMagnitudeString];
    self.targetField.alignment = NSTextAlignmentLeft;
    self.targetField.delegate = self;
    self.targetField.target = self;
    self.targetField.action = @selector(targetEdited:);
    self.targetField.accessibilityLabel = @"Target loudness in LUFS";
    self.targetField.accessibilityHelp = [LUFSpotTargetRangeHelp()
        stringByAppendingString:@" Enter a value from 5 to 30. A minus sign is optional."];
    self.targetField.toolTip = [LUFSpotTargetRangeHelp()
        stringByAppendingString:@" MP3 gain steps and the boost peak limit may prevent an exact match."];
    [self.reviewModeView addSubview:self.targetField];
    NSTextField *targetUnit = [NSTextField labelWithString:@"LUFS"];
    self.targetUnit = targetUnit;
    targetUnit.translatesAutoresizingMaskIntoConstraints = NO;
    [self.reviewModeView addSubview:targetUnit];
    self.targetErrorLabel = [NSTextField labelWithString:@""];
    self.targetErrorLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.targetErrorLabel.font = [NSFont systemFontOfSize:11];
    self.targetErrorLabel.textColor = NSColor.systemRedColor;
    self.targetErrorLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.reviewModeView addSubview:self.targetErrorLabel];

    // Table with scroll
    self.scrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(20, 74, 540, 340)];
    self.scrollView.hasVerticalScroller = YES;
    self.scrollView.hasHorizontalScroller = YES;
    self.scrollView.autohidesScrollers = YES;
    self.scrollView.borderType = NSBezelBorder;
    self.scrollView.focusRingType = NSFocusRingTypeNone;
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;

    self.tableView = [[LUFSpotTableView alloc] initWithFrame:NSMakeRect(0, 0, 536, 340)];
    self.tableView.allowsMultipleSelection = YES;
    self.tableView.usesAlternatingRowBackgroundColors = YES;
    self.tableView.rowHeight = ceil([NSFont systemFontOfSize:12].capHeight) + 10;
    self.tableView.focusRingType = NSFocusRingTypeNone;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    __weak typeof(self) menuOwner = self;
    ((LUFSpotTableView *)self.tableView).rowMenu = ^NSMenu *(NSEvent *event) {
        return [menuOwner tableView:menuOwner.tableView menuForEvent:event];
    };
    self.tableView.columnAutoresizingStyle = NSTableViewNoColumnAutoresizing;
    // The table view is managed as the scroll view's document view, so its frame
    // is set by NSScrollView directly. Leaving translatesAutoresizingMaskIntoConstraints
    // at its default YES would create auto-layout width constraints from the
    // table's initial frame (536px), which conflicts with the scroll view's
    // narrower content area (~523px after the vertical scroller). During
    // reloadData — especially after a modal alert dismissal in the Apply path —
    // this conflict is detected and resolved by the auto-layout engine growing
    // the window horizontally. Setting this to NO lets the scroll view own the
    // document view's frame without auto-layout interference.
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;

    NSTableColumn *colName = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    colName.title = @"File";
    colName.width = 175;
    colName.minWidth = 120;
    colName.resizingMask = NSTableColumnAutoresizingMask | NSTableColumnUserResizingMask;
    [self.tableView addTableColumn:colName];

    NSTableColumn *colLufs = [[NSTableColumn alloc] initWithIdentifier:@"lufs"];
    colLufs.title = @"LUFS";
    colLufs.minWidth = LUFSpotMeasurementColumnWidth(colLufs, @"-999.99");
    colLufs.width = colLufs.minWidth;
    [self.tableView addTableColumn:colLufs];

    NSTableColumn *colTp = [[NSTableColumn alloc] initWithIdentifier:@"truePeak"];
    colTp.title = @"True peak (dBTP)";
    colTp.minWidth = LUFSpotMeasurementColumnWidth(colTp, @"-999.99");
    colTp.width = colTp.minWidth;
    [self.tableView addTableColumn:colTp];

    NSTableColumn *colGain = [[NSTableColumn alloc] initWithIdentifier:@"gain"];
    colGain.title = @"Gain (dB)";
    colGain.minWidth = LUFSpotMeasurementColumnWidth(colGain, @"+45.00");
    colGain.width = colGain.minWidth;
    [self.tableView addTableColumn:colGain];

    NSTableColumn *colStatus = [[NSTableColumn alloc] initWithIdentifier:@"status"];
    colStatus.title = @"Status";
    colStatus.width = 120;
    colStatus.minWidth = 90;
    colStatus.resizingMask = NSTableColumnUserResizingMask;
    [self.tableView addTableColumn:colStatus];

    self.scrollView.documentView = self.tableView;
    [self.reviewModeView addSubview:self.scrollView];

    // Filter control (All / Failures / Ready)
    self.filterControl = [[NSSegmentedControl alloc] initWithFrame:NSZeroRect];
    self.filterControl.segmentCount = 3;
    [self.filterControl setLabel:@"All" forSegment:0];
    [self.filterControl setLabel:@"Failures" forSegment:1];
    [self.filterControl setLabel:@"Ready" forSegment:2];
    [self.filterControl setSelected:YES forSegment:0];
    self.filterControl.segmentStyle = NSSegmentStyleTexturedSquare;
    self.filterControl.translatesAutoresizingMaskIntoConstraints = NO;
    [self.filterControl setTarget:self];
    [self.filterControl setAction:@selector(filterChanged:)];
    [self.reviewModeView addSubview:self.filterControl];

    // Subtle overlay shown over the file list when a drag is in progress.
    self.reviewModeView.dropOverlay =
        [[DropOverlayView alloc] initWithFrame:NSMakeRect(20, 74, 540, 340)];
    self.reviewModeView.dropOverlay.translatesAutoresizingMaskIntoConstraints = NO;
    [self.reviewModeView addSubview:self.reviewModeView.dropOverlay];

    __weak typeof(self) weakSelf = self;
    self.reviewModeView.onDrop = ^(NSArray<NSString *> *paths) {
        [weakSelf addFiles:paths];
    };

// Buttons row
    NSImage *gearImage = [NSImage imageWithSystemSymbolName:@"gearshape"
                                                        accessibilityDescription:nil];
    gearImage = [gearImage copy];
    [gearImage setTemplate:YES];
    NSImage *resizedGear = [[NSImage alloc] initWithSize:NSMakeSize(14, 14)];
    [resizedGear lockFocus];
    [gearImage drawInRect:NSMakeRect(0, 0, 14, 14)
                   fromRect:NSZeroRect
                  operation:NSCompositingOperationSourceOver
                   fraction:1.0];
    [resizedGear unlockFocus];
    [resizedGear setTemplate:YES];
    self.settingsBtn = [NSButton buttonWithImage:resizedGear
                                           target:self
                                           action:@selector(showSettings:)];
    self.settingsBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.settingsBtn.toolTip = @"Open settings";
    self.settingsBtn.accessibilityLabel = @"Settings";
    self.settingsBtn.accessibilityHelp = @"Open settings";
    self.settingsBtn.bezelStyle = NSBezelStyleInline;
    self.settingsBtn.imagePosition = NSImageOnly;
    [self.settingsBtn setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.settingsBtn setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    [self.reviewModeView addSubview:self.settingsBtn];

    self.removeBtn = [NSButton buttonWithTitle:@"Remove"
                                        target:self
                                        action:@selector(removeSelected:)];
    self.removeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.removeBtn.toolTip = @"Remove selected files from the list";
    self.removeBtn.accessibilityLabel = @"Remove";
    self.removeBtn.accessibilityHelp = @"Remove selected files from the list";
    self.removeBtn.keyEquivalent = @"\x7F"; // Delete/Backspace key
    [self.removeBtn setEnabled:NO];
    [self.reviewModeView addSubview:self.removeBtn];

    self.addMoreBtn = [NSButton buttonWithTitle:@"Add More\u2026"
                                         target:self
                                         action:@selector(addMoreFiles:)];
    self.addMoreBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.addMoreBtn.toolTip = @"Add more files or folders to the list";
    self.addMoreBtn.accessibilityLabel = @"Add More";
    self.addMoreBtn.accessibilityHelp = @"Add more files or folders to the list";
    self.addMoreBtn.keyEquivalent = @"A";
    self.addMoreBtn.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    [self.reviewModeView addSubview:self.addMoreBtn];

    self.dryRunBtn = [NSButton buttonWithTitle:@"Analyze All"
                                        target:self
                                        action:@selector(performDryRun:)];
    self.dryRunBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.dryRunBtn.toolTip = @"Analyze all tracks, including tracks hidden by the filter";
    self.dryRunBtn.accessibilityLabel = @"Analyze All";
    self.dryRunBtn.accessibilityHelp = self.dryRunBtn.toolTip;
    self.dryRunBtn.keyEquivalent = @"r";
    self.dryRunBtn.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    [self.reviewModeView addSubview:self.dryRunBtn];

    self.dryRunSelectedBtn = [NSButton buttonWithTitle:@"Analyze Selected"
        target:self action:@selector(performDryRunSelected:)];
    self.dryRunSelectedBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.dryRunSelectedBtn.toolTip = @"Analyze selected tracks";
    self.dryRunSelectedBtn.accessibilityLabel = @"Analyze Selected";
    self.dryRunSelectedBtn.accessibilityHelp = self.dryRunSelectedBtn.toolTip;
    [self.reviewModeView addSubview:self.dryRunSelectedBtn];

    self.applyBtn = [NSButton buttonWithTitle:@"Normalize All"
                                       target:self
                                       action:@selector(performApply:)];
    self.applyBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.applyBtn.toolTip = @"Normalize all ready tracks, including tracks hidden by the filter";
    self.applyBtn.accessibilityLabel = @"Normalize All";
    self.applyBtn.accessibilityHelp = self.applyBtn.toolTip;
    self.applyBtn.keyEquivalent = @"\r";
    [self.applyBtn setEnabled:NO];
    [self.reviewModeView addSubview:self.applyBtn];

    self.applySelectedBtn = [NSButton buttonWithTitle:@"Normalize Selected"
        target:self action:@selector(performApplySelected:)];
    self.applySelectedBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.applySelectedBtn.toolTip = @"Normalize only ready tracks in the selection";
    self.applySelectedBtn.accessibilityLabel = @"Normalize Selected";
    self.applySelectedBtn.accessibilityHelp = self.applySelectedBtn.toolTip;
    self.applySelectedBtn.enabled = NO;
    [self.reviewModeView addSubview:self.applySelectedBtn];
    self.selectionLabel = [NSTextField labelWithString:@"0 selected, 0 ready"];
    self.selectionLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.selectionLabel.font = [NSFont systemFontOfSize:11];
    self.selectionLabel.textColor = NSColor.secondaryLabelColor;
    self.selectionLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.selectionLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
        forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.reviewModeView addSubview:self.selectionLabel];

    self.openOutputBtn = [NSButton buttonWithTitle:@"Open Output Folder"
                                            target:self
                                            action:@selector(openOutputFolder:)];
    self.openOutputBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.openOutputBtn.toolTip = @"Open the completed run's output folder in Finder";
    self.openOutputBtn.accessibilityLabel = @"Open Output Folder";
    self.openOutputBtn.accessibilityHelp = @"Open the completed run's output folder in Finder";
    self.openOutputBtn.hidden = YES;
    [self.reviewModeView addSubview:self.openOutputBtn];

    // Cancel replaces Normalize Selected during either analysis or normalization,
    // regardless of which Selected or All action started the batch.
    self.cancelBtn = [NSButton buttonWithTitle:@"Cancel"
                                         target:self
                                         action:@selector(cancelTask:)];
    self.cancelBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.cancelBtn.toolTip = @"Cancel the current operation";
    self.cancelBtn.accessibilityLabel = @"Cancel";
    self.cancelBtn.accessibilityHelp = @"Cancel the current operation";
    [self.cancelBtn setHidden:YES];
    [self.reviewModeView addSubview:self.cancelBtn];

    // Status label
    self.statusLabel = [NSTextField labelWithString:@""];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.statusLabel setFont:[NSFont systemFontOfSize:11]];
    [self.statusLabel setTextColor:[NSColor secondaryLabelColor]];
    [self.statusLabel setLineBreakMode:NSLineBreakByTruncatingTail];
    // Prevent the long "Apply complete — ..." summary from expanding the window:
    // the label's intrinsic content size is the full text width; with low
    // hugging priority, auto-layout compresses it (truncating with tail
    // ellipsis) instead of growing the window to fit.
    [self.statusLabel setContentHuggingPriority:NSLayoutPriorityDefaultLow
                                 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.reviewModeView addSubview:self.statusLabel];

    // Spinner
    self.spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(540, 8, 20, 20)];
    self.spinner.style = NSProgressIndicatorStyleSpinning;
    self.spinner.controlSize = NSControlSizeSmall;
    self.spinner.displayedWhenStopped = NO;
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [self.reviewModeView addSubview:self.spinner];

    // Progress bar (determinate, shown during batch processing)
    self.progressBar = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.progressBar.style = NSProgressIndicatorStyleBar;
    self.progressBar.minValue = 0;
    self.progressBar.maxValue = 1.0;
    self.progressBar.doubleValue = 0;
    self.progressBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.progressBar.hidden = YES;
    [self.reviewModeView addSubview:self.progressBar];

    [content addSubview:self.reviewModeView];

    [self applyLayoutConstraints:content];

    [self updateOverlayVisibility];

    [self updateTargetValidation];
    [self restoreMainWindowFrame];
    [self.window makeKeyAndOrderFront:nil];
    if (@available(macOS 14.0, *)) {
        [NSApp activate];
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
    }
}

- (void)applyLayoutConstraints:(NSView *)content {
    [content addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:|[v]|"
                                                options:0 metrics:nil
                                                  views:@{@"v": self.reviewModeView}]];
    [content addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"V:|[v]|"
                                                options:0 metrics:nil
                                                  views:@{@"v": self.reviewModeView}]];

    NSDictionary *rv = @{
        @"targetLabel": self.targetLabel, @"target": self.targetField,
        @"targetUnit": self.targetUnit, @"targetError": self.targetErrorLabel,
        @"scroll": self.scrollView,
        @"overlay": self.reviewModeView.dropOverlay,
        @"filter": self.filterControl,
        @"settings": self.settingsBtn,
        @"remove": self.removeBtn,
        @"add": self.addMoreBtn,
        @"dry": self.dryRunBtn, @"drySelected": self.dryRunSelectedBtn,
        @"openOutput": self.openOutputBtn,
        @"apply": self.applyBtn,
        @"selected": self.applySelectedBtn, @"selection": self.selectionLabel,
        @"status": self.statusLabel,
        @"spin": self.spinner,
        @"progress": self.progressBar,
    };

    [self.reviewModeView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[targetLabel]-6-[target(64)]-6-[targetUnit]-12-[targetError]->=20-|"
                                                options:NSLayoutFormatAlignAllCenterY metrics:nil views:rv]];
    [self.targetErrorLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
        forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.reviewModeView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[scroll]-20-|"
                                                options:0 metrics:nil views:rv]];
    [self.reviewModeView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"V:|-16-[target(24)]-12-[scroll]-8-[filter(28)]-4-[remove(28)]-2-[apply(28)]-8-[status]-4-[progress(==spin)]-6-|"
                                                 options:0 metrics:nil views:rv]];
    [self.reviewModeView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[filter]-12-[selection]-20-|"
                                                options:0 metrics:nil views:rv]];
    [self.reviewModeView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[progress]-20-|"
                                                options:0 metrics:nil views:rv]];

    [self.reviewModeView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[overlay]-20-|"
                                                options:0 metrics:nil views:rv]];
    [self.reviewModeView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"V:[target]-12-[overlay]-8-[filter(28)]"
                                                options:0 metrics:nil views:rv]];

    [NSLayoutConstraint activateConstraints:@[
        [self.selectionLabel.centerYAnchor constraintEqualToAnchor:self.filterControl.centerYAnchor],
        [self.settingsBtn.leadingAnchor constraintEqualToAnchor:self.reviewModeView.leadingAnchor constant:20],
        [self.settingsBtn.centerYAnchor constraintEqualToAnchor:self.removeBtn.centerYAnchor],
        [self.settingsBtn.widthAnchor constraintEqualToConstant:28],
        [self.settingsBtn.heightAnchor constraintEqualToConstant:28],
        [self.removeBtn.leadingAnchor constraintEqualToAnchor:self.settingsBtn.trailingAnchor constant:8],
        [self.addMoreBtn.leadingAnchor constraintEqualToAnchor:self.removeBtn.trailingAnchor constant:8],
        [self.addMoreBtn.topAnchor constraintEqualToAnchor:self.removeBtn.topAnchor],
        [self.addMoreBtn.heightAnchor constraintEqualToConstant:28],
        [self.dryRunSelectedBtn.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.addMoreBtn.trailingAnchor constant:8],
        [self.dryRunSelectedBtn.topAnchor constraintEqualToAnchor:self.removeBtn.topAnchor],
        [self.dryRunSelectedBtn.heightAnchor constraintEqualToConstant:28],
        [self.applySelectedBtn.leadingAnchor constraintEqualToAnchor:self.dryRunSelectedBtn.trailingAnchor constant:8],
        [self.applySelectedBtn.trailingAnchor constraintEqualToAnchor:self.reviewModeView.trailingAnchor constant:-20],
        [self.applySelectedBtn.topAnchor constraintEqualToAnchor:self.removeBtn.topAnchor],
        [self.applySelectedBtn.heightAnchor constraintEqualToConstant:28],
        [self.applyBtn.leadingAnchor constraintEqualToAnchor:self.applySelectedBtn.leadingAnchor],
        [self.applyBtn.trailingAnchor constraintEqualToAnchor:self.applySelectedBtn.trailingAnchor],
        [self.dryRunBtn.leadingAnchor constraintEqualToAnchor:self.dryRunSelectedBtn.leadingAnchor],
        [self.dryRunBtn.trailingAnchor constraintEqualToAnchor:self.dryRunSelectedBtn.trailingAnchor],
        [self.dryRunBtn.topAnchor constraintEqualToAnchor:self.applyBtn.topAnchor],
        [self.dryRunBtn.heightAnchor constraintEqualToConstant:28],
        [self.openOutputBtn.leadingAnchor constraintEqualToAnchor:self.settingsBtn.leadingAnchor],
        [self.openOutputBtn.trailingAnchor constraintLessThanOrEqualToAnchor:self.dryRunBtn.leadingAnchor constant:-8],
        [self.openOutputBtn.topAnchor constraintEqualToAnchor:self.applyBtn.topAnchor],
        [self.openOutputBtn.heightAnchor constraintEqualToConstant:28],
        [self.cancelBtn.leadingAnchor constraintEqualToAnchor:self.applySelectedBtn.leadingAnchor],
        [self.cancelBtn.trailingAnchor constraintEqualToAnchor:self.applySelectedBtn.trailingAnchor],
        [self.cancelBtn.topAnchor constraintEqualToAnchor:self.applySelectedBtn.topAnchor],
        [self.cancelBtn.heightAnchor constraintEqualToConstant:28],
    ]];

    [self.reviewModeView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[status]->=4-[spin]-20-|"
                                                options:0 metrics:nil views:rv]];
    // Cap status label width so long apply summaries truncate (via tail ellipsis)
    // instead of expanding the window. 450pt ≈ 60–70 chars at 11pt font.
    [self.reviewModeView addConstraint:
        [NSLayoutConstraint constraintWithItem:self.statusLabel
                                     attribute:NSLayoutAttributeWidth
                                     relatedBy:NSLayoutRelationLessThanOrEqual
                                        toItem:nil
                                     attribute:NSLayoutAttributeNotAnAttribute
                                    multiplier:1.0
                                      constant:450]];
    [self.reviewModeView addConstraint:
        [NSLayoutConstraint constraintWithItem:self.spinner attribute:NSLayoutAttributeCenterY
                                     relatedBy:NSLayoutRelationEqual toItem:self.statusLabel
                                     attribute:NSLayoutAttributeCenterY
                                    multiplier:1.0 constant:0]];

    // Focus follows the selected row, then the All row, before returning to settings.
    self.tableView.nextKeyView = self.removeBtn;
    self.removeBtn.nextKeyView = self.addMoreBtn;
    self.addMoreBtn.nextKeyView = self.dryRunSelectedBtn;
    self.dryRunSelectedBtn.nextKeyView = self.applySelectedBtn;
    self.applySelectedBtn.nextKeyView = self.openOutputBtn;
    self.openOutputBtn.nextKeyView = self.dryRunBtn;
    self.dryRunBtn.nextKeyView = self.applyBtn;
    self.applyBtn.nextKeyView = self.settingsBtn;
    self.settingsBtn.nextKeyView = self.filterControl;
    self.filterControl.nextKeyView = self.targetField;
    self.targetField.nextKeyView = self.tableView;
}



// ---------------------------------------------------------------------------
#pragma mark - Mode switching
// ---------------------------------------------------------------------------

- (void)switchToReviewMode {
    [self.window setTitle:[NSString stringWithFormat:@"LUFSpot — %@", LUFSpotFileCount(self.fileList.count)]];
    [self updateFilteredFileList];
    [self updateOverlayVisibility];
}

// Toggles the drop overlay: shown as the persistent empty-state when the list
// is empty, hidden otherwise (the drag handlers re-show it on hover).
- (void)updateOverlayVisibility {
    BOOL empty = self.fileList.count == 0;
    self.reviewModeView.listIsEmpty = empty;
    self.reviewModeView.dropOverlay.hidden = empty ? NO : YES;
}

// ---------------------------------------------------------------------------
#pragma mark - File management
// ---------------------------------------------------------------------------

- (BOOL)alreadyHasFile:(NSString *)path {
    id identity = [self fileIdentityForPath:path];
    return (identity && [self.fileIdentitySet containsObject:identity]) ||
           [self.pathSet containsObject:path];
}

- (NSString *)canonicalInputPath:(NSString *)path {
    return [[path stringByStandardizingPath] stringByResolvingSymlinksInPath];
}

- (id)fileIdentityForPath:(NSString *)path {
    NSURL *url = [NSURL fileURLWithPath:[self canonicalInputPath:path]];
    id identifier = nil;
    NSError *error = nil;
    if ([url getResourceValue:&identifier forKey:NSURLFileResourceIdentifierKey error:&error] &&
        identifier) {
        return identifier;
    }
    NSNumber *caseSensitive = nil;
    [url getResourceValue:&caseSensitive
                   forKey:NSURLVolumeSupportsCaseSensitiveNamesKey
                    error:nil];
    NSString *fallback = [self canonicalInputPath:path];
    if (![caseSensitive boolValue]) {
        fallback = fallback.precomposedStringWithCanonicalMapping.lowercaseString;
    }
    return [@"path:" stringByAppendingString:fallback];
}

- (BOOL)isPath:(NSString *)path insideOutputRoot:(NSString *)outputRoot {
    NSURL *pathURL = [NSURL fileURLWithPath:[self canonicalInputPath:path]];
    NSURL *rootURL = [NSURL fileURLWithPath:[self canonicalInputPath:outputRoot]];
    NSURLRelationship relationship = NSURLRelationshipOther;
    if ([[NSFileManager defaultManager] getRelationship:&relationship
                                       ofDirectoryAtURL:rootURL
                                              toItemAtURL:pathURL
                                                   error:nil]) {
        return relationship == NSURLRelationshipSame || relationship == NSURLRelationshipContains;
    }
    id pathIdentity = [self fileIdentityForPath:path];
    id rootIdentity = [self fileIdentityForPath:outputRoot];
    if ([pathIdentity isKindOfClass:[NSString class]] &&
        [rootIdentity isKindOfClass:[NSString class]]) {
        NSString *pathKey = pathIdentity;
        NSString *rootKey = rootIdentity;
        if (![pathKey hasPrefix:@"path:"] || ![rootKey hasPrefix:@"path:"]) return NO;
        return [pathKey isEqualToString:rootKey] ||
               [pathKey hasPrefix:[rootKey stringByAppendingString:@"/"]];
    }
    return NO;
}

- (void)rebuildPathIndex {
    NSMutableDictionary *pIdx = [NSMutableDictionary dictionaryWithCapacity:self.fileList.count];
    for (NSUInteger i = 0; i < self.fileList.count; i++) {
        FileEntry *e = self.fileList[i];
        pIdx[e.path] = @(i);
    }
    self.pathIndex = pIdx;
}

- (void)addFiles:(NSArray *)files {
    if (!files.count) return;
    if (self.activeTask || self.operationInProgress) {
        if (!self.pendingFiles) self.pendingFiles = [NSMutableArray array];
        [self.pendingFiles addObjectsFromArray:files];
        return;
    }

    if (!self.pathSet) self.pathSet = [NSMutableSet set];
    if (!self.fileIdentitySet) self.fileIdentitySet = [NSMutableSet set];
    NSSet<NSString *> *existingPaths = [self.pathSet copy];
    NSSet *existingIdentities = [self.fileIdentitySet copy];
    NSString *configuredOutputRoot = [self canonicalInputPath:
        [self.defaultOutputDirectory stringByAppendingPathComponent:@"LUFSpot Normalized Audio"]];
    NSString *legacyOutputRoot = [self canonicalInputPath:
        [self.defaultOutputDirectory stringByAppendingPathComponent:@"Normalized Audio"]];

    // Dispatch file validation to a background queue to avoid stalling the
    // main thread on large drops (each fileExistsAtPath: is a stat syscall).
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            NSFileManager *fm = [NSFileManager defaultManager];
            NSMutableArray *filePaths = [NSMutableArray array];
            NSMutableArray *dirPaths = [NSMutableArray array];
            NSMutableSet<NSString *> *seenPaths = [NSMutableSet setWithSet:existingPaths];
            NSMutableSet *seenIdentities = [NSMutableSet setWithSet:existingIdentities];

            for (NSString *path in files) {
                BOOL isDir = NO;
                [fm fileExistsAtPath:path isDirectory:&isDir];
                if (isDir) {
                    [dirPaths addObject:path];
                } else {
                    [filePaths addObject:path];
                }
            }

            // Collect MP3s from individual files (filter by extension).
            NSMutableArray *mp3Files = [NSMutableArray array];
            for (NSString *path in filePaths) {
                NSString *canonical = [self canonicalInputPath:path];
                id identity = [self fileIdentityForPath:canonical];
                if ([[canonical pathExtension].lowercaseString isEqualToString:@"mp3"] &&
                    ![self isPath:canonical insideOutputRoot:configuredOutputRoot] &&
                    ![self isPath:canonical insideOutputRoot:legacyOutputRoot] &&
                    ![seenPaths containsObject:canonical] &&
                    ![seenIdentities containsObject:identity]) {
                    [seenPaths addObject:canonical];
                    if (identity) [seenIdentities addObject:identity];
                    [mp3Files addObject:canonical];
                }
            }

            // Enumerate folder contents in background (same as addFolderContents:).
            NSMutableArray *folderMP3s = [NSMutableArray array];
            NSMutableDictionary *contentRoots = [NSMutableDictionary dictionary];
            // A file selected alongside its folder keeps the folder's layout.
            for (NSString *path in mp3Files) {
                for (NSString *folder in dirPaths) {
                    NSString *root = [self canonicalInputPath:folder];
                    if ([self isPath:path insideOutputRoot:root]) {
                        contentRoots[path] = root;
                        break;
                    }
                }
            }
            for (NSString *folderPath in dirPaths) {
                NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:folderPath];
                NSString *fileName;
                while ((fileName = [enumerator nextObject])) {
                    BOOL isDir = NO;
                    NSString *fullPath = [folderPath stringByAppendingPathComponent:fileName];
                    [fm fileExistsAtPath:fullPath isDirectory:&isDir];
                    NSString *canonical = [self canonicalInputPath:fullPath];
                    id identity = [self fileIdentityForPath:canonical];
                    BOOL insideOutput = [self isPath:canonical insideOutputRoot:configuredOutputRoot] ||
                        [self isPath:canonical insideOutputRoot:legacyOutputRoot];
                    if (isDir && insideOutput) {
                        [enumerator skipDescendants];
                    } else if (!isDir && [[fileName pathExtension].lowercaseString isEqualToString:@"mp3"] &&
                               !insideOutput &&
                               ![seenPaths containsObject:canonical] &&
                               ![seenIdentities containsObject:identity]) {
                        [seenPaths addObject:canonical];
                        if (identity) [seenIdentities addObject:identity];
                        [folderMP3s addObject:canonical];
                        NSString *folderRoot = [self canonicalInputPath:folderPath];
                        // A file symlink outside the imported folder is an individual input.
                        contentRoots[canonical] = [self isPath:canonical insideOutputRoot:folderRoot]
                            ? folderRoot : canonical.stringByDeletingLastPathComponent;
                    }
                }
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                [self commitImportedPaths:[mp3Files arrayByAddingObjectsFromArray:folderMP3s]
                             contentRoots:contentRoots];
            });
        }
    });
}

- (void)commitImportedPaths:(NSArray<NSString *> *)paths contentRoots:(NSDictionary *)roots {
    if (self.activeTask || self.operationInProgress) {
        if (!self.deferredImports) self.deferredImports = [NSMutableArray array];
        [self.deferredImports addObject:@{@"paths": paths, @"roots": roots}];
        return;
    }
    BOOL added = NO;
    for (NSString *path in paths) {
        if ([self alreadyHasFile:path]) continue;
        FileEntry *entry = [FileEntry withPath:path];
        entry.contentRoot = roots[path] ?: path.stringByDeletingLastPathComponent;
        [self.fileList addObject:entry];
        [self.pathSet addObject:path];
        [self.fileIdentitySet addObject:[self fileIdentityForPath:path]];
        added = YES;
    }
    if (!added) return;
    [self rebuildPathIndex];
    self.dryRunDone = NO;
    self.applyDone = NO;
    self.lastApplySummary = nil;
    self.applyBtn.enabled = NO;
    self.removeBtn.enabled = self.fileList.count > 0;
    [self updateTargetValidation];
    [self updateStatusForCount];
    [self switchToReviewMode];
}

- (void)drainDeferredImports {
    NSArray *pending = [self.deferredImports copy];
    [self.deferredImports removeAllObjects];
    for (NSDictionary *item in pending) {
        [self commitImportedPaths:item[@"paths"] contentRoots:item[@"roots"]];
    }
    NSArray *files = [self.pendingFiles copy];
    self.pendingFiles = nil;
    if (files.count) [self addFiles:files];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(undo:)) return [self textEditingUndoManager].canUndo;
    if (item.action == @selector(redo:)) return [self textEditingUndoManager].canRedo;
    if (item.action == @selector(addMoreFiles:)) return self.activeTask == nil && !self.operationInProgress;
    return YES;
}

- (NSUndoManager *)textEditingUndoManager {
    NSResponder *responder = (NSApp.keyWindow ?: self.window).firstResponder;
    return [responder isKindOfClass:NSTextView.class] ? responder.undoManager : nil;
}

- (void)undo:(id)sender {
    (void)sender;
    NSUndoManager *manager = [self textEditingUndoManager];
    if (manager.canUndo) [manager undo];
}

- (void)redo:(id)sender {
    (void)sender;
    NSUndoManager *manager = [self textEditingUndoManager];
    if (manager.canRedo) [manager redo];
}

- (void)removeSelected:(id)sender {
    if (self.activeTask || self.operationInProgress) return;
    NSIndexSet *selected = [self.tableView selectedRowIndexes];
    if (!selected.count) return;

    // Map filtered indices back to fileList indices
    NSMutableIndexSet *fileListIndices = [NSMutableIndexSet indexSet];
    [selected enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) {
        (void)stop;
        if (idx < self.filteredFileList.count) {
            FileEntry *entry = self.filteredFileList[idx];
            NSNumber *fileListIndex = self.pathIndex[entry.path];
            if (fileListIndex) [fileListIndices addIndex:fileListIndex.unsignedIntegerValue];
        }
    }];

    [fileListIndices enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) {
        (void)stop;
        [self.analysisCache[@"entries"] removeObjectForKey:self.fileList[idx].path];
        [self.pathSet removeObject:self.fileList[idx].path];
        [self.fileIdentitySet removeObject:[self fileIdentityForPath:self.fileList[idx].path]];
    }];
    [self.fileList removeObjectsAtIndexes:fileListIndices];
    [self rebuildPathIndex];
    self.removeBtn.enabled = self.fileList.count > 0;

    self.dryRunDone = NO;
    self.applyDone = NO;
    self.lastApplySummary = nil;
    self.outputRoot = nil;
    [self restorePublishedOutputAccess];
    [self.applyBtn setEnabled:NO];
    [self updateFilteredFileList];

    if (self.fileList.count == 0) {
        self.targetPreviewStale = NO;
        [self.window setTitle:@"LUFSpot"];
        [self updateOverlayVisibility];
        [self updateStatusForCount];
    } else {
        [self updateStatusForCount];
        [self.window setTitle:[NSString stringWithFormat:@"LUFSpot — %@", LUFSpotFileCount(self.fileList.count)]];
    }
    [self updateTargetValidation];
}

- (void)updateStatusForCount {
    NSUInteger total = self.fileList.count;
    if (self.targetPreviewStale && total > 0) {
        self.statusLabel.stringValue = @"Target changed. Choose Analyze Selected or Analyze All to refresh.";
    } else if (self.applyDone) {
        self.statusLabel.stringValue = LUFSpotJoinSentences([NSString stringWithFormat:
            @"Normalization finished. %lu ready remaining.",
            (unsigned long)[self readyInputPathsSelectedOnly:NO].count], self.lastApplySummary);
    } else if (self.dryRunDone) {
        NSUInteger ready = 0, normal = 0, capped = 0, completed = 0, skipped = 0, pending = 0, failed = 0;
        for (FileEntry *entry in self.fileList) {
            NSString *status = entry.status;
            if (!status.length) pending++;
            else if ([self isReadyEntry:entry]) ready++;
            else if ([status isEqual:@"NORMAL"] || [status isEqual:@"ALREADY_NORMAL"]) normal++;
            else if ([status isEqual:@"CAP_NORMAL"] || [status isEqual:@"ALREADY_CAP_NORMAL"]) capped++;
            else if ([status isEqual:@"NORMALIZED"] || [status isEqual:@"CAP_NORMALIZED"]) completed++;
            else if ([status isEqual:@"SKIPPED_NOT_MP3"] || [status isEqual:@"SKIPPED_NOT_FOUND"]) skipped++;
            else if ([status isEqual:@"FAILED"]) failed++;
        }
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        NSArray<NSNumber *> *counts = @[@(ready), @(pending), @(completed), @(normal), @(capped), @(skipped), @(failed)];
        NSArray<NSString *> *labels = @[@"ready", @"pending", @"normalized", @"unchanged", @"unable to boost", @"skipped", @"failed"];
        for (NSUInteger i = 0; i < counts.count; i++) {
            if (counts[i].unsignedIntegerValue)
                [parts addObject:[NSString stringWithFormat:@"%@ %@", counts[i], labels[i]]];
        }
        self.statusLabel.stringValue = [NSString stringWithFormat:@"%@. %@", LUFSpotFileCount(total),
            [parts componentsJoinedByString:@", "]];
    } else if (total == 0) {
        self.statusLabel.stringValue =
            @"Drop MP3 files or folders here, or choose Add More\u2026";
    } else {
        self.statusLabel.stringValue = [NSString stringWithFormat:
            @"%@. Choose Analyze Selected or Analyze All.", LUFSpotFileCount(total)];
    }
    if (self.unprocessedRequestPaths.count && !self.applyDone)
        self.statusLabel.stringValue = [NSString stringWithFormat:@"%@ %@",
            [self unprocessedBatchSummary], self.statusLabel.stringValue];
    self.statusLabel.toolTip = self.statusLabel.stringValue;
}

- (void)setBusy:(BOOL)busy {
    self.operationInProgress = busy;
    if (busy) [self updateNormalizationControls];
    self.targetField.enabled = !busy;
    self.reviewModeView.acceptsImports = !busy;
    if (busy) {
        [self.spinner startAnimation:nil];
        self.progressBar.doubleValue = 0;
        self.progressBar.hidden = NO;
        [self.dryRunBtn setEnabled:NO];
        [self.dryRunSelectedBtn setEnabled:NO];
        [self.applyBtn setEnabled:NO];
        [self.applySelectedBtn setHidden:YES];
        [self.removeBtn setEnabled:NO];
        [self.addMoreBtn setEnabled:NO];
        [self.cancelBtn setHidden:NO];
    } else {
        [self.spinner stopAnimation:nil];
        self.progressBar.hidden = YES;
        [self.cancelBtn setHidden:YES];
        [self.applySelectedBtn setHidden:NO];
        [self.removeBtn setEnabled:YES];
        [self.addMoreBtn setEnabled:YES];
        [self updateTargetValidation];
    }
}

- (void)terminateWorker:(NSTask *)task {
    if (!task.running) return;
    [task terminate];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.activeTask == task && task.running && task.processIdentifier > 0)
            kill(task.processIdentifier, SIGKILL);
    });
}

- (void)cancelTask:(id)sender {
    (void)sender;
    self.cancellationRequested = YES;
    self.workerLaunchGeneration++;
    if (!self.activeTask && self.operationInProgress) {
        [self resetInFlightStatus];
        [self setBusy:NO];
        [self drainDeferredImports];
    }
    if (self.activeTask && [self.activeTask isRunning]) {
        [self terminateWorker:self.activeTask];
    }
}

// ---------------------------------------------------------------------------
#pragma mark - Streaming task management
// ---------------------------------------------------------------------------

- (void)launchWorkerWithRequest:(NSDictionary *)request isDryRun:(BOOL)isDryRun {
    if (self.activeTask != nil) return;
    [self setBusy:YES];
    NSUInteger generation = ++self.workerLaunchGeneration;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *py = [self findPython];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.workerLaunchGeneration) return;
            if (!py.length) {
                [self setBusy:NO];
                [self updateStatusForCount];
                [self showSetupAlertWithError:@"Python 3.10 or newer was not found or did not respond."];
                [self drainDeferredImports];
                return;
            }
            [self launchWorkerWithRequest:request isDryRun:isDryRun python:py];
        });
    });
}

- (void)launchWorkerWithRequest:(NSDictionary *)request isDryRun:(BOOL)isDryRun python:(NSString *)py {
    NSError *serializationError = nil;
    NSData *requestData = [NSJSONSerialization dataWithJSONObject:request options:0 error:&serializationError];
    if (!requestData) {
        [self setBusy:NO];
        [self alertWithTitle:@"LUFSpot error"
                      message:serializationError.localizedDescription ?: @"Could not prepare the processing request."];
        [self drainDeferredImports];
        return;
    }

    self.taskOutputBuffer = [NSMutableData data];
    self.taskErrorBuffer = [NSMutableData data];
    self.activeTaskIsDryRun = isDryRun;
    self.activeOperation = request[@"operation"];
    self.activeRequestPaths = [request[@"paths"] isKindOfClass:[NSArray class]] ? request[@"paths"] : @[];
    self.activeRequestPathSet = [NSSet setWithArray:self.activeRequestPaths];
    self.completedRequestPaths = [NSMutableSet set];
    self.batchResultStatuses = [NSMutableDictionary dictionary];
    self.unprocessedRequestPaths = nil;
    self.workerProtocolError = nil;
    self.terminalEventReceived = NO;
    self.terminalEventWasFatal = NO;
    self.cancellationRequested = NO;
    self.stdoutEOF = NO;
    self.stderrEOF = NO;
    self.processTerminated = NO;
    self.terminatedTask = nil;

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:py];
    task.arguments = [self workerArguments];
    task.environment = [self workerEnvironment];
    NSPipe *inputPipe = [NSPipe pipe];
    // Convert a worker's early exit into a write exception rather than SIGPIPE.
    if (fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == -1) {
        [self setBusy:NO];
        [self alertWithTitle:@"LUFSpot error" message:@"Could not start audio processing. The input connection failed."];
        [self drainDeferredImports];
        return;
    }
    task.standardInput = inputPipe;
    task.standardOutput = [NSPipe pipe];
    task.standardError = [NSPipe pipe];

    NSUInteger generation = self.workerLaunchGeneration;
    NSFileHandle *stdoutHandle = [task.standardOutput fileHandleForReading];
    NSFileHandle *stderrHandle = [task.standardError fileHandleForReading];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(taskReadAvailableData:)
                                                 name:NSFileHandleReadCompletionNotification
                                               object:stdoutHandle];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(taskReadErrorData:)
                                                 name:NSFileHandleReadCompletionNotification
                                               object:stderrHandle];

    self.activeTask = task;

    __weak typeof(self) weakSelf = self;
    task.terminationHandler = ^(NSTask *t) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakSelf.activeTask != t) return;
            weakSelf.processTerminated = YES;
            weakSelf.terminatedTask = t;
            [weakSelf finalizeTaskIfReady];
            // A descendant can retain a pipe after the worker exits. Bound
            // draining so cancellation, completion and quitting cannot hang.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (weakSelf.activeTask != t || !weakSelf.processTerminated) return;
                if (!weakSelf.stdoutEOF || !weakSelf.stderrEOF) {
                    if (!weakSelf.cancellationRequested && !weakSelf.workerProtocolError.length)
                        weakSelf.workerProtocolError = @"Worker pipes did not close after exit.";
                    [[NSNotificationCenter defaultCenter] removeObserver:weakSelf
                        name:NSFileHandleReadCompletionNotification object:stdoutHandle];
                    [[NSNotificationCenter defaultCenter] removeObserver:weakSelf
                        name:NSFileHandleReadCompletionNotification object:stderrHandle];
                    [stdoutHandle closeFile];
                    [stderrHandle closeFile];
                    weakSelf.stdoutEOF = YES;
                    weakSelf.stderrEOF = YES;
                    [weakSelf finalizeTaskIfReady];
                }
            });
        });
    };

    NSError *launchError = nil;
    if (![task launchAndReturnError:&launchError]) {
        [inputPipe.fileHandleForReading closeFile];
        [inputPipe.fileHandleForWriting closeFile];
        [stdoutHandle closeFile];
        [stderrHandle closeFile];
        [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:NSFileHandleReadCompletionNotification
                                                  object:stdoutHandle];
        [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:NSFileHandleReadCompletionNotification
                                                  object:stderrHandle];
        self.activeTask = nil;
        self.taskOutputBuffer = nil;
        self.taskErrorBuffer = nil;
        self.activeOperation = nil;
        self.activeRequestPaths = nil;
        self.activeRequestPathSet = nil;
        self.completedRequestPaths = nil;
        self.batchResultStatuses = nil;
        self.unprocessedRequestPaths = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != weakSelf.workerLaunchGeneration) return;
            [weakSelf setBusy:NO];
            [weakSelf updateStatusForCount];
            [weakSelf alertWithTitle:@"LUFSpot error"
                             message:launchError.localizedDescription ?: @"Could not start audio processing."];
            [weakSelf drainDeferredImports];
        });
        return;
    }
    // The child owns the read end. Closing our copy guarantees that its exit
    // releases a writer blocked on a full pipe.
    [inputPipe.fileHandleForReading closeFile];
    [stdoutHandle readInBackgroundAndNotify];
    [stderrHandle readInBackgroundAndNotify];
    // A large cached request can exceed pipe capacity. Keep the UI responsive
    // while Python starts reading, including when cancellation interrupts it.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            [[inputPipe fileHandleForWriting] writeData:requestData];
        } @catch (NSException *exception) {
            NSString *message = [NSString stringWithFormat:@"Could not send the processing request. %@", exception.reason];
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf handleWorkerRequestWriteError:message task:task generation:generation];
            });
        } @finally {
            [[inputPipe fileHandleForWriting] closeFile];
        }
    });
}

- (void)handleWorkerRequestWriteError:(NSString *)message task:(NSTask *)task generation:(NSUInteger)generation {
    // Cancellation invalidates the launch before NSTask necessarily reaps the
    // child. A pipe error from that launch must not become a backend alert.
    if (self.activeTask != task || generation != self.workerLaunchGeneration ||
        self.terminationPending || !task.running) return;
    self.workerProtocolError = message;
    if (task.running) [self terminateWorker:task];
}

- (void)taskReadAvailableData:(NSNotification *)notification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self taskReadAvailableData:notification]; });
        return;
    }
    if (!self.activeTask || notification.object != [self.activeTask.standardOutput fileHandleForReading]) return;
    NSData *data = notification.userInfo[NSFileHandleNotificationDataItem];
    if (data.length == 0) {
        self.stdoutEOF = YES;
        [self finalizeTaskIfReady];
        return;
    }
    if (self.taskOutputBuffer.length + data.length > LUFSpotMaxEventBytes) {
        self.workerProtocolError = @"Worker protocol output exceeded the event size limit.";
        [self terminateWorker:self.activeTask];
        [notification.object readInBackgroundAndNotify];
        return;
    }
    [self.taskOutputBuffer appendData:data];
    [self processBufferedOutput];
    [notification.object readInBackgroundAndNotify];
}

- (void)taskReadErrorData:(NSNotification *)notification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self taskReadErrorData:notification]; });
        return;
    }
    if (!self.activeTask || notification.object != [self.activeTask.standardError fileHandleForReading]) return;
    NSData *data = notification.userInfo[NSFileHandleNotificationDataItem];
    if (data.length == 0) {
        self.stderrEOF = YES;
        [self finalizeTaskIfReady];
        return;
    }
    NSUInteger remaining = self.taskErrorBuffer.length < LUFSpotMaxDiagnosticBytes
        ? LUFSpotMaxDiagnosticBytes - self.taskErrorBuffer.length : 0;
    if (remaining > 0) {
        [self.taskErrorBuffer appendData:[data subdataWithRange:NSMakeRange(0, MIN(remaining, data.length))]];
    }
    [notification.object readInBackgroundAndNotify];
}

- (void)finalizeTaskIfReady {
    if (!self.processTerminated || !self.stdoutEOF || !self.stderrEOF || !self.terminatedTask) return;
    NSTask *task = self.terminatedTask;
    self.terminatedTask = nil;
    [self taskDidTerminate:task];
}

- (void)processBufferedOutput {
    // Decode complete lines only. The bounded buffer retains a partial line
    // until the next read notification.
    while (YES) {
        NSRange nl = [self.taskOutputBuffer rangeOfData:
                      [@"\n" dataUsingEncoding:NSUTF8StringEncoding]
                                              options:0
                                                range:NSMakeRange(0, self.taskOutputBuffer.length)];
        if (nl.location == NSNotFound) break;

        if (nl.location > LUFSpotMaxEventBytes) {
            self.workerProtocolError = @"Worker emitted an oversized protocol event.";
            [self terminateWorker:self.activeTask];
            return;
        }

        NSData *lineData = [self.taskOutputBuffer subdataWithRange:
                            NSMakeRange(0, nl.location)];
        [self.taskOutputBuffer replaceBytesInRange:NSMakeRange(0, nl.location + 1)
                                         withBytes:NULL length:0];

        NSString *line = [[NSString alloc] initWithData:lineData
                                               encoding:NSUTF8StringEncoding];
        if (!line) {
            self.workerProtocolError = @"Worker emitted invalid UTF-8.";
            [self terminateWorker:self.activeTask];
            return;
        }
        if (line.length == 0) continue;
        NSError *err = nil;
        NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:&err];
        if (err || ![obj isKindOfClass:[NSDictionary class]]) {
            self.workerProtocolError = @"Worker emitted malformed JSON.";
            [self terminateWorker:self.activeTask];
            return;
        }

        if (![obj[@"protocol_version"] isEqual:@(LUFSpotWorkerProtocolVersion)] ||
            ![obj[@"operation"] isEqual:self.activeOperation]) {
            self.workerProtocolError = @"Worker protocol version or operation did not match the request.";
            [self terminateWorker:self.activeTask];
            return;
        }

        NSString *type = [obj[@"type"] isKindOfClass:[NSString class]] ? obj[@"type"] : nil;
        if ([type isEqualToString:@"progress"]) {
            if (self.terminalEventReceived) self.workerProtocolError = @"Worker emitted progress after its terminal event.";
            else if (![obj[@"path"] isKindOfClass:NSString.class] ||
                     ![self.activeRequestPathSet containsObject:obj[@"path"]])
                self.workerProtocolError = @"Worker emitted progress for an input outside the request.";
            else if (!LUFSpotValidProgress(obj))
                self.workerProtocolError = @"Worker emitted invalid progress fields.";
            else [self handleProgressLine:obj];
        } else if ([type isEqualToString:@"file_done"]) {
            NSDictionary *row = obj[@"row"];
            NSString *inputPath = [row isKindOfClass:[NSDictionary class]] ? row[@"input_path"] : nil;
            if (self.terminalEventReceived || ![inputPath isKindOfClass:[NSString class]] || ![inputPath isAbsolutePath])
                self.workerProtocolError = @"Worker emitted an invalid file result.";
            else if (![self.activeRequestPathSet containsObject:inputPath] ||
                     [self.completedRequestPaths containsObject:inputPath])
                self.workerProtocolError = @"Worker emitted an unexpected or duplicate file result.";
            else if (!LUFSpotValidCounts(obj) || !LUFSpotValidResultRow(row, self.activeOperation))
                self.workerProtocolError = @"Worker emitted invalid file result fields.";
            else [self handleFileDone:obj];
        } else if ([type isEqualToString:@"result"]) {
            if (self.terminalEventReceived) {
                self.workerProtocolError = @"Worker emitted more than one terminal event.";
                [self terminateWorker:self.activeTask];
                return;
            }
            // Collection may exclude files inside the effective output root or
            // duplicate inodes. Keep returned results and report any missing rows
            // as unprocessed; they cannot normalize again without Analyze.
            NSMutableSet *unprocessed = [self.activeRequestPathSet mutableCopy];
            [unprocessed minusSet:self.completedRequestPaths];
            self.unprocessedRequestPaths = unprocessed;
            if (unprocessed.count) [self invalidateUnfinishedRequestPaths];
            self.terminalEventReceived = YES;
            if (!self.activeTaskIsDryRun) {
                self.applySummary = [obj[@"summary"] isKindOfClass:[NSString class]]
                    ? obj[@"summary"] : nil;
                self.applyOutputPath = [obj[@"output_path"] isKindOfClass:[NSString class]]
                    ? obj[@"output_path"] : nil;
                self.applyReportPath = [obj[@"report_path"] isKindOfClass:[NSString class]]
                    ? obj[@"report_path"] : nil;
                self.outputRoot = self.applyOutputPath;
                if (self.unprocessedRequestPaths.count)
                    self.applySummary = LUFSpotJoinSentences(self.applySummary ?: @"Processing finished",
                        [self unprocessedBatchSummary]);
            }
        } else if ([type isEqualToString:@"fatal_error"]) {
            if (self.terminalEventReceived) self.workerProtocolError = @"Worker emitted more than one terminal event.";
            else {
                self.terminalEventReceived = YES;
                self.terminalEventWasFatal = YES;
                self.workerProtocolError = [obj[@"error"] isKindOfClass:[NSString class]] && [obj[@"error"] length]
                    ? obj[@"error"] : @"Worker reported an unspecified fatal error.";
            }
        } else {
            self.workerProtocolError = @"Worker emitted an unexpected event type.";
        }
        if (self.workerProtocolError.length && [self.activeTask isRunning]) {
            [self terminateWorker:self.activeTask];
            return;
        }
    }
}

- (void)handleProgressLine:(NSDictionary *)dict {
    NSNumber *current = dict[@"current"];
    NSNumber *total = dict[@"total"];
    NSString *fileName = dict[@"file"] ?: [dict[@"path"] lastPathComponent] ?: @"";

    if (!current || !total) return;

    unsigned long shownCurrent = current.unsignedIntegerValue;
    unsigned long shownTotal = total.unsignedIntegerValue;

    if (self.activeTaskIsDryRun) {
        // Match the progress event to a FileEntry by its canonical full path.
        NSString *filePath = dict[@"path"];
        NSNumber *rowNum = filePath ? self.pathIndex[filePath] : nil;
        if (rowNum) {
            NSUInteger i = rowNum.unsignedIntegerValue;
            self.fileList[i].status = @"processing";
            NSNumber *filteredIndex = self.filteredPathIndex[self.fileList[i].path];
            if (filteredIndex) {
                NSUInteger fi = filteredIndex.unsignedIntegerValue;
                NSIndexSet *rows = [NSIndexSet indexSetWithIndex:fi];
                NSIndexSet *cols = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, self.tableView.numberOfColumns)];
                [self.tableView reloadDataForRowIndexes:rows columnIndexes:cols];
                [self updateStatusWidthForEntry:self.fileList[i]];
            }
        }
    }

    // Update the progress label.
    self.statusLabel.stringValue = [NSString stringWithFormat:@"%@ %lu of %lu: %@",
        self.activeTaskIsDryRun ? @"Analyzed" : @"Processed", shownCurrent, shownTotal, fileName];
    self.statusLabel.toolTip = self.statusLabel.stringValue;

    // Update the determinate progress bar with smooth animation.
    if (shownTotal > 0) {
        double targetProgress = (double)shownCurrent / (double)shownTotal;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = 0.15;
            context.timingFunction = [CAMediaTimingFunction functionWithName:@"easeOut"];
            self.progressBar.animator.doubleValue = targetProgress;
        } completionHandler:nil];
    }
}

- (void)handleFileDone:(NSDictionary *)dict {
    NSDictionary *row = dict[@"row"];
    NSString *inputPath = row[@"input_path"];
    if (!inputPath) return;
    [self.completedRequestPaths addObject:inputPath];
    if (!self.batchResultStatuses) self.batchResultStatuses = [NSMutableDictionary dictionary];
    self.batchResultStatuses[inputPath] = row[@"status"] ?: @"FAILED";

    NSNumber *rowNum = self.pathIndex[inputPath];
    if (!rowNum) return;
    NSUInteger i = rowNum.unsignedIntegerValue;
    if (i >= self.fileList.count) return;
    FileEntry *e = self.fileList[i];

    if (self.activeTaskIsDryRun) {
        // Keep completed previews usable after a later failure or cancellation.
        // READY/CAP_READY, not this batch-state flag, determines eligibility.
        self.dryRunDone = YES;
        self.targetPreviewStale = NO;
        e.lufs = row[@"original_lufs"] ?: @"";
        e.truePeak = row[@"original_tp"] ?: @"";
        e.gain = row[@"actual_mp3_gain_db"] ?: @"";
        e.status = row[@"status"] ?: @"";
        e.reason = row[@"reason"] ?: @"";
        e.warnings = row[@"warnings"] ?: @"";
        e.resultingLufs = @"";
        e.resultingTruePeak = @"";
        e.analyzed = ![e.status isEqualToString:@"FAILED"] && ![e.status hasPrefix:@"SKIPPED"];
        NSDictionary *cacheEntry = dict[@"analysis_cache_entry"];
        if (!self.analysisCache) self.analysisCache = [@{@"version": @1,
            @"entries": [NSMutableDictionary dictionary]} mutableCopy];
        if ([cacheEntry isKindOfClass:[NSDictionary class]]) {
            self.analysisCache[@"entries"][inputPath] = cacheEntry;
        } else {
            [self.analysisCache[@"entries"] removeObjectForKey:inputPath];
        }
    } else {
        NSString *st = row[@"status"] ?: @"";
        BOOL published = [st isEqualToString:@"NORMALIZED"] || [st isEqualToString:@"CAP_NORMALIZED"];
        if (st.length) e.status = st;
        e.outputPath = published ? (row[@"output_path"] ?: @"") : @"";
        if (published) {
            e.publishedOutputPath = e.outputPath;
            e.publishedTargetLUFS = @(self.targetLUFS);
        }
        e.reason = row[@"reason"] ?: @"";
        e.warnings = row[@"warnings"] ?: @"";
        e.resultingLufs = published ? (row[@"resulting_lufs"] ?: @"") : @"";
        e.resultingTruePeak = published ? (row[@"resulting_tp"] ?: @"") : @"";
        e.gain = row[@"actual_mp3_gain_db"] ?: @"";
        e.lufs = e.resultingLufs.length ? e.resultingLufs : (row[@"original_lufs"] ?: @"");
        e.truePeak = e.resultingTruePeak.length ? e.resultingTruePeak : (row[@"original_tp"] ?: @"");
    }

    NSNumber *filteredIndex = self.filteredPathIndex[e.path];
    if (filteredIndex) {
        NSUInteger fi = filteredIndex.unsignedIntegerValue;
        NSIndexSet *rows = [NSIndexSet indexSetWithIndex:fi];
        NSIndexSet *cols = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, self.tableView.numberOfColumns)];
        [self.tableView reloadDataForRowIndexes:rows columnIndexes:cols];
        [self updateStatusWidthForEntry:e];
    }

    NSNumber *current = dict[@"current"];
    NSNumber *total = dict[@"total"];
    if (current && total) {
        unsigned long cur = current.unsignedIntegerValue;
        unsigned long tot = total.unsignedIntegerValue;
        if (tot > 0) {
            self.progressBar.doubleValue = (double)cur / (double)tot;
        }
    }
}

- (void)taskDidTerminate:(NSTask *)t {
    NSFileHandle *stdoutHandle = [t.standardOutput fileHandleForReading];
    NSFileHandle *stderrHandle = [t.standardError fileHandleForReading];
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                name:NSFileHandleReadCompletionNotification
                                              object:stdoutHandle];
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                name:NSFileHandleReadCompletionNotification
                                              object:stderrHandle];
    [self processBufferedOutput];
    self.activeTask = nil;
    BOOL quitting = self.terminationPending;
    BOOL cancelled = (t.terminationReason == NSTaskTerminationReasonUncaughtSignal &&
                      (t.terminationStatus == SIGTERM ||
                       (self.cancellationRequested && t.terminationStatus == SIGKILL)) &&
                      !self.workerProtocolError.length);
    BOOL crashed = (t.terminationReason == NSTaskTerminationReasonUncaughtSignal && !cancelled);
    if (self.taskOutputBuffer.length && !self.workerProtocolError.length)
        self.workerProtocolError = @"Worker ended with an incomplete protocol event.";
    if (!cancelled && !crashed && !self.terminalEventReceived && !self.workerProtocolError.length)
        self.workerProtocolError = @"Worker exited without a terminal event.";
    if (!cancelled && !crashed && self.terminalEventReceived) {
        BOOL validResultExit = !self.terminalEventWasFatal &&
            (t.terminationStatus == 0 || t.terminationStatus == 2);
        BOOL validFatalExit = self.terminalEventWasFatal && t.terminationStatus == 1;
        if (!validResultExit && !validFatalExit && !self.workerProtocolError.length)
            self.workerProtocolError = @"Worker event and exit status were inconsistent.";
    }

    NSString *diagnostics = [[NSString alloc] initWithData:self.taskErrorBuffer
                                                   encoding:NSUTF8StringEncoding] ?: @"";
    if (diagnostics.length > 800)
        diagnostics = [[diagnostics substringToIndex:800] stringByAppendingString:@"\n… (truncated)"];

    if (quitting || cancelled) {
        [self cancelCompleted];
    } else if (crashed || self.terminalEventWasFatal || self.workerProtocolError.length) {
        NSString *message = self.workerProtocolError.length ? self.workerProtocolError :
            [NSString stringWithFormat:@"Audio processing stopped unexpectedly (signal %ld).",
                                       (long)t.terminationStatus];
        message = LUFSpotErrorWithDiagnostics(message, diagnostics);
        [self invalidateUnfinishedRequestPaths];
        [self resetInFlightStatus];
        [self restorePublishedOutputAccess];
        [self alertWithTitle:@"LUFSpot error" message:message];
    } else if (!self.activeTaskIsDryRun) {
        // Build the completion message from the captured result line.
        NSMutableArray<NSString *> *paths = [NSMutableArray array];
        if (self.applyOutputPath.length) [paths addObject:[@"Output folder: " stringByAppendingString:self.applyOutputPath]];
        if (self.applyReportPath.length) [paths addObject:[@"CSV report: " stringByAppendingString:self.applyReportPath]];
        NSString *outStr = self.applySummary.length ? self.applySummary :
            @"Processing finished, but no completion summary was returned.";
        if (paths.count) outStr = [outStr stringByAppendingFormat:@"\n\n%@", [paths componentsJoinedByString:@"\n"]];
        NSString *applySummaryCopy = [self.applySummary copy];
        self.lastApplySummary = applySummaryCopy;
        [self showResult:outStr];
    } else {
        [self handleDryRunResult];
        [self resetInFlightStatus];
        if (!self.dryRunDone) [self updateStatusForCount];
    }
    self.taskOutputBuffer = nil;
    self.taskErrorBuffer = nil;
    self.applySummary = nil;
    self.applyOutputPath = nil;
    self.applyReportPath = nil;
    self.activeOperation = nil;
    self.activeRequestPaths = nil;
    self.activeRequestPathSet = nil;
    self.completedRequestPaths = nil;
    self.batchResultStatuses = nil;
    self.unprocessedRequestPaths = nil;
    self.workerProtocolError = nil;
    [self setBusy:NO];
    if (!quitting) [self drainDeferredImports];
    if (quitting) {
        self.terminationPending = NO;
        [NSApp replyToApplicationShouldTerminate:YES];
    }
}

- (void)restorePublishedOutputAccess {
    BOOL hasPublishedOutput = NO;
    for (FileEntry *entry in self.fileList) {
        if ([entry.publishedOutputPath isAbsolutePath]) {
            hasPublishedOutput = YES;
            break;
        }
    }
    // An interrupted worker may have no terminal output root. Use only directories
    // containing outputs it actually returned, including nested album folders.
    if (!self.outputRoot.length) {
        NSString *commonDirectory = nil;
        for (FileEntry *entry in self.fileList) {
            if (![entry.publishedOutputPath isAbsolutePath]) continue;
            NSString *directory = entry.publishedOutputPath.stringByDeletingLastPathComponent;
            if (!commonDirectory) commonDirectory = directory;
            while (![directory isEqualToString:commonDirectory] &&
                   ![directory hasPrefix:[commonDirectory stringByAppendingString:@"/"]] &&
                   ![commonDirectory isEqualToString:@"/"]) {
                commonDirectory = commonDirectory.stringByDeletingLastPathComponent;
            }
        }
        if ([commonDirectory isEqualToString:@"/"]) {
            for (FileEntry *entry in self.fileList) {
                if (entry.publishedOutputPath.isAbsolutePath) {
                    commonDirectory = entry.publishedOutputPath.stringByDeletingLastPathComponent;
                    break;
                }
            }
        }
        self.outputRoot = commonDirectory;
    }
    self.openOutputBtn.hidden = !(hasPublishedOutput && self.outputRoot.length);
}

- (void)clearPreviewForEntry:(FileEntry *)entry reason:(NSString *)reason {
    // Cached source measurements are target-independent. The worker must
    // revalidate their fingerprint before reuse, even after interruption.
    NSDictionary *analysis = self.analysisCache[@"entries"][entry.path][@"analysis"];
    NSNumber *lufs = analysis[@"integrated_lufs"], *peak = analysis[@"true_peak_dbtp"];
    entry.lufs = lufs ? [NSString stringWithFormat:@"%.2f", lufs.doubleValue] : @"";
    entry.truePeak = peak ? [NSString stringWithFormat:@"%.2f", peak.doubleValue] : @"";
    entry.analyzed = NO;
    entry.status = @"";
    entry.gain = @"";
    entry.reason = reason;
    entry.warnings = @"";
    entry.outputPath = @"";
    entry.resultingLufs = @"";
    entry.resultingTruePeak = @"";
}

- (void)invalidateUnfinishedRequestPaths {
    for (NSString *path in self.activeRequestPaths) {
        if ([self.completedRequestPaths containsObject:path]) continue;
        NSNumber *index = self.pathIndex[path];
        if (!index || index.unsignedIntegerValue >= self.fileList.count) continue;
        [self clearPreviewForEntry:self.fileList[index.unsignedIntegerValue]
            reason:@"Analyze this track before retrying."];
    }
}

- (void)cancelCompleted {
    NSUInteger completed = 0;
    for (NSString *path in self.completedRequestPaths) {
        NSNumber *index = self.pathIndex[path];
        if (index && index.unsignedIntegerValue < self.fileList.count) {
            NSString *status = self.fileList[index.unsignedIntegerValue].status;
            if ([status isEqualToString:@"NORMALIZED"] || [status isEqualToString:@"CAP_NORMALIZED"]) completed++;
        }
    }
    [self invalidateUnfinishedRequestPaths];
    self.applyDone = NO;
    self.lastApplySummary = nil;
    [self restorePublishedOutputAccess];
    [self updateFilteredFileList];
    self.statusLabel.stringValue = self.activeTaskIsDryRun ? [NSString stringWithFormat:
        @"Analysis cancelled. %lu ready remaining.", (unsigned long)[self readyInputPathsSelectedOnly:NO].count] :
        [NSString stringWithFormat:@"Normalization cancelled. %lu verified %@ kept. %lu ready remaining.",
            (unsigned long)completed, completed == 1 ? @"copy" : @"copies",
            (unsigned long)[self readyInputPathsSelectedOnly:NO].count];
    self.statusLabel.toolTip = self.statusLabel.stringValue;
}

- (void)resetInFlightStatus {
    for (FileEntry *entry in self.fileList) {
        if ([entry.status isEqualToString:@"processing"]) entry.status = @"";
    }
    [self updateFilteredFileList];
    [self updateStatusForCount];
}

// ---------------------------------------------------------------------------
#pragma mark - Filter support
// ---------------------------------------------------------------------------

- (void)updateFilteredFileList {
    NSSet *selectedPaths = [self selectedInputPaths];
    if (!self.fileList) {
        self.filteredFileList = [NSMutableArray array];
        return;
    }
    
    switch (self.filterMode) {
        case 0: // All
            self.filteredFileList = [NSMutableArray arrayWithArray:self.fileList];
            break;
        case 1: // Failures
            self.filteredFileList = [NSMutableArray array];
            for (FileEntry *e in self.fileList) {
                if ([e.status hasSuffix:@"FAILED"]) {
                    [self.filteredFileList addObject:e];
                }
            }
            break;
        case 2: // Ready
            self.filteredFileList = [NSMutableArray array];
            for (FileEntry *e in self.fileList) {
                if ([e.status isEqualToString:@"READY"] || [e.status isEqualToString:@"CAP_READY"]) {
                    [self.filteredFileList addObject:e];
                }
            }
            break;
    }
    self.filteredPathIndex = [NSMutableDictionary dictionaryWithCapacity:self.filteredFileList.count];
    [self.filteredFileList enumerateObjectsUsingBlock:^(FileEntry *entry, NSUInteger index, BOOL *stop) {
        (void)stop;
        self.filteredPathIndex[entry.path] = @(index);
    }];
    [self.tableView reloadData];
    NSMutableIndexSet *selection = [NSMutableIndexSet indexSet];
    [self.filteredFileList enumerateObjectsUsingBlock:^(FileEntry *entry, NSUInteger index, BOOL *stop) {
        (void)stop;
        if ([selectedPaths containsObject:entry.path]) [selection addIndex:index];
    }];
    [self.tableView selectRowIndexes:selection byExtendingSelection:NO];
    [self updateStatusColumnWidth];
    [self updateNormalizationControls];
}

- (CGFloat)statusWidthForText:(NSString *)text {
    return ceil([text sizeWithAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:12 weight:NSFontWeightMedium]
    }].width) + 24.0;
}

- (void)updateStatusWidthForEntry:(FileEntry *)entry {
    CGFloat width = [self statusWidthForText:LUFSpotStatusMessage(entry)];
    if (width > self.maximumStatusWidth) {
        self.maximumStatusWidth = width;
        [self.tableView tableColumnWithIdentifier:@"status"].width = width;
    }
}

- (void)updateStatusColumnWidth {
    NSTableColumn *column = [self.tableView tableColumnWithIdentifier:@"status"];
    self.maximumStatusWidth = [self statusWidthForText:column.title ?: @"Status"];
    for (FileEntry *entry in self.filteredFileList) {
        self.maximumStatusWidth = MAX(self.maximumStatusWidth,
            [self statusWidthForText:LUFSpotStatusMessage(entry)]);
    }
    column.width = self.maximumStatusWidth;
}

- (void)filterChanged:(id)sender {
    self.filterMode = self.filterControl.selectedSegment;
    [self updateFilteredFileList];
}

// ---------------------------------------------------------------------------
#pragma mark - NSTableViewDataSource
// ---------------------------------------------------------------------------

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    return self.filteredFileList ? self.filteredFileList.count : 0;
}

- (id)tableView:(NSTableView *)tableView objectValueForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.filteredFileList.count) return @"";
    FileEntry *e = self.filteredFileList[row];
    NSString *ident = column.identifier;
    if ([ident isEqualToString:@"name"]) return e.name;
    if ([ident isEqualToString:@"lufs"]) return e.lufs;
    if ([ident isEqualToString:@"truePeak"]) return e.truePeak;
    if ([ident isEqualToString:@"gain"]) return e.gain;
    if ([ident isEqualToString:@"status"]) return LUFSpotStatusMessage(e);
    return @"";
}

- (NSString *)tableView:(NSTableView *)tableView
          toolTipForCell:(NSCell *)cell
                    rect:(NSRectPointer)rect
             tableColumn:(NSTableColumn *)tableColumn
                     row:(NSInteger)row
           mouseLocation:(NSPoint)mouseLocation {
    (void)tableView;
    (void)cell;
    (void)rect;
    (void)mouseLocation;
    if (row < 0 || row >= (NSInteger)self.filteredFileList.count) return nil;
    FileEntry *entry = self.filteredFileList[(NSUInteger)row];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if ([tableColumn.identifier isEqualToString:@"status"]) {
        [parts addObject:LUFSpotStatusLabel(entry.status)];
    }
    if (entry.reason.length && ![parts containsObject:entry.reason]) [parts addObject:entry.reason];
    if (entry.warnings.length && ![parts containsObject:entry.warnings]) [parts addObject:entry.warnings];
    NSString *tooltip = [parts componentsJoinedByString:@"\n"];
    if (tooltip.length > 500) tooltip = [[tooltip substringToIndex:499] stringByAppendingString:@"…"];
    return tooltip.length ? tooltip : nil;
}

- (void)tableView:(NSTableView *)tableView
   willDisplayCell:(id)cell
   forTableColumn:(NSTableColumn *)tableColumn
               row:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.filteredFileList.count) return;

    NSTextFieldCell *c = (NSTextFieldCell *)cell;
    FileEntry *e = self.filteredFileList[row];
    NSString *colTitle = tableColumn.title;
    NSString *cellValue = c.stringValue;
    
    // Set accessibility label for VoiceOver: "Column name, value"
    c.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", colTitle, cellValue];
    
    if (![tableColumn.identifier isEqualToString:@"status"]) return;

    NSString *status = e.status;

    NSColor *color = [NSColor labelColor];
    if ([status isEqualToString:@"FAILED"]) {
        color = [NSColor systemRedColor];
    } else if ([status isEqualToString:@"CAP_READY"] ||
               [status isEqualToString:@"CAP_NORMAL"] ||
               [status isEqualToString:@"CAP_NORMALIZED"] ||
               [status isEqualToString:@"ALREADY_CAP_NORMAL"]) {
        color = [NSColor systemYellowColor];
    } else if ([status isEqualToString:@"NORMAL"] ||
               [status isEqualToString:@"NORMALIZED"] ||
               [status isEqualToString:@"ALREADY_NORMAL"]) {
        color = [NSColor systemGreenColor];
    } else if ([status isEqualToString:@"READY"]) {
        color = [NSColor systemBlueColor];
    }
    [c setTextColor:color];
    [c setFont:[NSFont systemFontOfSize:12 weight:NSFontWeightMedium]];
}

- (NSMenu *)tableView:(NSTableView *)tableView menuForEvent:(NSEvent *)event {
    NSInteger row = [tableView rowAtPoint:[tableView convertPoint:event.locationInWindow fromView:nil]];
    if (row < 0 || row >= (NSInteger)self.filteredFileList.count) return nil;
    
    FileEntry *entry = self.filteredFileList[row];
    
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Row Context Menu"];
    
    NSMenuItem *revealInputItem = [[NSMenuItem alloc] initWithTitle:@"Reveal Input in Finder"
                                                               action:@selector(revealInputInFinder:)
                                                        keyEquivalent:@""];
    revealInputItem.target = self;
    revealInputItem.representedObject = entry;
    [menu addItem:revealInputItem];
    
    if (entry.publishedOutputPath.length &&
        [[NSFileManager defaultManager] fileExistsAtPath:entry.publishedOutputPath]) {
        NSString *title = entry.publishedTargetLUFS ? [NSString stringWithFormat:
            @"Reveal Last Output (target %g LUFS) in Finder", entry.publishedTargetLUFS.doubleValue] :
            @"Reveal Last Output in Finder";
        NSMenuItem *revealOutputItem = [[NSMenuItem alloc] initWithTitle:title
                                                                   action:@selector(revealOutputInFinder:)
                                                            keyEquivalent:@""];
        revealOutputItem.target = self;
        revealOutputItem.representedObject = entry;
        [menu addItem:revealOutputItem];
    }
    
    return menu;
}

- (void)revealInputInFinder:(id)sender {
    NSMenuItem *item = (NSMenuItem *)sender;
    FileEntry *entry = item.representedObject;
    if (entry && entry.path.length) {
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:entry.path]]];
    }
}

- (void)revealOutputInFinder:(id)sender {
    NSMenuItem *item = (NSMenuItem *)sender;
    FileEntry *entry = item.representedObject;
    if (entry) {
        if (entry.publishedOutputPath.length && [[NSFileManager defaultManager] fileExistsAtPath:entry.publishedOutputPath]) {
            [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:entry.publishedOutputPath]]];
        } else if (self.outputRoot.length) {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:self.outputRoot]];
        }
    }
}

// ---------------------------------------------------------------------------
#pragma mark - Open panels
// ---------------------------------------------------------------------------

- (void)showOpenPanelChooseFiles:(BOOL)files
               chooseDirectories:(BOOL)dirs
                    allowedTypes:(nullable NSArray<UTType *> *)types {
    if (self.activeTask || self.operationInProgress) return;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = files;
    panel.canChooseDirectories = dirs;
    panel.allowsMultipleSelection = YES;
    if (types) panel.allowedContentTypes = types;
    if ([panel runModal] == NSModalResponseOK) {
        NSMutableArray *paths = [NSMutableArray array];
        for (NSURL *u in panel.URLs) [paths addObject:u.path];
        [self addFiles:paths];
    }
}

- (void)addMoreFiles:(id)sender {
    [self showOpenPanelChooseFiles:YES
                 chooseDirectories:YES
                      allowedTypes:@[[UTType typeWithIdentifier:@"public.mp3"],
                                     [UTType typeWithIdentifier:@"public.directory"]]];
}

- (void)showSettings:(id)sender {
    if (self.settingsWindow) {
        [self.window endSheet:self.settingsWindow];
        self.settingsWindow = nil;
        return;
    }
    
    NSView *contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 420, 220)];
    contentView.translatesAutoresizingMaskIntoConstraints = NO;
    
    // Section header
    NSTextField *sectionLabel = [[NSTextField alloc] initWithFrame:NSZeroRect];
    sectionLabel.stringValue = @"Output folder";
    sectionLabel.font = [NSFont boldSystemFontOfSize:13];
    sectionLabel.bezeled = NO;
    sectionLabel.drawsBackground = NO;
    sectionLabel.editable = NO;
    sectionLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [contentView addSubview:sectionLabel];
    
    // Default directory row
    NSTextField *dirLabel = [[NSTextField alloc] initWithFrame:NSZeroRect];
    dirLabel.stringValue = @"Save copies inside:";
    dirLabel.font = [NSFont systemFontOfSize:12];
    dirLabel.bezeled = NO;
    dirLabel.drawsBackground = NO;
    dirLabel.editable = NO;
    dirLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [contentView addSubview:dirLabel];
    
    self.settingsDirPathLabel = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.settingsDirPathLabel.stringValue = self.defaultOutputDirectory ?: [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"];
    self.settingsDirPathLabel.font = [NSFont systemFontOfSize:12];
    self.settingsDirPathLabel.bezeled = YES;
    self.settingsDirPathLabel.drawsBackground = YES;
    self.settingsDirPathLabel.editable = NO;
    self.settingsDirPathLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.settingsDirPathLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
        forOrientation:NSLayoutConstraintOrientationHorizontal];
    self.settingsDirPathLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [contentView addSubview:self.settingsDirPathLabel];
    
    NSButton *chooseBtn = [NSButton buttonWithTitle:@"Choose…"
                                           target:self
                                         action:@selector(chooseDirectory:)];
    chooseBtn.translatesAutoresizingMaskIntoConstraints = NO;
    chooseBtn.bezelStyle = NSBezelStylePush;
    [contentView addSubview:chooseBtn];

    NSTextField *folderHint = [NSTextField labelWithString:@"Copies go in the LUFSpot Normalized Audio subfolder."];
    folderHint.font = [NSFont systemFontOfSize:11];
    folderHint.textColor = NSColor.secondaryLabelColor;
    folderHint.translatesAutoresizingMaskIntoConstraints = NO;
    [contentView addSubview:folderHint];
    
    // Ask before apply checkbox
    self.settingsAskCheckbox = [[NSButton alloc] initWithFrame:NSZeroRect];
    [self.settingsAskCheckbox setButtonType:NSButtonTypeSwitch];
    self.settingsAskCheckbox.title = @"Choose a save folder before normalizing";
    self.settingsAskCheckbox.font = [NSFont systemFontOfSize:12];
    self.settingsAskCheckbox.state = self.askBeforeApply ? NSControlStateValueOn : NSControlStateValueOff;
    self.settingsAskCheckbox.translatesAutoresizingMaskIntoConstraints = NO;
    [contentView addSubview:self.settingsAskCheckbox];
    
    // Show notifications checkbox
    self.settingsNotificationsCheckbox = [[NSButton alloc] initWithFrame:NSZeroRect];
    [self.settingsNotificationsCheckbox setButtonType:NSButtonTypeSwitch];
    self.settingsNotificationsCheckbox.title = @"Show notifications on completion";
    self.settingsNotificationsCheckbox.font = [NSFont systemFontOfSize:12];
    self.settingsNotificationsCheckbox.state = self.showNotifications ? NSControlStateValueOn : NSControlStateValueOff;
    self.settingsNotificationsCheckbox.translatesAutoresizingMaskIntoConstraints = NO;
    [contentView addSubview:self.settingsNotificationsCheckbox];
    
    // Done button
    NSButton *doneBtn = [NSButton buttonWithTitle:@"Done"
                                           target:self
                                         action:@selector(saveSettings:)];
    doneBtn.translatesAutoresizingMaskIntoConstraints = NO;
    doneBtn.bezelStyle = NSBezelStylePush;
    doneBtn.keyEquivalent = @"\r";
    [contentView addSubview:doneBtn];
    
    // Layout constraints
    NSDictionary *views = @{
        @"section": sectionLabel,
        @"dirLabel": dirLabel,
        @"dirPath": self.settingsDirPathLabel,
        @"chooseBtn": chooseBtn,
        @"folderHint": folderHint,
        @"askCheckbox": self.settingsAskCheckbox,
        @"notifyCheckbox": self.settingsNotificationsCheckbox,
        @"doneBtn": doneBtn
    };
    
    [contentView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[section]-20-|"
                                            options:0 metrics:nil views:views]];
    [contentView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[dirLabel]-20-|"
                                            options:0 metrics:nil views:views]];
    [contentView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[dirPath]-[chooseBtn(80)]-20-|"
                                            options:0 metrics:nil views:views]];
    [contentView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[folderHint]-20-|"
                                            options:0 metrics:nil views:views]];
    [contentView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[askCheckbox]-20-|"
                                            options:0 metrics:nil views:views]];
    [contentView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[notifyCheckbox]-20-|"
                                            options:0 metrics:nil views:views]];
    [contentView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"H:[doneBtn(80)]-20-|"
                                            options:0 metrics:nil views:views]];
    
    [contentView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"V:|-16-[section]-16-[dirLabel]-4-[dirPath(28)]-4-[folderHint]-16-[askCheckbox]-8-[notifyCheckbox]-20-[doneBtn]-16-|"
                                            options:0 metrics:nil views:views]];
    [contentView addConstraints:
        [NSLayoutConstraint constraintsWithVisualFormat:@"V:[chooseBtn(28)]"
                                            options:0 metrics:nil views:@{@"chooseBtn": chooseBtn}]];
    [contentView addConstraint:
        [NSLayoutConstraint constraintWithItem:chooseBtn
                                     attribute:NSLayoutAttributeCenterY
                                     relatedBy:NSLayoutRelationEqual
                                        toItem:self.settingsDirPathLabel
                                     attribute:NSLayoutAttributeCenterY
                                    multiplier:1.0 constant:0]];
    
    self.settingsWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 420, 220)
                                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
    self.settingsWindow.title = @"Settings";
    self.settingsWindow.delegate = self;
    self.settingsWindow.contentView = contentView;
    self.settingsWindow.releasedWhenClosed = NO;
    NSWindow *settingsSheet = self.settingsWindow;
    __weak typeof(self) weakSelf = self;
    [self.window beginSheet:settingsSheet completionHandler:^(NSModalResponse returnCode) {
        (void)returnCode;
        if (weakSelf.settingsWindow == settingsSheet) weakSelf.settingsWindow = nil;
    }];
}

- (void)windowWillClose:(NSNotification *)notification {
    if (notification.object == self.settingsWindow) self.settingsWindow = nil;
}

- (void)chooseDirectory:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseDirectories = YES;
    panel.canChooseFiles = NO;
    panel.canCreateDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.message = @"Choose a default save folder for normalized audio files";
    panel.prompt = @"Choose";
    
    if ([panel runModal] == NSModalResponseOK) {
        self.settingsDirPathLabel.stringValue = panel.URL.path;
    }
}

- (void)saveSettings:(id)sender {
    NSString *dirPath = self.settingsDirPathLabel.stringValue;
    if (!dirPath.length) dirPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"];
    BOOL isDirectory = NO;
    if (dirPath.length &&
        (![[NSFileManager defaultManager] fileExistsAtPath:dirPath isDirectory:&isDirectory] || !isDirectory)) {
        [self alertWithTitle:@"Invalid output location" message:@"Choose an existing folder."];
        return;
    }
    BOOL askBefore = [self.settingsAskCheckbox state] == NSControlStateValueOn;
    BOOL showNotifications = [self.settingsNotificationsCheckbox state] == NSControlStateValueOn;
    
    [[NSUserDefaults standardUserDefaults] setObject:dirPath forKey:@"LUFSpotDefaultOutputDirectory"];
    [[NSUserDefaults standardUserDefaults] setBool:askBefore forKey:@"LUFSpotAskBeforeApply"];
    [[NSUserDefaults standardUserDefaults] setBool:showNotifications forKey:@"LUFSpotShowNotifications"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    
    self.defaultOutputDirectory = dirPath;
    self.askBeforeApply = askBefore;
    self.showNotifications = showNotifications;
    if (showNotifications) [self setupNotifications];
    
    [self.window endSheet:self.settingsWindow];
    self.settingsWindow = nil;
}

// ---------------------------------------------------------------------------
#pragma mark - Dry run
// ---------------------------------------------------------------------------

- (NSMutableDictionary *)workerRequestForOperation:(NSString *)operation
                                           paths:(NSArray<NSString *> *)paths
                                 outputDirectory:(NSString *)directory {
    NSMutableDictionary *roots = [NSMutableDictionary dictionary];
    NSMutableDictionary *entries = [NSMutableDictionary dictionary];
    NSSet *requested = [NSSet setWithArray:paths];
    for (FileEntry *entry in self.fileList) {
        if (![requested containsObject:entry.path]) continue;
        roots[entry.path] = entry.contentRoot;
        NSDictionary *cached = self.analysisCache[@"entries"][entry.path];
        if (cached) entries[entry.path] = cached;
    }
    NSMutableDictionary *request = [@{
        @"protocol_version": @(LUFSpotWorkerProtocolVersion), @"operation": operation,
        @"paths": paths, @"content_roots": roots, @"target_lufs": @(self.targetLUFS),
        @"output_dir": directory.length ? directory : [NSNull null]
    } mutableCopy];
    if (entries.count) request[@"analysis_cache"] = @{@"version": @1, @"entries": entries};
    return request;
}

- (void)performDryRun:(id)sender {
    (void)sender;
    [self prepareAnalysisSelectedOnly:NO];
}

- (void)performDryRunSelected:(id)sender {
    (void)sender;
    [self prepareAnalysisSelectedOnly:YES];
}

- (void)prepareAnalysisSelectedOnly:(BOOL)selectedOnly {
    if (self.operationInProgress || self.activeTask) return;
    NSSet *selected = selectedOnly ? [self selectedInputPaths] : nil;
    if (![self commitTargetInput]) return;
    NSMutableArray *paths = [NSMutableArray array];
    for (FileEntry *entry in self.fileList) {
        if (!selectedOnly || [selected containsObject:entry.path]) [paths addObject:entry.path];
    }
    if (!paths.count) return;
    // The worker revalidates fingerprints even when reusing measurements.
    [self setBusy:YES];
    self.statusLabel.stringValue = @"Analyzing files…";
    [self launchWorkerWithRequest:[self workerRequestForOperation:@"analyze" paths:paths
        outputDirectory:self.defaultOutputDirectory] isDryRun:YES];
}

- (void)handleDryRunResult {
    // Analysis does not change the folder or links for previously published outputs.
    self.applyDone = NO;
    self.lastApplySummary = nil;
    self.dryRunDone = YES;
    self.targetPreviewStale = NO;
    [self updateFilteredFileList];
    [self updateStatusForCount];

    if (self.showNotifications && self.activeRequestPaths.count) {
        UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:[NSUUID UUID].UUIDString
            content:[self analysisCompletionNotificationContent] trigger:nil];
        [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:request withCompletionHandler:nil];
    }
}

- (NSString *)unprocessedBatchSummary {
    return [NSString stringWithFormat:@"%@ %@ not processed. Analyze before retrying.",
        LUFSpotFileCount(self.unprocessedRequestPaths.count), self.unprocessedRequestPaths.count == 1 ? @"was" : @"were"];
}

- (NSDictionary<NSString *, NSNumber *> *)batchStatusCounts {
    NSMutableDictionary *counts = [NSMutableDictionary dictionary];
    for (NSString *path in self.activeRequestPaths) {
        NSString *status = self.batchResultStatuses[path] ?: @"unprocessed";
        counts[status] = @([counts[status] unsignedIntegerValue] + 1);
    }
    return counts;
}

- (UNMutableNotificationContent *)analysisCompletionNotificationContent {
    NSDictionary<NSString *, NSNumber *> *statusCounts = [self batchStatusCounts];
    NSMutableArray *summaryParts = [NSMutableArray array];
    NSDictionary<NSString *, NSString *> *phrases = @{
        @"READY": @"ready", @"CAP_READY": @"ready (peak-limited)",
        @"NORMAL": @"unchanged", @"ALREADY_NORMAL": @"unchanged",
        @"CAP_NORMAL": @"unable to boost", @"ALREADY_CAP_NORMAL": @"unable to boost",
        @"NORMALIZED": @"normalized", @"CAP_NORMALIZED": @"normalized (peak-limited)",
        @"SKIPPED_NOT_MP3": @"skipped (not MP3)", @"SKIPPED_NOT_FOUND": @"skipped (missing)",
        @"FAILED": @"failed"};
    for (NSString *status in LUFSpotStatusOrder()) {
        NSNumber *count = statusCounts[status];
        if (count.unsignedIntegerValue > 0)
            [summaryParts addObject:[NSString stringWithFormat:@"%@ %@", count, phrases[status] ?: status.lowercaseString]];
    }
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    if ([statusCounts[@"unprocessed"] unsignedIntegerValue])
        [summaryParts addObject:[NSString stringWithFormat:@"%@ unprocessed", statusCounts[@"unprocessed"]]];
    content.title = [statusCounts[@"FAILED"] unsignedIntegerValue] || [statusCounts[@"unprocessed"] unsignedIntegerValue] ?
        @"Analysis finished with errors" : @"Analysis finished";
    content.body = [NSString stringWithFormat:@"%@: %@", LUFSpotFileCount(self.activeRequestPaths.count),
        [summaryParts componentsJoinedByString:@", "]];
    content.sound = [UNNotificationSound defaultSound];
    content.categoryIdentifier = @"DRY_RUN_COMPLETE";
    return content;
}

// ---------------------------------------------------------------------------
#pragma mark - Apply
// ---------------------------------------------------------------------------

- (void)performApply:(id)sender {
    (void)sender;
    [self prepareNormalizationSelectedOnly:NO];
}

- (void)performApplySelected:(id)sender {
    (void)sender;
    [self prepareNormalizationSelectedOnly:YES];
}

- (void)prepareNormalizationSelectedOnly:(BOOL)selectedOnly {
    if (self.operationInProgress || self.activeTask) return;
    if (![self commitTargetInput] || !self.dryRunDone || self.targetPreviewStale) return;
    NSArray *paths = [self readyInputPathsSelectedOnly:selectedOnly];
    if (!paths.count) return;
    [self normalizePaths:paths];
}

- (BOOL)chooseNormalizationOutputDirectory:(NSString * __autoreleasing *)directory {
    *directory = self.defaultOutputDirectory;
    if (!self.askBeforeApply) return YES;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseDirectories = YES;
    panel.canChooseFiles = NO;
    panel.canCreateDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.message = @"Choose where to save normalized audio files";
    panel.prompt = @"Choose";
    if (self.defaultOutputDirectory.length)
        panel.directoryURL = [NSURL fileURLWithPath:self.defaultOutputDirectory];
    if ([panel runModal] != NSModalResponseOK) return NO;
    *directory = panel.URL.path;
    return YES;
}

- (void)normalizePaths:(NSArray<NSString *> *)paths {
    [self setBusy:YES];
    NSString *outputDir = nil;
    if (![self chooseNormalizationOutputDirectory:&outputDir]) {
        [self setBusy:NO];
        [self drainDeferredImports];
        return;
    }

    self.applyDone = NO;
    self.lastApplySummary = nil;
    self.openOutputBtn.hidden = YES;
    self.outputRoot = nil;
    self.statusLabel.stringValue = @"Normalizing files\u2026";

    NSMutableDictionary *request = [self workerRequestForOperation:@"normalize"
        paths:paths outputDirectory:outputDir];
    [self launchWorkerWithRequest:request isDryRun:NO];
}

- (UNMutableNotificationContent *)completionNotificationContent:(NSString *)summary {
    NSDictionary *counts = [self batchStatusCounts];
    BOOL hasFailures = [counts[@"FAILED"] unsignedIntegerValue] > 0;
    BOOL hasUnprocessed = [counts[@"unprocessed"] unsignedIntegerValue] > 0;
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    content.title = hasFailures ? @"Normalization finished with errors" :
        (hasUnprocessed ? @"Some files were not processed" : @"Normalization finished");
    content.body = summary;
    content.sound = [UNNotificationSound defaultSound];
    content.categoryIdentifier = @"APPLY_COMPLETE";
    content.userInfo = @{@"outputPath": self.applyOutputPath ?: @"", @"reportPath": self.applyReportPath ?: @""};
    return content;
}

- (void)showResult:(NSString *)outStr {
    if (self.showNotifications && self.activeRequestPaths.count) {
        UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:[NSUUID UUID].UUIDString
            content:[self completionNotificationContent:outStr] trigger:nil];
        [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:request withCompletionHandler:nil];
    }

    // Batch completion does not invalidate previews for untouched inputs.
    self.applyDone = YES;
    self.openOutputBtn.hidden = !self.outputRoot.length;
    [self updateFilteredFileList];
    [self updateStatusForCount];
}

- (void)openOutputFolder:(id)sender {
    (void)sender;
    if (!self.outputRoot.length) return;
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:self.outputRoot]];
}

// ---------------------------------------------------------------------------
#pragma mark - Alerts
// ---------------------------------------------------------------------------

- (void)alertWithTitle:(NSString *)title message:(NSString *)message {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = title;
    alert.informativeText = message;
    [alert runModal];
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))completionHandler {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSDictionary *userInfo = response.notification.request.content.userInfo;
        NSString *outPath = [userInfo[@"outputPath"] isKindOfClass:[NSString class]]
            ? userInfo[@"outputPath"] : nil;
        NSString *repPath = [userInfo[@"reportPath"] isKindOfClass:[NSString class]]
            ? userInfo[@"reportPath"] : nil;
        NSString *action = response.actionIdentifier;

        if ([action isEqualToString:@"SHOW_APP"] || [action isEqualToString:UNNotificationDefaultActionIdentifier]) {
            [NSApp activateIgnoringOtherApps:YES];
            [self.window makeKeyAndOrderFront:nil];
        } else if ([action isEqualToString:@"DO_APPLY"]) {
            [NSApp activateIgnoringOtherApps:YES];
            [self performApply:nil];
        } else if ([action isEqualToString:@"OPEN_FOLDER"] && outPath.length) {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:outPath]];
        } else if ([action isEqualToString:@"OPEN_REPORT"] && repPath.length) {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:repPath]];
        }
        completionHandler();
    });
}

@end

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
#if LUFSPOT_BUNDLED_RUNTIME
        // Private build verifier. Use the same discovery and startup probe as the UI.
        if (argc == 2 && strcmp(argv[1], "--lufspot-verify-bundle") == 0) {
            AppDelegate *delegate = [AppDelegate new];
            NSString *python = [delegate findPython];
            if (!python.length) {
                fprintf(stderr, "Bundled Python is missing or did not respond.\n");
                return 1;
            }
            NSTask *task = [NSTask new];
            task.executableURL = [NSURL fileURLWithPath:python];
            task.arguments = [delegate workerArguments];
            task.environment = [delegate workerEnvironment];
            NSData *request = [NSJSONSerialization dataWithJSONObject:LUFSpotDependencyRequest() options:0 error:nil];
            NSData *output = LUFSpotRunProbe(task, request, 15.0, LUFSpotMaxDiagnosticBytes);
            NSString *failure = LUFSpotDependencyFailure(task, output);
            if (failure) {
                fprintf(stderr, "%s\n", failure.UTF8String);
                return 1;
            }
            puts("Bundled runtime verified.");
            return 0;
        }
#endif
        NSApplication *app = [NSApplication sharedApplication];
        AppDelegate *del = [[AppDelegate alloc] init];
        app.delegate = del;
        [app run];
    }
    return 0;
}
