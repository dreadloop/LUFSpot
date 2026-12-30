//
//  LUFSpot main.m — native macOS drop-target window.
//
//  This is the app's executable. It:
//    * shows a single drop-target window (a file list with a drop overlay),
//    * accepts file/folder drops both on the app icon (NSApplication openFiles:)
//      and inside the window (ReviewModeView),
//    * offers an "Add Files\u2026" action for files and folders,
//    * lets the user analyze to preview changes, hear them, then normalize or restore files in place.
//
//  The UI uses AppKit; the Python worker owns audio processing.
//  Worker protocol v5 uses JSON stdin and JSON Lines stdout. Normal completion
//  requires one result or fatal_error; cancellation terminates by signal.
//  Finalization waits for exit and pipe EOFs, with bounded drain/kill deadlines.
//
#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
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

static const NSInteger LUFSpotWorkerProtocolVersion = 5;
static const double LUFSpotDefaultTargetLUFS = -14.0;
static const double LUFSpotMinTargetLUFS = -30.0;
static const double LUFSpotMaxTargetLUFS = -5.0;
static const NSInteger LUFSpotTargetDecimalPlaces = 1;
static const NSUInteger LUFSpotMaxEventBytes = 64 * 1024 * 1024;
static const NSUInteger LUFSpotMaxDiagnosticBytes = 64 * 1024;
// The worker builds candidates in folders with this suffix. Never list their contents.
static NSString * const LUFSpotWorkSuffix = @".lufspot_tmp";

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
    // AppKit's inset for field text differs between macOS versions (2 points when linked
    // for macOS 15, 4 for macOS 27). The field editor pads its text by 2 more.
    CGFloat signEnd = 5 + [@"−" sizeWithAttributes:@{NSFontAttributeName: self.font}].width;
    CGFloat textInset = NSMinX([self drawingRectForBounds:frame]) - NSMinX(frame) + 2;
    CGFloat offset = floor(signEnd - textInset);
    frame.origin.x += offset;
    frame.size.width -= offset;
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
#pragma mark - File list container and drop overlay
// ---------------------------------------------------------------------------

static const CGFloat LUFSpotListCornerRadius = 8;

static NSColor *LUFSpotListBorderColor(void) {
    return [NSColor.labelColor colorWithAlphaComponent:0.14];
}

// The empty list doubles as the drop target. Over a populated list, a drag
// tints the rows and shows a compact label instead of hiding them.
@interface DropOverlayView : NSView
@property (nonatomic, strong) NSImageView *glyph;
@property (nonatomic, strong) NSTextField *label;
@property (nonatomic, strong) NSButton *addButton;
@property (nonatomic, assign, getter=isHighlighted) BOOL highlighted;
@property (nonatomic, assign) BOOL emptyState;
@end

@implementation DropOverlayView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.hidden = YES;
        _emptyState = YES;
        NSImageSymbolConfiguration *glyphSize =
            [NSImageSymbolConfiguration configurationWithPointSize:44 weight:NSFontWeightMedium];
        _glyph = [NSImageView imageViewWithImage:[[NSImage imageWithSystemSymbolName:@"waveform"
            accessibilityDescription:nil] imageWithSymbolConfiguration:glyphSize]];
        _glyph.accessibilityElement = NO;
        _label = [NSTextField labelWithString:@""];
        _label.alignment = NSTextAlignmentCenter;
        _addButton = [NSButton buttonWithTitle:@"Add Files…" target:nil action:@selector(addMoreFiles:)];
        _addButton.toolTip = @"Add MP3 files or folders to the list";
        NSStackView *stack = [NSStackView stackViewWithViews:@[_glyph, _label, _addButton]];
        stack.orientation = NSUserInterfaceLayoutOrientationVertical;
        stack.alignment = NSLayoutAttributeCenterX;
        stack.spacing = 14;
        [stack setCustomSpacing:18 afterView:_label];
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [stack.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [stack.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [stack.widthAnchor constraintLessThanOrEqualToAnchor:self.widthAnchor constant:-24],
        ]];
        [self applyState];
    }
    return self;
}
- (BOOL)isOpaque { return NO; }

- (void)applyState {
    BOOL compact = !_emptyState;
    _glyph.hidden = compact;
    _addButton.hidden = compact;
    _label.stringValue = compact ? @"Drop to add" : @"Drop MP3 files or folders here";
    _label.font = [NSFont systemFontOfSize:compact ? 13 : 15 weight:NSFontWeightSemibold];
    _label.textColor = compact ? NSColor.whiteColor : NSColor.labelColor;
    _glyph.contentTintColor = _highlighted ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor;
    self.needsDisplay = YES;
}
- (void)setHighlighted:(BOOL)highlighted {
    _highlighted = highlighted;
    [self applyState];
}
- (void)setEmptyState:(BOOL)emptyState {
    _emptyState = emptyState;
    [self applyState];
}
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSColor *accent = NSColor.controlAccentColor;
    CGFloat lineWidth = _highlighted ? 2 : 1;
    NSRect inner = NSInsetRect(self.bounds, lineWidth / 2, lineWidth / 2);
    NSBezierPath *zone = [NSBezierPath bezierPathWithRoundedRect:inner
        xRadius:LUFSpotListCornerRadius - lineWidth / 2 yRadius:LUFSpotListCornerRadius - lineWidth / 2];
    zone.lineWidth = lineWidth;
    if (_emptyState) {
        // Cover the column headers so the empty list reads as one well.
        [NSColor.controlBackgroundColor setFill];
        [zone fill];
    }
    if (_highlighted) {
        [[accent colorWithAlphaComponent:_emptyState ? 0.10 : 0.14] setFill];
        [zone fill];
        [accent setStroke];
        [zone stroke];
        if (!_emptyState) {
            NSRect pill = NSInsetRect([_label convertRect:_label.bounds toView:self], -16, -7);
            [accent setFill];
            [[NSBezierPath bezierPathWithRoundedRect:pill xRadius:NSHeight(pill) / 2
                yRadius:NSHeight(pill) / 2] fill];
        }
    } else if (_emptyState) {
        [LUFSpotListBorderColor() setStroke];
        [zone stroke];
    }
}
@end

@interface LUFSpotListScrollView : NSScrollView
@end
@implementation LUFSpotListScrollView
- (void)applyBorder {
    self.wantsLayer = YES;
    self.layer.cornerRadius = LUFSpotListCornerRadius;
    self.layer.masksToBounds = YES;
    self.layer.borderWidth = 1;
    // Layer colors do not follow appearance changes on their own.
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.layer.borderColor = LUFSpotListBorderColor().CGColor;
    }];
}
- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    [self applyBorder];
}
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self applyBorder];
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
        NSAccessibilityPostNotificationWithUserInfo(self.dropOverlay,
            NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey: @"Drop MP3 files or folders here",
              NSAccessibilityPriorityKey: @(NSAccessibilityPriorityHigh)});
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
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *lufs;
@property (nonatomic, copy) NSString *truePeak;
@property (nonatomic, copy) NSString *gain;
@property (nonatomic, copy) NSString *status;
@property (nonatomic, copy) NSString *reason;
@property (nonatomic, copy) NSString *warnings;
@property (nonatomic, copy) NSString *resultingLufs;
@property (nonatomic, copy) NSString *resultingTruePeak;
@property (nonatomic, assign) BOOL analyzed;
// Set only when the worker found nothing to undo. Unanalyzed files may be restorable.
@property (nonatomic, assign) BOOL nothingToRestore;
// The identity this row holds in the duplicate index. Replacing a file changes it.
@property (nonatomic, strong) id fileIdentity;
// Shown in place of the status while the worker handles this track. The status
// stays as it was, so filters, counts and eligibility ignore a run's progress.
@property (nonatomic, assign) BOOL processing;
@end

@implementation FileEntry
+ (instancetype)withPath:(NSString *)path {
    FileEntry *e = [[FileEntry alloc] init];
    e.path = path;
    e.name = [path lastPathComponent];
    e.lufs = @"";
    e.truePeak = @"";
    e.gain = @"";
    e.status = @"";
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
            @"CAP_NORMAL": @"Boost unavailable", @"NORMAL": @"Already normal",
            @"NORMALIZED": @"Normalized", @"CAP_NORMALIZED": @"Normalized (peak-limited)",
            @"RESTORED": @"Restored",
            @"ALREADY_CAP_NORMAL": @"Boost unavailable",
            @"ALREADY_NORMAL": @"Already normal",
            @"processing": @"Processing", @"unanalyzed": @"Needs analysis", @"FAILED": @"Failed", @"SKIPPED_NOT_MP3": @"Skipped (not MP3)",
            @"SKIPPED_NOT_FOUND": @"Skipped (missing)"
        };
    });
    return labels[status] ?: status ?: @"Unknown";
}

static NSString *LUFSpotFileCount(NSUInteger count) {
    return [NSString stringWithFormat:@"%lu %@", (unsigned long)count, count == 1 ? @"file" : @"files"];
}

static NSString *LUFSpotNeedAnalysisCount(NSUInteger count) {
    return [NSString stringWithFormat:@"%lu %@ analysis", (unsigned long)count, count == 1 ? @"needs" : @"need"];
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

static NSString *LUFSpotShownStatus(FileEntry *entry) {
    if (entry.processing) return @"processing";
    // An interrupted track's reason already says what to do next.
    if (!entry.status.length && !entry.reason.length) return @"unanalyzed";
    return entry.status ?: @"";
}

static NSString *LUFSpotStatusMessage(FileEntry *entry) {
    // A reason from an earlier run does not describe the track being processed.
    if (entry.processing) return LUFSpotStatusLabel(@"processing");
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSString *label = LUFSpotStatusLabel(LUFSpotShownStatus(entry));
    if (label.length) [parts addObject:label];
    if (entry.reason.length) [parts addObject:entry.reason];
    if (entry.warnings.length && ![entry.warnings isEqualToString:entry.reason]) {
        [parts addObject:entry.warnings];
    }
    return [parts componentsJoinedByString:@" — "];
}

static NSString *LUFSpotDetailMessage(FileEntry *entry) {
    if (entry.processing) return @"";
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (entry.reason.length) [parts addObject:entry.reason];
    if (entry.warnings.length && ![entry.warnings isEqualToString:entry.reason]) [parts addObject:entry.warnings];
    // Worker diagnostics can span lines; a row shows one. Tooltips keep the lines.
    return [[[parts componentsJoinedByString:@" "] componentsSeparatedByCharactersInSet:
        NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
}

// Measurements keep their worker strings; only the on-screen sign changes.
static NSString *LUFSpotDisplayNumber(NSString *value) {
    return [value stringByReplacingOccurrencesOfString:@"-" withString:@"−"];
}

// Worker gain strings are already signed; true-peak strings sign only negatives.
static NSString *LUFSpotDisplayTruePeak(NSString *value) {
    BOOL unsignedNumber = value.length && [NSCharacterSet.decimalDigitCharacterSet characterIsMember:[value characterAtIndex:0]];
    return unsignedNumber ? [@"+" stringByAppendingString:value] : LUFSpotDisplayNumber(value);
}

// One indicator shape for every status; the color carries the category and the
// label carries the detail.
static NSColor *LUFSpotStatusColor(NSString *status) {
    static NSDictionary<NSString *, NSColor *> *colors;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSColor *blue = NSColor.systemBlueColor, *green = NSColor.systemGreenColor;
        NSColor *orange = NSColor.systemOrangeColor, *red = NSColor.systemRedColor;
        NSColor *gray = NSColor.secondaryLabelColor;
        colors = @{
            @"READY": blue, @"CAP_READY": orange, @"CAP_NORMAL": orange, @"ALREADY_CAP_NORMAL": orange,
            @"NORMAL": green, @"ALREADY_NORMAL": green, @"NORMALIZED": green, @"CAP_NORMALIZED": green,
            @"RESTORED": green,
            @"FAILED": red, @"processing": gray, @"unanalyzed": gray, @"SKIPPED_NOT_MP3": gray, @"SKIPPED_NOT_FOUND": gray,
        };
    });
    return colors[status ?: @""];
}

// A ring with a centered dot, drawn rather than taken from a symbol image so
// both parts share an exact center at any scale.
static void LUFSpotDrawStatusIndicator(NSColor *color, NSPoint center) {
    const CGFloat ring = 12, line = 1.5, dot = 6;
    NSBezierPath *outline = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(center.x - (ring - line) / 2,
        center.y - (ring - line) / 2, ring - line, ring - line)];
    outline.lineWidth = line;
    [color setStroke];
    [outline stroke];
    [color setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(center.x - dot / 2, center.y - dot / 2, dot, dot)] fill];
}

// Cell-based rows draw text at the top of the row. Center it for taller rows.
@interface CenteredTextCell : NSTextFieldCell
@end
@implementation CenteredTextCell
- (NSRect)titleRectForBounds:(NSRect)frame {
    NSRect rect = [super titleRectForBounds:frame];
    CGFloat height = ceil(self.font.ascender - self.font.descender + self.font.leading);
    rect.origin.y = NSMinY(frame) + floor((NSHeight(frame) - height) / 2);
    rect.size.height = height;
    return rect;
}
- (void)drawInteriorWithFrame:(NSRect)frame inView:(NSView *)view {
    [super drawInteriorWithFrame:[self titleRectForBounds:frame] inView:view];
}
@end

// Marks the track in the player with a speaker at the end of its File cell.
@interface NameCell : CenteredTextCell
@property (nonatomic, assign) BOOL inPlayer;
@end
@implementation NameCell
- (void)drawInteriorWithFrame:(NSRect)frame inView:(NSView *)view {
    if (self.inPlayer) {
        NSColor *color = self.backgroundStyle == NSBackgroundStyleEmphasized ?
            NSColor.alternateSelectedControlTextColor : NSColor.labelColor;
        NSImage *speaker = [[NSImage imageWithSystemSymbolName:@"speaker.wave.2.fill" accessibilityDescription:nil]
            imageWithSymbolConfiguration:[[NSImageSymbolConfiguration configurationWithPointSize:10
                weight:NSFontWeightRegular] configurationByApplyingConfiguration:
                [NSImageSymbolConfiguration configurationWithHierarchicalColor:color]]];
        NSSize size = speaker.size;
        frame.size.width -= size.width + 6;
        [speaker drawInRect:NSMakeRect(NSMaxX(frame) + 4, round(NSMidY(frame) - size.height / 2), size.width, size.height)
            fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    }
    [super drawInteriorWithFrame:frame inView:view];
}
@end

// The status color lives in the symbol, so the text keeps label colors and stays
// readable in both appearances and on selected rows. The represented object is
// @[status code, label, detail]; the string value stays plain for accessibility.
static const CGFloat LUFSpotStatusSymbolSlot = 24;

@interface StatusCell : CenteredTextCell
@end
@implementation StatusCell
- (void)drawInteriorWithFrame:(NSRect)frame inView:(NSView *)view {
    NSArray<NSString *> *parts = [self.representedObject isKindOfClass:NSArray.class] ? self.representedObject : nil;
    if (parts.count != 3) {
        [super drawInteriorWithFrame:frame inView:view];
        return;
    }
    BOOL emphasized = self.backgroundStyle == NSBackgroundStyleEmphasized;
    NSColor *color = LUFSpotStatusColor(parts[0]);
    // The neutral gray is too dark on the selection color in light mode.
    if (emphasized && [color isEqual:NSColor.secondaryLabelColor])
        color = [NSColor.alternateSelectedControlTextColor colorWithAlphaComponent:0.75];
    if (color) {
        // Round to the pixel grid so the ring and dot stay crisp.
        CGFloat scale = view.window.backingScaleFactor ?: 2;
        NSPoint center = NSMakePoint(round((NSMinX(frame) + 2 + (LUFSpotStatusSymbolSlot - 6) / 2) * scale) / scale,
            round(NSMidY(frame) * scale) / scale);
        LUFSpotDrawStatusIndicator(color, center);
    }
    NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
    paragraph.lineBreakMode = NSLineBreakByTruncatingTail;
    NSColor *primary = emphasized ? NSColor.alternateSelectedControlTextColor : NSColor.labelColor;
    NSColor *secondary = emphasized ? [primary colorWithAlphaComponent:0.75] : NSColor.secondaryLabelColor;
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc] initWithString:parts[1]
        attributes:@{NSFontAttributeName: self.font, NSForegroundColorAttributeName: primary,
            NSParagraphStyleAttributeName: paragraph}];
    if (parts[2].length) {
        NSString *detail = parts[1].length ? [@"   " stringByAppendingString:parts[2]] : parts[2];
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:detail
            attributes:@{NSFontAttributeName: self.font, NSForegroundColorAttributeName: secondary,
                NSParagraphStyleAttributeName: paragraph}]];
    }
    frame.origin.x += LUFSpotStatusSymbolSlot;
    frame.size.width -= LUFSpotStatusSymbolSlot;
    [text drawWithRect:[self titleRectForBounds:frame]
        options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingTruncatesLastVisibleLine];
}
@end

static NSArray<NSString *> *LUFSpotStatusOrder(void) {
    return @[@"READY", @"CAP_READY", @"CAP_NORMAL", @"NORMAL", @"NORMALIZED",
             @"CAP_NORMALIZED", @"ALREADY_CAP_NORMAL", @"ALREADY_NORMAL", @"RESTORED",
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
    } else if ([operation isEqualToString:@"restore"]) {
        statuses = @[@"RESTORED", @"SKIPPED_NOT_MP3", @"SKIPPED_NOT_FOUND", @"FAILED"];
    } else {
        return NO;
    }
    for (NSString *key in row) {
        id value = row[key];
        if ([key isEqualToString:@"can_restore"]) {
            if (![value isKindOfClass:NSNumber.class] ||
                CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID()) return NO;
        } else if (![value isKindOfClass:NSString.class]) {
            return NO;
        }
    }
    NSString *status = row[@"status"];
    return row[@"can_restore"] && status.length && [statuses containsObject:status];
}

// True when the worker replaced the file, so earlier measurements no longer apply.
static BOOL LUFSpotFileWasReplaced(NSString *status) {
    return [@[@"NORMALIZED", @"CAP_NORMALIZED", @"RESTORED"] containsObject:status ?: @""];
}

static NSString *LUFSpotOperationName(NSString *operation) {
    if ([operation isEqualToString:@"analyze"]) return @"Analysis";
    return [operation isEqualToString:@"restore"] ? @"Restore" : @"Normalization";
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
#pragma mark - Worker run
// ---------------------------------------------------------------------------

@class LUFSpotWorker;

@protocol LUFSpotWorkerDelegate <NSObject>
- (void)handleFileStart:(NSString *)path;
- (void)handleProgressLine:(NSDictionary *)dict;
- (void)handleFileDone:(NSDictionary *)dict;
// Sent once, after the process has exited and both of its pipes have closed.
- (void)workerDidFinish:(LUFSpotWorker *)worker;
@end

typedef NS_ENUM(NSInteger, LUFSpotWorkerOutcome) {
    LUFSpotWorkerSucceeded,
    LUFSpotWorkerCancelled,
    LUFSpotWorkerFailed,
};

// One run of the Python worker. It owns the process and its pipes and checks every
// event against the request, so the delegate receives only valid events. Use it on
// the main thread, once per request.
@interface LUFSpotWorker : NSObject
@property (nonatomic, weak) id<LUFSpotWorkerDelegate> delegate;
@property (nonatomic, readonly, copy) NSString *operation;
@property (nonatomic, readonly, copy) NSArray<NSString *> *paths;
@property (nonatomic, readonly, getter=isAnalyzing) BOOL analyzing;
@property (nonatomic, readonly, getter=isRunning) BOOL running;
// The reported status of each finished file.
@property (nonatomic, readonly, strong) NSMutableDictionary<NSString *, NSString *> *statuses;
// The requested files a completed run did not report. Empty until its result event.
@property (nonatomic, readonly, copy) NSSet<NSString *> *unprocessedPaths;
@property (nonatomic, readonly, copy) NSString *summary;
// Valid once the run has finished.
@property (nonatomic, readonly, assign) LUFSpotWorkerOutcome outcome;
@property (nonatomic, readonly, copy) NSString *errorMessage;
- (instancetype)initWithRequest:(NSDictionary *)request;
- (BOOL)startWithPython:(NSString *)python arguments:(NSArray<NSString *> *)arguments
    environment:(NSDictionary<NSString *, NSString *> *)environment error:(NSError **)error;
- (void)cancel;
@end

@interface LUFSpotWorker ()
@property (nonatomic, copy) NSDictionary *request;
@property (nonatomic, copy) NSSet<NSString *> *pathSet;
@property (nonatomic, strong) NSMutableSet<NSString *> *startedPaths;
@property (nonatomic, readwrite, copy) NSSet<NSString *> *unprocessedPaths;
@property (nonatomic, readwrite, copy) NSString *summary;
@property (nonatomic, readwrite, assign) LUFSpotWorkerOutcome outcome;
@property (nonatomic, readwrite, copy) NSString *errorMessage;
@property (nonatomic, strong) NSTask *task;
@property (nonatomic, strong) NSMutableData *outputBuffer;
@property (nonatomic, strong) NSMutableData *errorBuffer;
@property (nonatomic, copy) NSString *protocolError;
@property (nonatomic, assign) BOOL terminalEventReceived;
@property (nonatomic, assign) BOOL cancellationRequested;
@property (nonatomic, assign) BOOL stdoutEOF;
@property (nonatomic, assign) BOOL stderrEOF;
@property (nonatomic, assign) BOOL processTerminated;
@property (nonatomic, assign) BOOL finished;
@end

@implementation LUFSpotWorker

- (instancetype)initWithRequest:(NSDictionary *)request {
    self = [super init];
    if (self) {
        _request = [request copy];
        _operation = [request[@"operation"] copy];
        _paths = [request[@"paths"] isKindOfClass:[NSArray class]] ? [request[@"paths"] copy] : @[];
        _pathSet = [NSSet setWithArray:_paths];
        _startedPaths = [NSMutableSet set];
        _statuses = [NSMutableDictionary dictionary];
        _outputBuffer = [NSMutableData data];
        _errorBuffer = [NSMutableData data];
    }
    return self;
}

- (BOOL)isAnalyzing {
    return [self.operation isEqualToString:@"analyze"];
}

- (BOOL)isRunning {
    return self.task.running;
}

- (BOOL)startWithPython:(NSString *)python arguments:(NSArray<NSString *> *)arguments
    environment:(NSDictionary<NSString *, NSString *> *)environment error:(NSError **)error {
    NSData *requestData = [NSJSONSerialization dataWithJSONObject:self.request options:0 error:error];
    if (!requestData) return NO;

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:python];
    task.arguments = arguments;
    task.environment = environment;
    NSPipe *inputPipe = [NSPipe pipe];
    // Convert a worker's early exit into a write exception rather than SIGPIPE.
    if (fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == -1) {
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{
            NSLocalizedDescriptionKey: @"Could not start audio processing. The input connection failed."}];
        return NO;
    }
    task.standardInput = inputPipe;
    task.standardOutput = [NSPipe pipe];
    task.standardError = [NSPipe pipe];
    NSFileHandle *stdoutHandle = [task.standardOutput fileHandleForReading];
    NSFileHandle *stderrHandle = [task.standardError fileHandleForReading];

    __weak typeof(self) weakSelf = self;
    task.terminationHandler = ^(NSTask *exited) {
        (void)exited;
        dispatch_async(dispatch_get_main_queue(), ^{
            weakSelf.processTerminated = YES;
            [weakSelf finishIfReady];
            // A descendant can retain a pipe after the worker exits. Bound
            // draining so cancellation, completion and quitting cannot hang.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [weakSelf stopDraining]; });
        });
    };

    if (![task launchAndReturnError:error]) {
        [inputPipe.fileHandleForReading closeFile];
        [inputPipe.fileHandleForWriting closeFile];
        [stdoutHandle closeFile];
        [stderrHandle closeFile];
        return NO;
    }
    self.task = task;
    // The child owns the read end. Closing our copy guarantees that its exit
    // releases a writer blocked on a full pipe.
    [inputPipe.fileHandleForReading closeFile];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(readOutput:)
                   name:NSFileHandleReadCompletionNotification object:stdoutHandle];
    [center addObserver:self selector:@selector(readErrorOutput:)
                   name:NSFileHandleReadCompletionNotification object:stderrHandle];
    [stdoutHandle readInBackgroundAndNotify];
    [stderrHandle readInBackgroundAndNotify];
    // A large cached request can exceed pipe capacity. Keep the UI responsive
    // while Python starts reading, including when cancellation interrupts it.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            [inputPipe.fileHandleForWriting writeData:requestData];
        } @catch (NSException *exception) {
            NSString *message = [NSString stringWithFormat:@"Could not send the processing request. %@", exception.reason];
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf handleRequestWriteError:message]; });
        } @finally {
            [inputPipe.fileHandleForWriting closeFile];
        }
    });
    return YES;
}

- (void)cancel {
    self.cancellationRequested = YES;
    [self terminate];
}

- (void)terminate {
    if (!self.running) return;
    [self.task terminate];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!self.finished && self.running && self.task.processIdentifier > 0)
            kill(self.task.processIdentifier, SIGKILL);
    });
}

- (void)failWithProtocolError:(NSString *)message {
    self.protocolError = message;
    [self terminate];
}

- (void)handleRequestWriteError:(NSString *)message {
    // Cancelling closes the pipe before NSTask necessarily reaps the child. That
    // pipe error must not become a backend alert.
    if (self.cancellationRequested || !self.running) return;
    [self failWithProtocolError:message];
}

- (void)readOutput:(NSNotification *)notification {
    NSData *data = notification.userInfo[NSFileHandleNotificationDataItem];
    if (data.length == 0) {
        self.stdoutEOF = YES;
        [self finishIfReady];
        return;
    }
    if (self.outputBuffer.length + data.length > LUFSpotMaxEventBytes) {
        [self failWithProtocolError:@"Worker protocol output exceeded the event size limit."];
    } else {
        [self.outputBuffer appendData:data];
        [self processBufferedOutput];
    }
    [notification.object readInBackgroundAndNotify];
}

- (void)readErrorOutput:(NSNotification *)notification {
    NSData *data = notification.userInfo[NSFileHandleNotificationDataItem];
    if (data.length == 0) {
        self.stderrEOF = YES;
        [self finishIfReady];
        return;
    }
    NSUInteger remaining = LUFSpotMaxDiagnosticBytes - self.errorBuffer.length;
    [self.errorBuffer appendData:[data subdataWithRange:NSMakeRange(0, MIN(remaining, data.length))]];
    [notification.object readInBackgroundAndNotify];
}

- (void)processBufferedOutput {
    // Decode complete lines only. The bounded buffer retains a partial line
    // until the next read notification.
    NSData *newline = [@"\n" dataUsingEncoding:NSUTF8StringEncoding];
    while (YES) {
        NSRange nl = [self.outputBuffer rangeOfData:newline options:0
                                              range:NSMakeRange(0, self.outputBuffer.length)];
        if (nl.location == NSNotFound) return;
        NSData *lineData = [self.outputBuffer subdataWithRange:NSMakeRange(0, nl.location)];
        [self.outputBuffer replaceBytesInRange:NSMakeRange(0, nl.location + 1) withBytes:NULL length:0];

        NSString *line = [[NSString alloc] initWithData:lineData encoding:NSUTF8StringEncoding];
        if (!line) {
            [self failWithProtocolError:@"Worker emitted invalid UTF-8."];
            return;
        }
        if (line.length == 0) continue;
        NSDictionary *event = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
        if (![event isKindOfClass:[NSDictionary class]]) {
            [self failWithProtocolError:@"Worker emitted malformed JSON."];
            return;
        }
        if (![event[@"protocol_version"] isEqual:@(LUFSpotWorkerProtocolVersion)] ||
            ![event[@"operation"] isEqual:self.operation]) {
            [self failWithProtocolError:@"Worker protocol version or operation did not match the request."];
            return;
        }
        NSString *failure = [self handleEvent:event];
        if (failure) self.protocolError = failure;
        if (self.protocolError.length && self.running) {
            [self terminate];
            return;
        }
    }
}

// Checks one event and passes it on. Returns a message when the event ends the run in failure.
- (NSString *)handleEvent:(NSDictionary *)event {
    NSString *type = [event[@"type"] isKindOfClass:[NSString class]] ? event[@"type"] : nil;
    if ([type isEqualToString:@"file_start"]) {
        NSString *path = [event[@"path"] isKindOfClass:[NSString class]] ? event[@"path"] : nil;
        if (self.terminalEventReceived) return @"Worker started a file after its terminal event.";
        if (!path || ![self.pathSet containsObject:path]) return @"Worker started a file outside the request.";
        if ([self.startedPaths containsObject:path] || self.statuses[path])
            return @"Worker started a file more than once.";
        [self.startedPaths addObject:path];
        [self.delegate handleFileStart:path];
        return nil;
    }
    if ([type isEqualToString:@"progress"]) {
        if (self.terminalEventReceived) return @"Worker emitted progress after its terminal event.";
        if (![event[@"path"] isKindOfClass:[NSString class]] || ![self.pathSet containsObject:event[@"path"]])
            return @"Worker emitted progress for an input outside the request.";
        if (!LUFSpotValidProgress(event)) return @"Worker emitted invalid progress fields.";
        [self.delegate handleProgressLine:event];
        return nil;
    }
    if ([type isEqualToString:@"file_done"]) {
        NSDictionary *row = event[@"row"];
        NSString *path = [row isKindOfClass:[NSDictionary class]] ? row[@"input_path"] : nil;
        if (self.terminalEventReceived || ![path isKindOfClass:[NSString class]] || ![path isAbsolutePath])
            return @"Worker emitted an invalid file result.";
        if (![self.pathSet containsObject:path] || self.statuses[path])
            return @"Worker emitted an unexpected or duplicate file result.";
        if (!LUFSpotValidCounts(event) || !LUFSpotValidResultRow(row, self.operation))
            return @"Worker emitted invalid file result fields.";
        self.statuses[path] = row[@"status"];
        [self.delegate handleFileDone:event];
        return nil;
    }
    if ([type isEqualToString:@"result"]) {
        if (self.terminalEventReceived) return @"Worker emitted more than one terminal event.";
        self.terminalEventReceived = YES;
        self.summary = [event[@"summary"] isKindOfClass:[NSString class]] ? event[@"summary"] : nil;
        // Collection may exclude duplicate inodes. Keep returned results and
        // report any missing rows as unprocessed; they cannot normalize again
        // without Analyze.
        NSMutableSet *unprocessed = [self.pathSet mutableCopy];
        [unprocessed minusSet:[NSSet setWithArray:self.statuses.allKeys]];
        self.unprocessedPaths = unprocessed;
        return nil;
    }
    if ([type isEqualToString:@"fatal_error"]) {
        if (self.terminalEventReceived) return @"Worker emitted more than one terminal event.";
        self.terminalEventReceived = YES;
        return [event[@"error"] isKindOfClass:[NSString class]] && [event[@"error"] length]
            ? event[@"error"] : @"Worker reported an unspecified fatal error.";
    }
    return @"Worker emitted an unexpected event type.";
}

- (void)stopDraining {
    if (self.finished) return;
    if (!self.cancellationRequested && !self.protocolError.length)
        self.protocolError = @"Worker pipes did not close after exit.";
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [[self.task.standardOutput fileHandleForReading] closeFile];
    [[self.task.standardError fileHandleForReading] closeFile];
    self.stdoutEOF = YES;
    self.stderrEOF = YES;
    [self finishIfReady];
}

- (void)finishIfReady {
    if (self.finished || !self.processTerminated || !self.stdoutEOF || !self.stderrEOF) return;
    self.finished = YES;
    [self finish];
}

- (void)finish {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self processBufferedOutput];

    int status = self.task.terminationStatus;
    BOOL signalled = self.task.terminationReason == NSTaskTerminationReasonUncaughtSignal;
    BOOL cancelled = signalled && !self.protocolError.length &&
        (status == SIGTERM || (self.cancellationRequested && status == SIGKILL));
    if (!self.protocolError.length) {
        if (self.outputBuffer.length)
            self.protocolError = @"Worker ended with an incomplete protocol event.";
        else if (!signalled && !self.terminalEventReceived)
            self.protocolError = @"Worker exited without a terminal event.";
        // A fatal event always sets the error, so only a result can get here.
        else if (!signalled && status != 0 && status != 2)
            self.protocolError = @"Worker event and exit status were inconsistent.";
    }

    if (cancelled) {
        self.outcome = LUFSpotWorkerCancelled;
    } else if (signalled || self.protocolError.length) {
        self.outcome = LUFSpotWorkerFailed;
        NSString *diagnostics = [[NSString alloc] initWithData:self.errorBuffer encoding:NSUTF8StringEncoding] ?: @"";
        if (diagnostics.length > 800)
            diagnostics = [[diagnostics substringToIndex:800] stringByAppendingString:@"\n… (truncated)"];
        self.errorMessage = LUFSpotErrorWithDiagnostics(self.protocolError.length ? self.protocolError :
            [NSString stringWithFormat:@"Audio processing stopped unexpectedly (signal %d).", status], diagnostics);
    } else {
        self.outcome = LUFSpotWorkerSucceeded;
    }
    [self.delegate workerDidFinish:self];
}

@end

// ---------------------------------------------------------------------------
#pragma mark - AppDelegate
// ---------------------------------------------------------------------------

@interface LUFSpotTableView : NSTableView
@property (nonatomic, copy) NSMenu *(^rowMenu)(NSEvent *);
// Returns YES for a key it handled. The table handles the rest.
@property (nonatomic, copy) BOOL (^onKey)(NSEvent *);
@end
@implementation LUFSpotTableView
- (void)keyDown:(NSEvent *)event {
    if (!self.onKey || !self.onKey(event)) [super keyDown:event];
}
- (NSMenu *)menuForEvent:(NSEvent *)event {
    return self.rowMenu ? self.rowMenu(event) : [super menuForEvent:event];
}
@end

// Reports clicks while it is disabled, so that they can be explained.
@interface LUFSpotVersionControl : NSSegmentedControl
@property (nonatomic, copy) void (^onDisabledClick)(void);
@end
@implementation LUFSpotVersionControl
- (void)mouseDown:(NSEvent *)event {
    if (self.enabled) [super mouseDown:event];
    else if (self.onDisabledClick) self.onDisabledClick();
}
@end

// Receives the keys that its focused control leaves unhandled.
@interface LUFSpotPlayerRow : NSStackView
@property (nonatomic, copy) BOOL (^onKey)(NSEvent *);
@end
@implementation LUFSpotPlayerRow
- (void)keyDown:(NSEvent *)event {
    if (!self.onKey || !self.onKey(event)) [super keyDown:event];
}
@end

// ---------------------------------------------------------------------------
#pragma mark - Playback
// ---------------------------------------------------------------------------

// Rows report gain as 1.5 dB per MP3 step. The audio changes by the exact step.
static double LUFSpotExactGain(NSString *shownGain) {
    return round(shownGain.doubleValue / 1.5) * 20 * log10(2) / 4;
}

static NSString *LUFSpotTimeText(NSTimeInterval seconds) {
    long whole = (long)MAX(0, seconds);
    return whole < 3600 ? [NSString stringWithFormat:@"%ld:%02ld", whole / 60, whole % 60] :
        [NSString stringWithFormat:@"%ld:%02ld:%02ld", whole / 3600, whole / 60 % 60, whole % 60];
}

// Plays one file and never writes to it. MP3 gain only scales the decoded audio, so
// applying a planned gain here sounds the same as the file it would produce.
@interface LUFSpotPlayer : NSObject
@property (nonatomic, readonly) BOOL playing;
@property (nonatomic, readonly) NSTimeInterval duration;
@property (nonatomic, assign) NSTimeInterval position;
@property (nonatomic, assign) double gain; // In dB. Changes take effect during playback.
@property (nonatomic, copy) void (^onPause)(void); // The end of the file, or a change of audio output.
- (instancetype)initWithURL:(NSURL *)url error:(NSError **)error;
- (BOOL)play:(NSError **)error;
- (void)pause;
- (AVAudioEngine *)newEngine;
- (AVAudioPlayerNodeCompletionCallbackType)completionType;
@end

@interface LUFSpotPlayer ()
@property (nonatomic, assign) BOOL playing;
@property (nonatomic, strong) AVAudioFile *file;
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) AVAudioPlayerNode *node;
@property (nonatomic, copy) NSArray<AVAudioUnitEQ *> *gainUnits;
@property (nonatomic, assign) AVAudioFramePosition startFrame;
@property (nonatomic, assign) AVAudioFramePosition lastFrame; // The latest position read during playback.
@property (nonatomic, assign) NSUInteger generation; // Identifies the latest scheduled audio.
@end

@implementation LUFSpotPlayer
- (instancetype)initWithURL:(NSURL *)url error:(NSError **)error {
    self = [super init];
    if (!self) return nil;
    _file = [[AVAudioFile alloc] initForReading:url error:error];
    return _file.length > 0 ? self : nil;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_node stop];
    [_engine stop];
}

- (AVAudioEngine *)newEngine { return [AVAudioEngine new]; }
// Wait until the end has been heard, not only rendered, or slow outputs lose it.
- (AVAudioPlayerNodeCompletionCallbackType)completionType { return AVAudioPlayerNodeCompletionDataPlayedBack; }

- (void)buildEngine {
    self.engine = [self newEngine];
    self.node = [AVAudioPlayerNode new];
    // One unit adds at most 24 dB, and a planned boost can reach 45 dB.
    self.gainUnits = @[[[AVAudioUnitEQ alloc] initWithNumberOfBands:0], [[AVAudioUnitEQ alloc] initWithNumberOfBands:0]];
    AVAudioFormat *format = self.file.processingFormat;
    AVAudioNode *previous = self.node;
    [self.engine attachNode:previous];
    for (AVAudioUnitEQ *unit in self.gainUnits) {
        [self.engine attachNode:unit];
        [self.engine connect:previous to:unit format:format];
        previous = unit;
    }
    [self.engine connect:previous to:self.engine.mainMixerNode format:format];
    self.gain = _gain;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(outputChanged:)
        name:AVAudioEngineConfigurationChangeNotification object:self.engine];
}

- (void)outputChanged:(NSNotification *)notification {
    // Posted on an audio thread after the engine stopped. Pause, as unplugged
    // headphones should not move the sound to the speakers.
    AVAudioEngine *engine = notification.object;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (engine != self.engine) return;
        BOOL wasPlaying = self.playing;
        [self pause];
        [NSNotificationCenter.defaultCenter removeObserver:self name:AVAudioEngineConfigurationChangeNotification object:engine];
        self.engine = nil;
        self.node = nil;
        // Freeing the engine before its notification handler returns can deadlock.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ (void)engine; });
        if (wasPlaying && self.onPause) self.onPause();
    });
}

- (void)setGain:(double)gain {
    _gain = gain;
    for (AVAudioUnitEQ *unit in self.gainUnits)
        unit.globalGain = (float)MAX(-96, MIN(24, gain / self.gainUnits.count));
}

- (NSTimeInterval)duration { return self.file.length / self.file.processingFormat.sampleRate; }

- (AVAudioFramePosition)frame {
    if (!self.playing) return self.startFrame;
    AVAudioTime *rendered = self.node.lastRenderTime;
    // Until the first render the time is invalid, and converting it raises an exception.
    AVAudioTime *played = rendered.sampleTimeValid ? [self.node playerTimeForNodeTime:rendered] : nil;
    // A change of audio output stops the engine, which then reports no time.
    if (played.sampleTimeValid) self.lastFrame = MIN(self.file.length, self.startFrame + (AVAudioFramePosition)(
        MAX(0, played.sampleTime) / played.sampleRate * self.file.processingFormat.sampleRate));
    return self.lastFrame;
}

- (NSTimeInterval)position { return self.frame / self.file.processingFormat.sampleRate; }

- (void)setPosition:(NSTimeInterval)position {
    BOOL resume = self.playing;
    [self pause];
    self.startFrame = (AVAudioFramePosition)(MAX(0, MIN(position, self.duration)) * self.file.processingFormat.sampleRate);
    // Seeking to the end finishes the track, as playing to the end does.
    BOOL ended = self.startFrame >= self.file.length;
    if (ended) self.startFrame = 0;
    if (resume && (ended || ![self play:nil]) && self.onPause) self.onPause();
}

- (BOOL)play:(NSError **)error {
    if (self.playing) return YES;
    if (!self.engine) [self buildEngine];
    if (!self.engine.isRunning && ![self.engine startAndReturnError:error]) return NO;
    self.lastFrame = self.startFrame;
    NSUInteger generation = ++self.generation;
    __weak typeof(self) weakSelf = self;
    [self.node scheduleSegment:self.file startingFrame:self.startFrame
        frameCount:(AVAudioFrameCount)MIN(self.file.length - self.startFrame, UINT32_MAX) atTime:nil
        completionCallbackType:self.completionType
        completionHandler:^(AVAudioPlayerNodeCompletionCallbackType type) {
            (void)type;
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf finishGeneration:generation]; });
        }];
    // The output can change after the engine starts. Playing a stopped engine raises.
    @try {
        [self.node play];
    } @catch (NSException *exception) {
        (void)exception;
        [self.node stop];
        return NO;
    }
    self.playing = YES;
    return YES;
}

// Stopping a node also completes its segment, so ignore every segment but the latest.
- (void)finishGeneration:(NSUInteger)generation {
    if (generation != self.generation || !self.playing) return;
    // A change of audio output also completes the segment, by stopping the engine.
    BOOL ended = self.engine.isRunning;
    [self pause];
    if (ended) self.startFrame = 0;
    if (self.onPause) self.onPause();
}

- (void)pause {
    if (!self.playing) return;
    self.startFrame = self.frame;
    self.playing = NO;
    self.generation++;
    [self.node stop];
    [self.engine pause];
}
@end

// Peak levels for drawing a file, read in the background as the file decodes.
@interface LUFSpotWaveform : NSObject
@property (atomic, assign) BOOL cancelled;
@property (nonatomic, readonly) NSUInteger count;
@property (nonatomic, readonly) const float *peaks; // Main thread only.
- (void)readURL:(NSURL *)url update:(void (^)(void))update;
@end

enum { LUFSpotWaveformPeaks = 600 };

@implementation LUFSpotWaveform {
    float _peaks[LUFSpotWaveformPeaks];
}
- (NSUInteger)count { return LUFSpotWaveformPeaks; }
- (const float *)peaks { return _peaks; }

- (void)readURL:(NSURL *)url update:(void (^)(void))update {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        AVAudioFile *file = [[AVAudioFile alloc] initForReading:url error:nil];
        AVAudioPCMBuffer *buffer = file ? [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat
            frameCapacity:16384] : nil;
        if (!buffer || file.length <= 0) return;
        NSMutableData *data = [NSMutableData dataWithLength:LUFSpotWaveformPeaks * sizeof(float)];
        float *peaks = data.mutableBytes;
        void (^publish)(void) = ^{
            NSData *copy = [data copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.cancelled) return;
                memcpy(self->_peaks, copy.bytes, copy.length);
                update();
            });
        };
        NSUInteger index = 0, published = 0;
        AVAudioFramePosition frame = 0;
        while (!self.cancelled && [file readIntoBuffer:buffer error:nil] && buffer.frameLength) {
            for (AVAudioFrameCount i = 0; i < buffer.frameLength; i++, frame++) {
                index = MIN((NSUInteger)(frame * LUFSpotWaveformPeaks / file.length), (NSUInteger)LUFSpotWaveformPeaks - 1);
                for (AVAudioChannelCount channel = 0; channel < buffer.format.channelCount; channel++)
                    peaks[index] = MAX(peaks[index], fabsf(buffer.floatChannelData[channel][i]));
            }
            if (index >= published + 30) {
                published = index;
                publish();
            }
        }
        publish();
    });
}
@end

// Shows the level of the whole track at the gain being played. Click or drag to seek.
@interface LUFSpotWaveformView : NSView
@property (nonatomic, strong) LUFSpotWaveform *waveform;
@property (nonatomic, assign) double gain; // In dB.
@property (nonatomic, assign) NSTimeInterval duration;
@property (nonatomic, assign) NSTimeInterval position;
@property (nonatomic, assign) BOOL dragging;
@property (nonatomic, copy) void (^onDrag)(void);
@property (nonatomic, copy) void (^onSeek)(NSTimeInterval);
@end

@implementation LUFSpotWaveformView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.accessibilityElement = YES;
        self.accessibilityRole = NSAccessibilitySliderRole;
        self.accessibilityLabel = @"Playback position";
    }
    return self;
}

- (void)setWaveform:(LUFSpotWaveform *)waveform { _waveform = waveform; self.needsDisplay = YES; }
- (void)setGain:(double)gain { if (_gain != gain) { _gain = gain; self.needsDisplay = YES; } }
- (void)setPosition:(NSTimeInterval)position { if (_position != position) { _position = position; self.needsDisplay = YES; } }

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    const CGFloat bar = 2, pitch = 3;
    CGFloat width = NSWidth(self.bounds), height = NSHeight(self.bounds);
    NSUInteger bars = (NSUInteger)MAX(0, floor((width + pitch - bar) / pitch));
    if (!bars) return;
    double scale = pow(10, self.gain / 20), played = self.duration > 0 ? self.position / self.duration : 0;
    NSUInteger count = self.waveform.count;
    for (NSUInteger i = 0; i < bars; i++) {
        float peak = 0;
        for (NSUInteger j = i * count / bars; j < MAX((i + 1) * count / bars, i * count / bars + 1) && j < count; j++)
            peak = MAX(peak, self.waveform.peaks[j]);
        CGFloat level = MAX(1, MIN(1, peak * scale) * height);
        [(double)i / bars < played ? NSColor.labelColor : NSColor.secondaryLabelColor setFill];
        NSRectFillUsingOperation(NSMakeRect(i * pitch, (height - level) / 2, bar, level), NSCompositingOperationSourceOver);
    }
    [NSColor.labelColor setFill];
    NSRectFillUsingOperation(NSMakeRect(MIN(round(played * width), width - 1), 0, 1, height), NSCompositingOperationSourceOver);
}

- (void)seekTo:(NSTimeInterval)position {
    self.position = MAX(0, MIN(position, self.duration));
    if (self.onSeek) self.onSeek(self.position);
    NSAccessibilityPostNotification(self, NSAccessibilityValueChangedNotification);
}

- (void)trackMouse:(NSEvent *)event {
    CGFloat x = [self convertPoint:event.locationInWindow fromView:nil].x;
    self.position = MAX(0, MIN(1, x / MAX(1, NSWidth(self.bounds)))) * self.duration;
    if (self.onDrag) self.onDrag();
}
- (void)mouseDown:(NSEvent *)event { self.dragging = YES; [self trackMouse:event]; }
- (void)mouseDragged:(NSEvent *)event { if (self.dragging) [self trackMouse:event]; }
- (void)mouseUp:(NSEvent *)event {
    if (!self.dragging) return;
    [self trackMouse:event];
    self.dragging = NO;
    [self seekTo:self.position];
}

// Take focus only from keyboard navigation, so a click leaves the list's keys working.
- (BOOL)acceptsFirstResponder {
    return NSApp.isFullKeyboardAccessEnabled && NSApp.currentEvent.type != NSEventTypeLeftMouseDown;
}
- (NSRect)focusRingMaskBounds { return self.bounds; }
- (void)drawFocusRingMask { NSRectFill(self.bounds); }
- (void)keyDown:(NSEvent *)event {
    unichar key = event.charactersIgnoringModifiers.length ? [event.charactersIgnoringModifiers characterAtIndex:0] : 0;
    if (key == NSLeftArrowFunctionKey) [self accessibilityPerformDecrement];
    else if (key == NSRightArrowFunctionKey) [self accessibilityPerformIncrement];
    else [super keyDown:event];
}

- (id)accessibilityValue {
    return [NSString stringWithFormat:@"%@ of %@", LUFSpotTimeText(self.position), LUFSpotTimeText(self.duration)];
}
- (BOOL)accessibilityPerformIncrement { [self seekTo:self.position + 5]; return YES; }
- (BOOL)accessibilityPerformDecrement { [self seekTo:self.position - 5]; return YES; }
@end

// ---------------------------------------------------------------------------
#pragma mark - Dock progress
// ---------------------------------------------------------------------------

@interface DockProgressView : NSView
@property (nonatomic, assign) double fraction;
@end
@implementation DockProgressView
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    // A content view replaces the whole tile, so draw the icon too. AppKit supplies it
    // in the person's icon appearance (default, dark, clear, or tinted).
    [NSApp.applicationIconImage drawInRect:self.bounds];

    // The dark track and light edge keep the bar readable over every icon appearance.
    // It sits below the waveform. Sizes are fractions of the tile, which the Dock scales.
    CGFloat side = NSWidth(self.bounds);
    NSRect track = NSMakeRect(side * 0.19, side * 0.145, side * 0.62, side * 0.11);
    CGFloat edge = side * 0.012, radius = NSHeight(track) / 2;
    [[NSColor colorWithWhite:0 alpha:0.55] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:radius yRadius:radius] fill];
    NSBezierPath *outline = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(track, edge / 2, edge / 2)
                                                            xRadius:radius - edge / 2 yRadius:radius - edge / 2];
    outline.lineWidth = edge;
    [[NSColor colorWithWhite:1 alpha:0.55] setStroke];
    [outline stroke];

    if (self.fraction <= 0) return;
    NSRect fill = NSInsetRect(track, edge * 2, edge * 2);
    CGFloat height = NSHeight(fill);
    fill.size.width = height + (NSWidth(fill) - height) * MIN(self.fraction, 1);
    [NSColor.whiteColor setFill];
    [[NSBezierPath bezierPathWithRoundedRect:fill xRadius:height / 2 yRadius:height / 2] fill];
}
@end

// Shows a run's progress on the Dock icon. The bar waits before it appears and then stays
// for a moment, so a short run does not make the icon flicker.
@interface LUFSpotDockProgress : NSObject
@property (nonatomic, assign) NSTimeInterval showDelay;
@property (nonatomic, assign) NSTimeInterval minimumDuration;
- (instancetype)initWithTile:(NSDockTile *)tile;
- (void)start;
- (void)updateFraction:(double)fraction;
- (void)finish;
@end

@interface LUFSpotDockProgress ()
@property (nonatomic, strong) NSDockTile *tile;
@property (nonatomic, strong) DockProgressView *view;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, assign) BOOL active;
@property (nonatomic, assign) CFTimeInterval shownAt;
@end

@implementation LUFSpotDockProgress
- (instancetype)initWithTile:(NSDockTile *)tile {
    self = [super init];
    if (self) {
        _tile = tile;
        _showDelay = 1.0;
        _minimumDuration = 0.5;
    }
    return self;
}

- (void)schedule:(SEL)action after:(NSTimeInterval)delay {
    [self.timer invalidate];
    self.timer = [NSTimer timerWithTimeInterval:delay target:self selector:action userInfo:nil repeats:NO];
    // Common modes keep this running while a menu or an alert is open.
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
}

- (void)start {
    if (self.active) return;
    [self clear];
    self.active = YES;
    self.view = [[DockProgressView alloc] initWithFrame:NSMakeRect(0, 0, self.tile.size.width, self.tile.size.height)];
    [self schedule:@selector(show) after:self.showDelay];
}

- (void)show {
    self.shownAt = CACurrentMediaTime();
    self.tile.contentView = self.view;
    [self.tile display];
}

- (void)updateFraction:(double)fraction {
    if (!self.active) return;
    // Whole percents bound the redraws of a large batch.
    double shown = floor(fraction * 100) / 100;
    if (shown == self.view.fraction) return;
    self.view.fraction = shown;
    if (self.tile.contentView) [self.tile display];
}

- (void)finish {
    if (!self.active) return;
    self.active = NO;
    NSTimeInterval remaining = self.minimumDuration - (CACurrentMediaTime() - self.shownAt);
    if (self.tile.contentView && remaining > 0) [self schedule:@selector(clear) after:remaining];
    else [self clear];
}

- (void)clear {
    [self.timer invalidate];
    self.timer = nil;
    self.view = nil;
    if (!self.tile.contentView) return;
    self.tile.contentView = nil;
    [self.tile display];
}
@end

@interface AppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, UNUserNotificationCenterDelegate, NSMenuItemValidation, LUFSpotWorkerDelegate>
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
@property (nonatomic, strong) NSButton *cancelBtn;
@property (nonatomic, strong) NSProgressIndicator *progressBar;
@property (nonatomic, strong) LUFSpotDockProgress *dockProgress; // Mirrors progressBar.
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSStackView *statusRow;

// The player takes the status row's place while a track is loaded in it.
@property (nonatomic, strong) LUFSpotPlayerRow *playerRow;
@property (nonatomic, strong) NSButton *playBtn;
@property (nonatomic, strong) NSButton *openPlayerBtn; // In the status row, where playBtn appears once the player opens.
@property (nonatomic, strong) NSButton *closePlayerBtn;
@property (nonatomic, strong) NSTextField *playerNameLabel;
@property (nonatomic, strong) LUFSpotWaveformView *waveformView;
@property (nonatomic, strong) NSTextField *playerTimeLabel;
@property (nonatomic, strong) NSLayoutConstraint *playerTimeWidth;
@property (nonatomic, strong) LUFSpotVersionControl *versionControl;
@property (nonatomic, strong) NSPopover *versionHint; // Before, After
@property (nonatomic, strong) NSTextField *playerLevelLabel;
@property (nonatomic, strong) LUFSpotPlayer *player;
@property (nonatomic, strong) FileEntry *playerEntry;
@property (nonatomic, assign) BOOL prefersAfter; // Carries over from track to track.
@property (nonatomic, strong) NSTimer *playerTimer;
@property (nonatomic, assign) BOOL reloadingList;
@property (nonatomic, assign) BOOL replacingFiles; // Normalizing or restoring.
@property (nonatomic, copy) NSString *analysisProgress; // Nil unless an analysis is running.
@property (nonatomic, copy) NSSet<NSString *> *analysisPaths;
@property (nonatomic, copy) NSString *typedPrefix;
@property (nonatomic, assign) NSTimeInterval typedTime;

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
    @property (nonatomic, copy) NSString *finishedOperation; // The change that set applyDone.
    @property (nonatomic, assign) NSInteger filterMode; // 0=All, 1=Failures, 2=Ready

    // Settings
    @property (nonatomic, assign) BOOL showNotifications;
    @property (nonatomic, strong) NSWindow *settingsWindow;
    @property (nonatomic, strong) NSWindow *helpWindow;
    @property (nonatomic, strong) NSButton *settingsNotificationsCheckbox;

    // Worker runs
    @property (nonatomic, strong) LUFSpotWorker *worker;
    @property (nonatomic, assign) BOOL operationInProgress; // Also covers the search for Python before a run.
    @property (nonatomic, assign) NSUInteger workerLaunchGeneration;
    @property (nonatomic, assign) BOOL terminationPending;
    @property (nonatomic, strong) NSMutableDictionary *analysisCache;
    @property (nonatomic, strong) NSMutableArray<NSArray<NSString *> *> *deferredImports;
    @property (nonatomic, assign) CGFloat maximumStatusWidth;
    @property (nonatomic, assign) BOOL fittingStatusColumn;
    @end

@implementation AppDelegate

- (instancetype)init {
    self = [super init];
    if (self) {
        _targetLUFS = LUFSpotDefaultTargetLUFS;
        _targetInputValid = YES;
        _targetDefaults = [NSUserDefaults standardUserDefaults];
        _dockProgress = [[LUFSpotDockProgress alloc] initWithTile:NSApp.dockTile];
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
    self.openPlayerBtn.enabled = !self.replacingFiles && self.tableView.numberOfSelectedRows > 0;
    self.openPlayerBtn.toolTip = self.tableView.numberOfSelectedRows > 0 ? @"Play (Space)" : @"Select a track to play.";
    if (self.operationInProgress) {
        self.applyBtn.enabled = NO;
        self.applySelectedBtn.enabled = NO;
        self.dryRunBtn.enabled = NO;
        self.dryRunSelectedBtn.enabled = NO;
        // Readiness changes during a batch. Show only the live selection count
        // rather than rescan the file list for every streamed result.
        NSUInteger count = [self selectedInputPaths].count;
        self.selectionLabel.stringValue = count ? [NSString stringWithFormat:@"%lu selected",
            (unsigned long)count] : @"";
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
    self.selectionLabel.stringValue = selected.count ? [NSString stringWithFormat:@"%lu selected, %lu ready",
        (unsigned long)selected.count, (unsigned long)(previewValid ? selectedReady : 0)] : @"";
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    (void)notification;
    [self updateNormalizationControls];
    if (!self.reloadingList) [self refreshPlayer];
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
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"LUFSpotShowNotifications": @NO}];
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
    UNNotificationAction *showAppAction = [UNNotificationAction actionWithIdentifier:@"SHOW_APP"
        title:@"Show App" options:UNNotificationActionOptionForeground];
    UNNotificationAction *applyAction = [UNNotificationAction actionWithIdentifier:@"DO_APPLY"
        title:@"Normalize All" options:UNNotificationActionOptionForeground];
    UNNotificationCategory *applyCategory = [UNNotificationCategory categoryWithIdentifier:@"APPLY_COMPLETE"
        actions:@[showAppAction] intentIdentifiers:@[] options:UNNotificationCategoryOptionCustomDismissAction];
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
                        action:@selector(showAbout:)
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
    // The list buttons keep their own shortcuts: Delete removes and Return
    // normalizes all. Menu items repeat only shortcuts that need a modifier.
    [fileMenu addItemWithTitle:@"Remove from List" action:@selector(removeSelected:) keyEquivalent:@""];
    [fileMenu addItem:[NSMenuItem separatorItem]];
    [fileMenu addItemWithTitle:@"Play" action:@selector(togglePlayback:) keyEquivalent:@""];
    [fileMenu addItem:[NSMenuItem separatorItem]];
    [fileMenu addItemWithTitle:@"Analyze Selected" action:@selector(performDryRunSelected:) keyEquivalent:@""];
    [fileMenu addItemWithTitle:@"Analyze All" action:@selector(performDryRun:) keyEquivalent:@"r"];
    [fileMenu addItemWithTitle:@"Normalize Selected" action:@selector(performApplySelected:) keyEquivalent:@""];
    [fileMenu addItemWithTitle:@"Normalize All" action:@selector(performApply:) keyEquivalent:@""];
    [fileMenu addItemWithTitle:@"Restore Original" action:@selector(restoreSelected:) keyEquivalent:@""];
    [fileMenu addItemWithTitle:@"Cancel" action:@selector(cancelTask:) keyEquivalent:@"."];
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
    if (!self.worker.running) {
        self.workerLaunchGeneration++;
        return NSTerminateNow;
    }
    if (self.terminationPending) return NSTerminateLater;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [LUFSpotOperationName(self.worker.operation) stringByAppendingString:@" is in progress"];
    alert.informativeText = @"Cancel the run and quit, or keep LUFSpot open until it finishes.";
    [alert addButtonWithTitle:@"Keep Working"];
    [alert addButtonWithTitle:@"Cancel Run and Quit"];
    if ([alert runModal] == NSAlertFirstButtonReturn) {
        [self.window makeKeyAndOrderFront:nil];
        return NSTerminateCancel;
    }

    self.terminationPending = YES;
    [self.worker cancel];
    return NSTerminateLater;
}

// ---------------------------------------------------------------------------
#pragma mark - Window construction

- (NSTextField *)sheetHeading:(NSString *)title {
    NSTextField *heading = [NSTextField labelWithString:title];
    heading.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    return heading;
}

- (NSTextField *)wrappingLabel:(NSString *)text size:(CGFloat)size width:(CGFloat)width {
    NSTextField *label = [NSTextField wrappingLabelWithString:text];
    label.font = [NSFont systemFontOfSize:size];
    label.textColor = NSColor.secondaryLabelColor;
    label.selectable = NO;
    label.preferredMaxLayoutWidth = width;
    return label;
}

// Builds a sheet with stacked content above a trailing Done button.
- (NSWindow *)sheetWithContent:(NSStackView *)stack done:(NSButton *)done {
    done.keyEquivalent = @"\r";
    done.translatesAutoresizingMaskIntoConstraints = NO;
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    NSView *contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 420, 240)];
    [contentView addSubview:stack];
    [contentView addSubview:done];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:contentView.topAnchor constant:20],
        [stack.leadingAnchor constraintEqualToAnchor:contentView.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor constant:-20],
        [done.topAnchor constraintEqualToAnchor:stack.bottomAnchor constant:20],
        [done.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor constant:-20],
        [done.bottomAnchor constraintEqualToAnchor:contentView.bottomAnchor constant:-20],
        [done.widthAnchor constraintGreaterThanOrEqualToConstant:80],
    ]];
    NSWindow *sheet = [[NSWindow alloc] initWithContentRect:contentView.frame
        styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    sheet.contentView = contentView;
    [sheet setContentSize:contentView.fittingSize];
    sheet.releasedWhenClosed = NO;
    sheet.initialFirstResponder = done;
    return sheet;
}

- (void)closeHelp:(NSButton *)sender {
    [self.window endSheet:sender.window];
}

- (void)showHelp:(id)sender {
    (void)sender;
    if (self.helpWindow) return;
    NSArray<NSArray<NSString *> *> *steps = @[
        @[@"plus.circle", @"Add", @"Add MP3 files or folders."],
        @[@"waveform", @"Analyze", @"Analyze All or Analyze Selected previews the gain changes."],
        @[@"speaker.wave.2", @"Listen", (@"Press Space to play the selected track. Press the Left and Right "
            "Arrow keys to switch between Before and After.")],
        @[@"checkmark.circle", @"Normalize", (@"Normalize All or Normalize Selected replaces your original files "
            "once their new versions pass verification. LUFSpot does not keep backup copies.")],
        @[@"arrow.uturn.backward.circle", @"Restore", (@"To undo a change, select a track and choose "
            "File > Restore Original. This also undoes earlier changes recorded by other MP3 gain tools.")],
    ];
    NSMutableArray<NSArray<NSView *> *> *rows = [NSMutableArray array];
    for (NSArray<NSString *> *step in steps) {
        NSImageView *icon = [NSImageView imageViewWithImage:[[NSImage imageWithSystemSymbolName:step[0]
            accessibilityDescription:nil] imageWithSymbolConfiguration:
            [NSImageSymbolConfiguration configurationWithPointSize:20 weight:NSFontWeightRegular]]];
        icon.contentTintColor = NSColor.controlAccentColor;
        icon.accessibilityElement = NO;
        NSTextField *title = [NSTextField labelWithString:step[1]];
        title.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
        NSTextField *body = [self wrappingLabel:step[2] size:12 width:330];
        NSStackView *text = [NSStackView stackViewWithViews:@[title, body]];
        text.orientation = NSUserInterfaceLayoutOrientationVertical;
        text.alignment = NSLayoutAttributeLeading;
        text.spacing = 2;
        [rows addObject:@[icon, text]];
    }
    NSGridView *grid = [NSGridView gridViewWithViews:rows];
    grid.rowSpacing = 14;
    grid.columnSpacing = 12;
    [grid columnAtIndex:0].xPlacement = NSGridCellPlacementCenter;
    [grid columnAtIndex:0].width = 28;
    for (NSInteger i = 0; i < grid.numberOfRows; i++) [grid rowAtIndex:i].yPlacement = NSGridCellPlacementTop;

    NSBox *rule = [[NSBox alloc] initWithFrame:NSZeroRect];
    rule.boxType = NSBoxSeparator;
    NSMutableArray<NSView *> *notes = [NSMutableArray array];
    for (NSString *note in @[
        [NSString stringWithFormat:@"The default target is %@ LUFS. You can choose %@ to %@ LUFS "
            "with up to one decimal place.", LUFSpotDisplayNumber([NSString stringWithFormat:@"%g", LUFSpotDefaultTargetLUFS]),
            LUFSpotDisplayNumber([NSString stringWithFormat:@"%g", LUFSpotMinTargetLUFS]),
            LUFSpotDisplayNumber([NSString stringWithFormat:@"%g", LUFSpotMaxTargetLUFS])],
        LUFSpotDisplayNumber(@"MP3 gain changes in steps of about 1.5 dB. Boosted output must stay at or below -1 dBTP."),
        @"Files that need no gain change are not modified."]) {
        [notes addObject:[self wrappingLabel:note size:11 width:370]];
    }
    NSStackView *noteStack = [NSStackView stackViewWithViews:notes];
    noteStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    noteStack.alignment = NSLayoutAttributeLeading;
    noteStack.spacing = 6;

    NSStackView *stack = [NSStackView stackViewWithViews:@[[self sheetHeading:@"LUFSpot Help"], grid, rule, noteStack]];
    stack.spacing = 16;
    [rule.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    NSButton *done = [NSButton buttonWithTitle:@"Done" target:self action:@selector(closeHelp:)];
    NSWindow *sheet = [self sheetWithContent:stack done:done];
    self.helpWindow = sheet;
    __weak typeof(self) weakSelf = self;
    [self.window beginSheet:sheet completionHandler:^(NSModalResponse returnCode) {
        (void)returnCode;
        if (weakSelf.helpWindow == sheet) weakSelf.helpWindow = nil;
    }];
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

- (NSTableColumn *)addColumn:(NSString *)identifier title:(NSString *)title
                     numeric:(BOOL)numeric cell:(NSTextFieldCell *)cell {
    NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:identifier];
    column.title = title;
    cell.font = numeric ? [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightRegular]
                        : [NSFont systemFontOfSize:13];
    cell.lineBreakMode = NSLineBreakByTruncatingTail;
    cell.alignment = numeric ? NSTextAlignmentRight : NSTextAlignmentLeft;
    column.dataCell = cell;
    column.headerCell.alignment = cell.alignment;
    column.resizingMask = NSTableColumnUserResizingMask;
    [self.tableView addTableColumn:column];
    return column;
}

- (NSButton *)iconButton:(NSString *)symbol label:(NSString *)label help:(NSString *)help action:(SEL)action {
    NSButton *button = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:symbol
        accessibilityDescription:label] target:self action:action];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.toolTip = help;
    button.accessibilityLabel = label;
    button.accessibilityHelp = help;
    [button.widthAnchor constraintEqualToConstant:32].active = YES;
    [self.reviewModeView addSubview:button];
    return button;
}

- (NSButton *)actionButton:(NSString *)title help:(NSString *)help action:(SEL)action {
    NSButton *button = [NSButton buttonWithTitle:title target:self action:action];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.toolTip = help;
    button.accessibilityLabel = title;
    button.accessibilityHelp = help;
    button.enabled = NO;
    [self.reviewModeView addSubview:button];
    return button;
}

- (void)buildWindow {
    NSRect r = NSMakeRect(0, 0, 720, 500);
    NSUInteger style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
                     | NSWindowStyleMaskResizable;
    self.window = [[LUFSpotWindow alloc] initWithContentRect:r
                                              styleMask:style
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"LUFSpot";
    self.window.releasedWhenClosed = NO;
    self.window.minSize = NSMakeSize(640, 400);
    NSView *content = self.window.contentView;

    self.fileList = [NSMutableArray array];
    self.pathSet = [NSMutableSet set];
    self.fileIdentitySet = [NSMutableSet set];
    self.pathIndex = [NSMutableDictionary dictionary];
    self.dryRunDone = NO;
    self.applyDone = NO;
    self.lastApplySummary = nil;

    // --- Review mode view (always visible; drop overlay doubles as empty state) ---
    self.reviewModeView = [[ReviewModeView alloc] initWithFrame:r];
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
    self.targetField.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightRegular];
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
    targetUnit.textColor = NSColor.secondaryLabelColor;
    targetUnit.translatesAutoresizingMaskIntoConstraints = NO;
    [self.reviewModeView addSubview:targetUnit];
    self.targetErrorLabel = [NSTextField labelWithString:@""];
    self.targetErrorLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.targetErrorLabel.font = [NSFont systemFontOfSize:11];
    self.targetErrorLabel.textColor = NSColor.systemRedColor;
    self.targetErrorLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.reviewModeView addSubview:self.targetErrorLabel];

    self.filterControl = [NSSegmentedControl segmentedControlWithLabels:@[@"All", @"Failures", @"Ready"]
        trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(filterChanged:)];
    self.filterControl.selectedSegment = 0;
    self.filterControl.translatesAutoresizingMaskIntoConstraints = NO;
    self.filterControl.accessibilityLabel = @"Show";
    [self.reviewModeView addSubview:self.filterControl];

    // Table with scroll
    self.scrollView = [[LUFSpotListScrollView alloc] initWithFrame:NSMakeRect(20, 74, 680, 340)];
    self.scrollView.hasVerticalScroller = YES;
    self.scrollView.hasHorizontalScroller = YES;
    self.scrollView.autohidesScrollers = YES;
    self.scrollView.borderType = NSNoBorder;
    self.scrollView.focusRingType = NSFocusRingTypeNone;
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;

    self.tableView = [[LUFSpotTableView alloc] initWithFrame:NSMakeRect(0, 0, 680, 340)];
    self.tableView.allowsMultipleSelection = YES;
    self.tableView.usesAlternatingRowBackgroundColors = YES;
    self.tableView.style = NSTableViewStyleFullWidth;
    self.tableView.rowHeight = 24;
    self.tableView.intercellSpacing = NSMakeSize(12, 0);
    self.tableView.focusRingType = NSFocusRingTypeNone;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    __weak typeof(self) menuOwner = self;
    ((LUFSpotTableView *)self.tableView).rowMenu = ^NSMenu *(NSEvent *event) {
        return [menuOwner tableView:menuOwner.tableView menuForEvent:event];
    };
    ((LUFSpotTableView *)self.tableView).onKey = ^BOOL(NSEvent *event) { return [menuOwner handleListKey:event]; };
    self.tableView.target = self;
    self.tableView.doubleAction = @selector(playClickedRow:);
    // -fitStatusColumn sizes Status to its content or the remaining width.
    self.tableView.columnAutoresizingStyle = NSTableViewNoColumnAutoresizing;
    // The scroll view owns the document view's frame. Autoresizing-mask
    // constraints from the initial frame once grew the window during reloadData.
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;

    NSTableColumn *colName = [self addColumn:@"name" title:@"File" numeric:NO
        cell:[[NameCell alloc] initTextCell:@""]];
    [colName.dataCell setLineBreakMode:NSLineBreakByTruncatingMiddle];
    colName.width = 175;
    colName.minWidth = 120;

    NSTableColumn *colLufs = [self addColumn:@"lufs" title:@"LUFS" numeric:YES
        cell:[[CenteredTextCell alloc] initTextCell:@""]];
    colLufs.minWidth = LUFSpotMeasurementColumnWidth(colLufs, LUFSpotDisplayNumber(@"-999.99"));
    colLufs.width = colLufs.minWidth;

    NSTableColumn *colTp = [self addColumn:@"truePeak" title:@"True peak (dBTP)" numeric:YES
        cell:[[CenteredTextCell alloc] initTextCell:@""]];
    colTp.minWidth = LUFSpotMeasurementColumnWidth(colTp, LUFSpotDisplayNumber(@"-999.99"));
    colTp.width = colTp.minWidth;

    NSTableColumn *colGain = [self addColumn:@"gain" title:@"Gain (dB)" numeric:YES
        cell:[[CenteredTextCell alloc] initTextCell:@""]];
    colGain.minWidth = LUFSpotMeasurementColumnWidth(colGain, LUFSpotDisplayNumber(@"-45.00"));
    colGain.width = colGain.minWidth;

    NSTableColumn *colStatus = [self addColumn:@"status" title:@"Status" numeric:NO
        cell:[[StatusCell alloc] initTextCell:@""]];
    colStatus.minWidth = 120;

    self.scrollView.documentView = self.tableView;
    [self.reviewModeView addSubview:self.scrollView];

    self.reviewModeView.dropOverlay = [[DropOverlayView alloc] initWithFrame:self.scrollView.frame];
    self.reviewModeView.dropOverlay.translatesAutoresizingMaskIntoConstraints = NO;
    self.reviewModeView.dropOverlay.addButton.target = self;
    [self.reviewModeView addSubview:self.reviewModeView.dropOverlay];

    __weak typeof(self) weakSelf = self;
    self.reviewModeView.onDrop = ^(NSArray<NSString *> *paths) {
        [weakSelf addFiles:paths];
    };

    // Status row: Play, run summary, then progress, then the selection.
    self.statusLabel = [NSTextField labelWithString:@""];
    self.statusLabel.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.statusLabel.textColor = NSColor.secondaryLabelColor;
    self.statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    // Long summaries truncate instead of widening the window.
    [self.statusLabel setContentHuggingPriority:NSLayoutPriorityDefaultLow
        forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.statusLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
        forOrientation:NSLayoutConstraintOrientationHorizontal];

    self.progressBar = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.progressBar.style = NSProgressIndicatorStyleBar;
    self.progressBar.controlSize = NSControlSizeSmall;
    self.progressBar.indeterminate = NO;
    self.progressBar.minValue = 0;
    self.progressBar.maxValue = 1.0;
    self.progressBar.doubleValue = 0;
    self.progressBar.hidden = YES;
    [self.progressBar.widthAnchor constraintEqualToConstant:140].active = YES;

    self.selectionLabel = [NSTextField labelWithString:@""];
    self.selectionLabel.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.selectionLabel.textColor = NSColor.secondaryLabelColor;

    self.openPlayerBtn = [self playerButton:@"play.fill" label:@"Play" action:@selector(togglePlayback:)];
    self.openPlayerBtn.enabled = NO;

    self.statusRow = [NSStackView stackViewWithViews:@[self.openPlayerBtn, self.statusLabel, self.progressBar, self.selectionLabel]];
    self.statusRow.distribution = NSStackViewDistributionFill;
    self.statusRow.spacing = 12;
    [self.statusRow setCustomSpacing:8 afterView:self.openPlayerBtn];
    self.statusRow.edgeInsets = NSEdgeInsetsMake(0, 0, 0, 2);
    self.statusRow.translatesAutoresizingMaskIntoConstraints = NO;
    [self.reviewModeView addSubview:self.statusRow];
    [self buildPlayerRow];

    // Bottom row: list tools on the left, batch actions on the right.
    self.addMoreBtn = [self iconButton:@"plus" label:@"Add Files"
        help:@"Add MP3 files or folders to the list" action:@selector(addMoreFiles:)];
    self.addMoreBtn.keyEquivalent = @"A";
    self.addMoreBtn.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    self.removeBtn = [self iconButton:@"minus" label:@"Remove"
        help:@"Remove selected files from the list" action:@selector(removeSelected:)];
    self.removeBtn.keyEquivalent = @"\x7F"; // Delete/Backspace key
    self.removeBtn.enabled = NO;
    self.settingsBtn = [self iconButton:@"gearshape" label:@"Settings"
        help:@"Open settings" action:@selector(showSettings:)];

    self.dryRunSelectedBtn = [self actionButton:@"Analyze Selected"
        help:@"Analyze selected tracks" action:@selector(performDryRunSelected:)];
    self.applySelectedBtn = [self actionButton:@"Normalize Selected"
        help:@"Replace the ready tracks in the selection with normalized versions" action:@selector(performApplySelected:)];
    self.dryRunBtn = [self actionButton:@"Analyze All"
        help:@"Analyze all tracks, including tracks hidden by the filter" action:@selector(performDryRun:)];
    self.dryRunBtn.keyEquivalent = @"r";
    self.dryRunBtn.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    self.applyBtn = [self actionButton:@"Normalize All"
        help:@"Replace all ready tracks with normalized versions, including tracks hidden by the filter" action:@selector(performApply:)];
    self.applyBtn.keyEquivalent = @"\r";

    // Cancel takes Normalize All's place during either analysis or normalization.
    self.cancelBtn = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelTask:)];
    self.cancelBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.cancelBtn.toolTip = @"Cancel the current operation";
    self.cancelBtn.accessibilityHelp = self.cancelBtn.toolTip;
    self.cancelBtn.keyEquivalent = @".";
    self.cancelBtn.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    self.cancelBtn.hidden = YES;
    [self.reviewModeView addSubview:self.cancelBtn];

    [content addSubview:self.reviewModeView];
    [self applyLayoutConstraints:content];
    // Start in the list, not the target field with its text selected.
    self.window.initialFirstResponder = self.tableView;

    [self updateOverlayVisibility];
    [self updateTargetValidation];
    [self restoreMainWindowFrame];
    [self.window layoutIfNeeded];
    [self fitStatusColumn];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(listViewportDidResize:)
        name:NSViewFrameDidChangeNotification object:self.scrollView.contentView];
    [self.window makeKeyAndOrderFront:nil];
    [self.window makeFirstResponder:self.tableView];
    [NSApp activate];
}

- (NSButton *)playerButton:(NSString *)symbol label:(NSString *)label action:(SEL)action {
    NSButton *button = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:symbol
        accessibilityDescription:label] target:self action:action];
    button.bezelStyle = NSBezelStyleAccessoryBarAction;
    button.showsBorderOnlyWhileMouseInside = YES;
    button.controlSize = NSControlSizeSmall;
    button.accessibilityLabel = label;
    button.toolTip = label;
    [button.widthAnchor constraintEqualToConstant:26].active = YES;
    return button;
}

- (void)buildPlayerRow {
    NSFont *font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.playBtn = [self playerButton:@"play.fill" label:@"Play" action:@selector(togglePlayback:)];
    self.closePlayerBtn = [self playerButton:@"xmark" label:@"Close Player" action:@selector(closePlayer:)];
    self.closePlayerBtn.toolTip = @"Close Player (Escape)";
    self.playerNameLabel = [NSTextField labelWithString:@""];
    self.playerTimeLabel = [NSTextField labelWithString:@""];
    self.playerLevelLabel = [NSTextField labelWithString:@""];
    for (NSTextField *label in @[self.playerNameLabel, self.playerTimeLabel, self.playerLevelLabel]) label.font = font;
    self.playerNameLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.playerTimeLabel.textColor = NSColor.secondaryLabelColor;
    self.playerTimeLabel.alignment = NSTextAlignmentRight;
    self.playerLevelLabel.alignment = NSTextAlignmentRight;
    self.playerLevelLabel.accessibilityLabel = @"Loudness";

    self.waveformView = [[LUFSpotWaveformView alloc] initWithFrame:NSZeroRect];
    [self.waveformView setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    __weak typeof(self) weakSelf = self;
    self.waveformView.onDrag = ^{ [weakSelf updatePlayerProgress]; };
    self.waveformView.onSeek = ^(NSTimeInterval position) {
        weakSelf.player.position = position;
        [weakSelf updatePlayerProgress];
    };

    self.versionControl = [LUFSpotVersionControl segmentedControlWithLabels:@[@"Before", @"After"]
        trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(versionChanged:)];
    self.versionControl.controlSize = NSControlSizeSmall;
    self.versionControl.font = [NSFont systemFontOfSize:[NSFont systemFontSizeForControlSize:NSControlSizeSmall]];
    self.versionControl.accessibilityLabel = @"Version to play";
    self.versionControl.onDisabledClick = ^{ [weakSelf showVersionHint]; };

    self.playerRow = [LUFSpotPlayerRow stackViewWithViews:@[self.playBtn, self.playerNameLabel, self.waveformView,
        self.playerTimeLabel, self.versionControl, self.playerLevelLabel, self.closePlayerBtn]];
    self.playerRow.onKey = ^BOOL(NSEvent *event) {
        weakSelf.typedPrefix = @""; // Only the list selects by name.
        return [weakSelf handleListKey:event];
    };
    self.playerRow.distribution = NSStackViewDistributionFill;
    self.playerRow.spacing = 8;
    self.playerRow.hidden = YES;
    self.playerRow.translatesAutoresizingMaskIntoConstraints = NO;
    [self.reviewModeView addSubview:self.playerRow];

    self.playerTimeWidth = [self.playerTimeLabel.widthAnchor constraintEqualToConstant:0];
    [NSLayoutConstraint activateConstraints:@[
        self.playerTimeWidth,
        [self.playerNameLabel.widthAnchor constraintLessThanOrEqualToConstant:130],
        [self.playerLevelLabel.widthAnchor constraintEqualToConstant:
            [self widthOfPlayerText:@"\u221299.9 LUFS"]],
        [self.waveformView.heightAnchor constraintEqualToConstant:22],
        [self.waveformView.widthAnchor constraintGreaterThanOrEqualToConstant:80],
        [self.playerRow.leadingAnchor constraintEqualToAnchor:self.statusRow.leadingAnchor],
        [self.playerRow.trailingAnchor constraintEqualToAnchor:self.statusRow.trailingAnchor],
        [self.playerRow.topAnchor constraintEqualToAnchor:self.statusRow.topAnchor],
        [self.playerRow.bottomAnchor constraintEqualToAnchor:self.statusRow.bottomAnchor],
    ]];
}

- (CGFloat)widthOfPlayerText:(NSString *)text {
    return ceil([text sizeWithAttributes:@{NSFontAttributeName: self.playerTimeLabel.font}].width) + 5;
}

- (void)applyLayoutConstraints:(NSView *)content {
    ReviewModeView *view = self.reviewModeView;
    DropOverlayView *overlay = view.dropOverlay;
    NSDictionary *views = @{
        @"targetLabel": self.targetLabel, @"target": self.targetField,
        @"targetUnit": self.targetUnit, @"targetError": self.targetErrorLabel,
        @"filter": self.filterControl, @"scroll": self.scrollView, @"status": self.statusRow,
        @"apply": self.applyBtn,
    };
    [view addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:
        @"H:|-20-[targetLabel]-6-[target(64)]-6-[targetUnit]-12-[targetError]->=12-[filter]-20-|"
        options:NSLayoutFormatAlignAllCenterY metrics:nil views:views]];
    [self.targetErrorLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
        forOrientation:NSLayoutConstraintOrientationHorizontal];
    [view addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[scroll]-20-|"
        options:0 metrics:nil views:views]];
    [view addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|-20-[status]-20-|"
        options:0 metrics:nil views:views]];
    // A fixed status row keeps the list still when progress appears.
    [view addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:
        @"V:|-16-[target(24)]-12-[scroll(>=120)]-8-[status(22)]-8-[apply]-16-|"
        options:0 metrics:nil views:views]];
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:view.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:view.trailingAnchor],
        [content.topAnchor constraintEqualToAnchor:view.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:view.bottomAnchor],
        [overlay.leadingAnchor constraintEqualToAnchor:self.scrollView.leadingAnchor],
        [overlay.trailingAnchor constraintEqualToAnchor:self.scrollView.trailingAnchor],
        [overlay.topAnchor constraintEqualToAnchor:self.scrollView.topAnchor],
        [overlay.bottomAnchor constraintEqualToAnchor:self.scrollView.bottomAnchor],
        [self.addMoreBtn.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:20],
        [self.removeBtn.leadingAnchor constraintEqualToAnchor:self.addMoreBtn.trailingAnchor constant:6],
        [self.settingsBtn.leadingAnchor constraintEqualToAnchor:self.removeBtn.trailingAnchor constant:14],
        [self.dryRunSelectedBtn.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.settingsBtn.trailingAnchor
            constant:20],
        [self.applySelectedBtn.leadingAnchor constraintEqualToAnchor:self.dryRunSelectedBtn.trailingAnchor constant:8],
        [self.dryRunBtn.leadingAnchor constraintEqualToAnchor:self.applySelectedBtn.trailingAnchor constant:20],
        [self.applyBtn.leadingAnchor constraintEqualToAnchor:self.dryRunBtn.trailingAnchor constant:8],
        [self.applyBtn.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-20],
        [self.cancelBtn.leadingAnchor constraintEqualToAnchor:self.applyBtn.leadingAnchor],
        [self.cancelBtn.trailingAnchor constraintEqualToAnchor:self.applyBtn.trailingAnchor],
    ]];
    for (NSView *button in @[self.addMoreBtn, self.removeBtn, self.settingsBtn, self.dryRunSelectedBtn,
                             self.applySelectedBtn, self.dryRunBtn, self.cancelBtn]) {
        [button.centerYAnchor constraintEqualToAnchor:self.applyBtn.centerYAnchor].active = YES;
    }

    // Focus moves from the list through the player when it is open, then the list tools, then the Selected and All actions.
    self.tableView.nextKeyView = self.openPlayerBtn;
    self.openPlayerBtn.nextKeyView = self.playBtn;
    self.playBtn.nextKeyView = self.waveformView;
    self.waveformView.nextKeyView = self.versionControl;
    self.versionControl.nextKeyView = self.closePlayerBtn;
    self.closePlayerBtn.nextKeyView = self.addMoreBtn;
    self.addMoreBtn.nextKeyView = self.removeBtn;
    self.removeBtn.nextKeyView = self.settingsBtn;
    self.settingsBtn.nextKeyView = self.dryRunSelectedBtn;
    self.dryRunSelectedBtn.nextKeyView = self.applySelectedBtn;
    self.applySelectedBtn.nextKeyView = self.dryRunBtn;
    self.dryRunBtn.nextKeyView = self.applyBtn;
    self.applyBtn.nextKeyView = self.cancelBtn;
    self.cancelBtn.nextKeyView = self.targetField;
    self.targetField.nextKeyView = self.filterControl;
    self.filterControl.nextKeyView = self.tableView;
}


// ---------------------------------------------------------------------------
#pragma mark - Mode switching
// ---------------------------------------------------------------------------

- (void)switchToReviewMode {
    [self updateFilteredFileList];
    [self updateOverlayVisibility];
}

// The player covers the progress of an analysis, so the title shows it instead.
- (void)updateWindowTitle {
    NSString *detail = self.playerEntry && self.analysisProgress ? self.analysisProgress :
        self.fileList.count ? LUFSpotFileCount(self.fileList.count) : nil;
    self.window.title = detail ? [@"LUFSpot \u2014 " stringByAppendingString:detail] : @"LUFSpot";
}

// Toggles the drop overlay: shown as the persistent empty-state when the list
// is empty, hidden otherwise (the drag handlers re-show it on hover).
- (void)updateOverlayVisibility {
    BOOL empty = self.fileList.count == 0;
    self.reviewModeView.listIsEmpty = empty;
    self.reviewModeView.dropOverlay.emptyState = empty;
    self.reviewModeView.dropOverlay.hidden = empty ? NO : YES;
    // The empty state explains itself; filtering and summaries need files.
    self.filterControl.hidden = empty;
    self.statusRow.hidden = empty || self.playerEntry;
    [self updateWindowTitle];
}

// ---------------------------------------------------------------------------
#pragma mark - Player
// ---------------------------------------------------------------------------

- (LUFSpotPlayer *)newPlayerWithURL:(NSURL *)url error:(NSError **)error {
    return [[LUFSpotPlayer alloc] initWithURL:url error:error];
}

// The gain, in dB, that normalizing would apply. Zero when there is no planned change to hear.
- (double)plannedGainOfEntry:(FileEntry *)entry {
    return [self isReadyEntry:entry] ? LUFSpotExactGain(entry.gain) : 0;
}

- (NSString *)versionHintForEntry:(FileEntry *)entry {
    if ([self.analysisPaths containsObject:entry.path] && !self.worker.statuses[entry.path])
        return @"This track is being analyzed.";
    NSArray *unchanged = @[@"NORMAL", @"ALREADY_NORMAL", @"CAP_NORMAL", @"ALREADY_CAP_NORMAL", @"NORMALIZED", @"CAP_NORMALIZED"];
    return [unchanged containsObject:entry.status] ? @"Normalizing won\u2019t change this track." :
        @"Analyze this track to hear After.";
}

- (void)closeVersionHint {
    [self.versionHint close];
    self.versionHint = nil; // A closing popover still counts as shown until its animation ends.
}

// Explains why Before and After are unavailable, when someone tries to use them.
- (void)showVersionHint {
    NSString *hint = [self versionHintForEntry:self.playerEntry];
    [self closeVersionHint];
    NSTextField *label = [NSTextField labelWithString:hint];
    label.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize + 1];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    NSViewController *controller = [NSViewController new];
    controller.view = [NSView new];
    [controller.view addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:controller.view.leadingAnchor constant:12],
        [label.trailingAnchor constraintEqualToAnchor:controller.view.trailingAnchor constant:-12],
        [label.topAnchor constraintEqualToAnchor:controller.view.topAnchor constant:8],
        [label.bottomAnchor constraintEqualToAnchor:controller.view.bottomAnchor constant:-8],
    ]];
    self.versionHint = [NSPopover new];
    self.versionHint.behavior = NSPopoverBehaviorTransient;
    self.versionHint.contentViewController = controller;
    [self.versionHint showRelativeToRect:self.versionControl.bounds ofView:self.versionControl preferredEdge:NSRectEdgeMinY];
    NSAccessibilityPostNotificationWithUserInfo(self.window, NSAccessibilityAnnouncementRequestedNotification,
        @{NSAccessibilityAnnouncementKey: hint, NSAccessibilityPriorityKey: @(NSAccessibilityPriorityHigh)});
}

- (BOOL)handleListKey:(NSEvent *)event {
    NSString *characters = event.charactersIgnoringModifiers;
    NSEventModifierFlags modifiers = event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
        NSEventModifierFlagControl | NSEventModifierFlagShift);
    unichar key = characters.length ? [characters characterAtIndex:0] : 0;
    BOOL hintShown = self.versionHint.shown;
    if (event.isARepeat && hintShown) return YES;
    [self closeVersionHint];
    if (event.timestamp - self.typedTime > 1) self.typedPrefix = @"";
    if (key == ' ' && !modifiers) {
        // The list selects a track as its name is typed, and names contain spaces.
        NSString *typed = [self.typedPrefix stringByAppendingString:@" "];
        if (self.typedPrefix.length) for (FileEntry *entry in self.filteredFileList) {
            if ([entry.name rangeOfString:typed options:NSCaseInsensitiveSearch | NSAnchoredSearch].location == NSNotFound) continue;
            self.typedPrefix = typed;
            self.typedTime = event.timestamp;
            return NO;
        }
        self.typedPrefix = @"";
        if (![self canTogglePlayback]) return NO;
        if (!event.isARepeat) [self togglePlayback:nil];
        return YES;
    }
    if (!(modifiers & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) && key > ' ' && key < NSUpArrowFunctionKey &&
        key != NSDeleteCharacter) {
        self.typedPrefix = [self.typedPrefix ?: @"" stringByAppendingString:event.characters ?: @""];
        self.typedTime = event.timestamp;
        return NO;
    }
    self.typedPrefix = @"";
    if (self.playerEntry && !modifiers) {
        if (key == NSLeftArrowFunctionKey || key == NSRightArrowFunctionKey) {
            [self playAfter:key == NSRightArrowFunctionKey];
            return YES;
        }
        if (key == '\x1b') {
            if (!hintShown) [self closePlayer:nil];
            return YES;
        }
    }
    return NO;
}

- (BOOL)canTogglePlayback {
    return !self.replacingFiles && !self.window.attachedSheet &&
        (self.playerEntry || self.tableView.numberOfSelectedRows > 0);
}

// The row menu acts on the clicked track. Other commands act on the track in the player,
// then on the most recently selected one.
- (FileEntry *)entryToPlay:(id)sender {
    if ([sender isKindOfClass:NSMenuItem.class] && [sender representedObject]) return [sender representedObject];
    NSInteger row = self.tableView.selectedRow;
    return self.playerEntry ?: (row >= 0 ? self.filteredFileList[(NSUInteger)row] : nil);
}

- (void)togglePlayback:(id)sender {
    if (![self canTogglePlayback]) return;
    FileEntry *entry = [self entryToPlay:sender];
    if (self.player.playing && entry == self.playerEntry) {
        [self.player pause];
        [self refreshPlayer];
        return;
    }
    if (entry) [self playEntry:entry];
}

- (void)playClickedRow:(id)sender {
    (void)sender;
    NSInteger row = self.tableView.clickedRow;
    if (row < 0 || row >= (NSInteger)self.filteredFileList.count || ![self canTogglePlayback]) return;
    FileEntry *entry = self.filteredFileList[(NSUInteger)row];
    if (entry == self.playerEntry) self.player.position = 0;
    [self playEntry:entry];
}

- (void)playEntry:(FileEntry *)entry {
    // A double-click with Command held deselects the track it clicks.
    if (![[self selectedInputPaths] containsObject:entry.path]) return;
    NSError *error = nil;
    if (self.playerEntry != entry) {
        [self closePlayer:nil];
        NSURL *url = [NSURL fileURLWithPath:entry.path];
        LUFSpotPlayer *player = [self newPlayerWithURL:url error:&error];
        if (!player) {
            [self alertWithTitle:[NSString stringWithFormat:@"\u201c%@\u201d can\u2019t be played", entry.name]
                message:@"The file may be missing or damaged." style:NSAlertStyleWarning];
            return;
        }
        __weak typeof(self) weakSelf = self;
        player.onPause = ^{ [weakSelf refreshPlayer]; };
        self.player = player;
        self.playerEntry = entry;
        self.playerNameLabel.stringValue = entry.name;
        self.playerNameLabel.toolTip = entry.name;
        self.playerTimeLabel.toolTip = [@"Length: " stringByAppendingString:LUFSpotTimeText(player.duration)];
        self.playerTimeWidth.constant = [self widthOfPlayerText:LUFSpotTimeText(player.duration)];
        self.waveformView.duration = player.duration;
        LUFSpotWaveform *waveform = [LUFSpotWaveform new];
        self.waveformView.waveform = waveform;
        __weak LUFSpotWaveformView *view = self.waveformView;
        [waveform readURL:url update:^{ view.needsDisplay = YES; }];
        BOOL focused = self.window.firstResponder == self.openPlayerBtn;
        [self refreshPlayer];
        if (focused) [self.window makeFirstResponder:self.playBtn];
        [self updateOverlayVisibility];
        [self redrawNameOfEntry:entry];
    }
    if (![self.player play:&error]) {
        [self closePlayer:nil];
        [self alertWithTitle:@"Playback couldn\u2019t start"
            message:@"Check the sound output in System Settings, then try again." style:NSAlertStyleWarning];
        return;
    }
    [self refreshPlayer];
}

- (void)closePlayer:(id)sender {
    (void)sender;
    FileEntry *entry = self.playerEntry;
    if (!entry) return;
    NSResponder *focused = self.window.firstResponder;
    if ([focused isKindOfClass:NSView.class] && [(NSView *)focused isDescendantOf:self.playerRow])
        [self.window makeFirstResponder:self.tableView];
    [self closeVersionHint];
    [self.player pause];
    self.player = nil;
    self.playerEntry = nil;
    self.waveformView.waveform.cancelled = YES;
    self.waveformView.waveform = nil;
    self.waveformView.dragging = NO;
    [self refreshPlayer];
    [self updateOverlayVisibility];
    [self redrawNameOfEntry:entry];
}

- (void)redrawNameOfEntry:(FileEntry *)entry {
    NSNumber *row = self.filteredPathIndex[entry.path];
    if (row && row.integerValue < self.tableView.numberOfRows)
        [self.tableView setNeedsDisplayInRect:[self.tableView frameOfCellAtColumn:
            [self.tableView columnWithIdentifier:@"name"] row:row.integerValue]];
}

- (void)versionChanged:(id)sender {
    (void)sender;
    [self playAfter:self.versionControl.selectedSegment == 1];
}

- (void)playAfter:(BOOL)after {
    if (![self plannedGainOfEntry:self.playerEntry]) {
        [self showVersionHint];
        return;
    }
    self.prefersAfter = after;
    [self refreshPlayer];
}

// Matches the player to the list: the track in it is always a selected one.
- (void)refreshPlayer {
    self.playerRow.hidden = !self.playerEntry;
    if (!self.playerEntry) {
        [self.playerTimer invalidate];
        self.playerTimer = nil;
        return;
    }
    if (![[self selectedInputPaths] containsObject:self.playerEntry.path]) {
        [self closePlayer:nil];
        return;
    }
    double planned = [self plannedGainOfEntry:self.playerEntry];
    self.player.gain = self.waveformView.gain = self.prefersAfter ? planned : 0;
    self.versionControl.enabled = planned != 0;
    self.versionControl.selectedSegment = !planned ? -1 : self.prefersAfter ? 1 : 0;
    NSString *hint = planned ? nil : [self versionHintForEntry:self.playerEntry];
    [self.versionControl setToolTip:hint ?: @"Before (Left Arrow)" forSegment:0];
    [self.versionControl setToolTip:hint ?: @"After (Right Arrow)" forSegment:1];
    self.versionControl.accessibilityHelp = hint;
    // The placeholder has no minus sign, which would look like part of a reading.
    BOOL measured = self.playerEntry.lufs.length > 0;
    self.playerLevelLabel.stringValue = measured ? LUFSpotDisplayNumber([NSString
        stringWithFormat:@"%.1f LUFS", self.playerEntry.lufs.doubleValue + self.player.gain]) : @"__._ LUFS";
    self.playerLevelLabel.textColor = measured ? NSColor.labelColor : NSColor.tertiaryLabelColor;
    self.playerLevelLabel.cell.accessibilityValue = measured ? self.playerLevelLabel.stringValue : @"Not measured";

    NSString *action = self.player.playing ? @"Pause" : @"Play";
    self.playBtn.image = [NSImage imageWithSystemSymbolName:self.player.playing ? @"pause.fill" : @"play.fill"
        accessibilityDescription:action];
    self.playBtn.accessibilityLabel = action;
    self.playBtn.toolTip = [action stringByAppendingString:@" (Space)"];
    if (!self.playerTimer) {
        __weak typeof(self) weakSelf = self;
        self.playerTimer = [NSTimer timerWithTimeInterval:1.0 / 30 repeats:YES block:^(NSTimer *timer) {
            (void)timer;
            [weakSelf updatePlayerProgress];
        }];
        [NSRunLoop.mainRunLoop addTimer:self.playerTimer forMode:NSRunLoopCommonModes];
    }
    [self updatePlayerProgress];
}

- (void)updatePlayerProgress {
    LUFSpotWaveformView *view = self.waveformView;
    if (!view.dragging) view.position = self.player.position;
    NSString *time = LUFSpotTimeText(view.position);
    if (![time isEqualToString:self.playerTimeLabel.stringValue]) self.playerTimeLabel.stringValue = time;
    if (!self.player.playing && !view.dragging) {
        [self.playerTimer invalidate];
        self.playerTimer = nil;
    }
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

- (BOOL)isWorkPath:(NSString *)path {
    for (NSString *component in path.pathComponents) if ([component hasSuffix:LUFSpotWorkSuffix]) return YES;
    return NO;
}

// Call after the worker may have replaced a file, so duplicate checks follow the new one.
- (void)refreshIdentityForEntry:(FileEntry *)entry {
    if (entry.fileIdentity) [self.fileIdentitySet removeObject:entry.fileIdentity];
    entry.fileIdentity = [self fileIdentityForPath:entry.path];
    [self.fileIdentitySet addObject:entry.fileIdentity];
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
    if (self.operationInProgress) {
        if (!self.pendingFiles) self.pendingFiles = [NSMutableArray array];
        [self.pendingFiles addObjectsFromArray:files];
        return;
    }

    if (!self.pathSet) self.pathSet = [NSMutableSet set];
    if (!self.fileIdentitySet) self.fileIdentitySet = [NSMutableSet set];
    NSSet<NSString *> *existingPaths = [self.pathSet copy];
    NSSet *existingIdentities = [self.fileIdentitySet copy];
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
                    ![self isWorkPath:canonical] &&
                    ![seenPaths containsObject:canonical] &&
                    ![seenIdentities containsObject:identity]) {
                    [seenPaths addObject:canonical];
                    if (identity) [seenIdentities addObject:identity];
                    [mp3Files addObject:canonical];
                }
            }

            // The file system returns folder contents in no useful order.
            NSMutableArray *folderMP3s = [NSMutableArray array];
            for (NSString *folderPath in dirPaths) {
                NSMutableArray<NSString *> *found = [NSMutableArray array];
                NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:folderPath];
                NSString *fileName;
                while ((fileName = [enumerator nextObject])) {
                    BOOL isDir = NO;
                    NSString *fullPath = [folderPath stringByAppendingPathComponent:fileName];
                    [fm fileExistsAtPath:fullPath isDirectory:&isDir];
                    NSString *canonical = [self canonicalInputPath:fullPath];
                    id identity = [self fileIdentityForPath:canonical];
                    if (isDir && [self isWorkPath:fileName]) {
                        [enumerator skipDescendants];
                    } else if (!isDir && [[fileName pathExtension].lowercaseString isEqualToString:@"mp3"] &&
                               ![self isWorkPath:canonical] &&
                               ![seenPaths containsObject:canonical] &&
                               ![seenIdentities containsObject:identity]) {
                        [seenPaths addObject:canonical];
                        if (identity) [seenIdentities addObject:identity];
                        [found addObject:canonical];
                    }
                }
                [folderMP3s addObjectsFromArray:
                    [found sortedArrayUsingSelector:@selector(localizedStandardCompare:)]];
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                [self commitImportedPaths:[mp3Files arrayByAddingObjectsFromArray:folderMP3s]];
            });
        }
    });
}

- (void)commitImportedPaths:(NSArray<NSString *> *)paths {
    if (self.operationInProgress) {
        if (!self.deferredImports) self.deferredImports = [NSMutableArray array];
        [self.deferredImports addObject:paths];
        return;
    }
    BOOL added = NO;
    for (NSString *path in paths) {
        if ([self alreadyHasFile:path]) continue;
        FileEntry *entry = [FileEntry withPath:path];
        [self.fileList addObject:entry];
        [self.pathSet addObject:path];
        [self refreshIdentityForEntry:entry];
        added = YES;
    }
    if (!added) return;
    [self rebuildPathIndex];
    [self refreshBatchStateForListChange];
    self.removeBtn.enabled = self.fileList.count > 0;
    [self updateTargetValidation];
    [self updateStatusForCount];
    [self switchToReviewMode];
}

// Tracks that stay listed keep their plans. This is safe because a target change
// clears every plan, and the worker checks each file's fingerprint before using
// a cached measurement and again before replacing the file.
- (void)refreshBatchStateForListChange {
    self.dryRunDone = NO;
    for (FileEntry *entry in self.fileList) {
        if (!entry.status.length) continue;
        self.dryRunDone = YES;
        break;
    }
    self.applyDone = NO;
    self.lastApplySummary = nil;
}

- (void)drainDeferredImports {
    NSArray *pending = [self.deferredImports copy];
    [self.deferredImports removeAllObjects];
    for (NSArray<NSString *> *paths in pending) [self commitImportedPaths:paths];
    NSArray *files = [self.pendingFiles copy];
    self.pendingFiles = nil;
    if (files.count) [self addFiles:files];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(undo:)) return [self textEditingUndoManager].canUndo;
    if (item.action == @selector(redo:)) return [self textEditingUndoManager].canRedo;
    if (item.action == @selector(restoreSelected:))
        return !self.operationInProgress && !self.window.attachedSheet &&
            [self restorableSelectedPaths].count > 0;
    if (item.action == @selector(addMoreFiles:)) return !self.operationInProgress;
    if (item.action == @selector(togglePlayback:)) {
        item.title = self.player.playing && [self entryToPlay:item] == self.playerEntry ? @"Pause" : @"Play";
        return [self canTogglePlayback];
    }
    // List and batch commands mirror their buttons, and wait while a sheet is open.
    NSDictionary<NSString *, NSButton *> *buttons = @{
        NSStringFromSelector(@selector(removeSelected:)): self.removeBtn,
        NSStringFromSelector(@selector(performDryRunSelected:)): self.dryRunSelectedBtn,
        NSStringFromSelector(@selector(performDryRun:)): self.dryRunBtn,
        NSStringFromSelector(@selector(performApplySelected:)): self.applySelectedBtn,
        NSStringFromSelector(@selector(performApply:)): self.applyBtn,
        NSStringFromSelector(@selector(cancelTask:)): self.cancelBtn,
    };
    NSButton *button = buttons[NSStringFromSelector(item.action)];
    if (button) {
        BOOL removable = item.action != @selector(removeSelected:) || self.tableView.numberOfSelectedRows > 0;
        return button.enabled && !button.hidden && removable && !self.window.attachedSheet;
    }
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
    if (self.operationInProgress) return;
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
        if (self.fileList[idx].fileIdentity) [self.fileIdentitySet removeObject:self.fileList[idx].fileIdentity];
    }];
    [self.fileList removeObjectsAtIndexes:fileListIndices];
    [self rebuildPathIndex];
    self.removeBtn.enabled = self.fileList.count > 0;

    [self refreshBatchStateForListChange];
    [self updateFilteredFileList];

    if (self.fileList.count == 0) {
        self.targetPreviewStale = NO;
        [self updateOverlayVisibility];
        [self updateStatusForCount];
    } else {
        [self updateStatusForCount];
        [self updateWindowTitle];
    }
    [self updateTargetValidation];
}

- (void)updateStatusForCount {
    NSUInteger total = self.fileList.count;
    if (self.targetPreviewStale && total > 0) {
        self.statusLabel.stringValue = @"Target changed. Choose Analyze Selected or Analyze All to refresh.";
    } else if (self.applyDone) {
        NSUInteger ready = [self readyInputPathsSelectedOnly:NO].count, unanalyzed = 0;
        for (FileEntry *entry in self.fileList)
            if (!entry.status.length) unanalyzed++;
        NSString *finished = [LUFSpotOperationName(self.finishedOperation) stringByAppendingString:@" finished."];
        if (ready) finished = [finished stringByAppendingFormat:@" %lu ready remaining.", (unsigned long)ready];
        // Normalize All skips these, so say that the list is not finished.
        if (unanalyzed && [self.finishedOperation isEqual:@"normalize"])
            finished = [finished stringByAppendingFormat:@" %@.", LUFSpotNeedAnalysisCount(unanalyzed)];
        self.statusLabel.stringValue = LUFSpotJoinSentences(finished, self.lastApplySummary);
    } else if (self.dryRunDone) {
        NSUInteger ready = 0, normal = 0, capped = 0, completed = 0, restored = 0, skipped = 0, unanalyzed = 0, failed = 0;
        for (FileEntry *entry in self.fileList) {
            NSString *status = entry.status;
            if (!status.length) unanalyzed++;
            else if ([self isReadyEntry:entry]) ready++;
            else if ([status isEqual:@"NORMAL"] || [status isEqual:@"ALREADY_NORMAL"]) normal++;
            else if ([status isEqual:@"CAP_NORMAL"] || [status isEqual:@"ALREADY_CAP_NORMAL"]) capped++;
            else if ([status isEqual:@"NORMALIZED"] || [status isEqual:@"CAP_NORMALIZED"]) completed++;
            else if ([status isEqual:@"RESTORED"]) restored++;
            else if ([status isEqual:@"SKIPPED_NOT_MP3"] || [status isEqual:@"SKIPPED_NOT_FOUND"]) skipped++;
            else if ([status isEqual:@"FAILED"]) failed++;
        }
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        NSArray<NSNumber *> *counts = @[@(ready), @(unanalyzed), @(completed), @(restored), @(normal), @(capped), @(skipped), @(failed)];
        NSArray<NSString *> *labels = @[@"ready", @"", @"normalized", @"restored", @"unchanged", @"unable to boost", @"skipped", @"failed"];
        for (NSUInteger i = 0; i < counts.count; i++) {
            if (counts[i].unsignedIntegerValue)
                [parts addObject:labels[i].length ? [NSString stringWithFormat:@"%@ %@", counts[i], labels[i]] :
                    LUFSpotNeedAnalysisCount(counts[i].unsignedIntegerValue)];
        }
        self.statusLabel.stringValue = [NSString stringWithFormat:@"%@. %@", LUFSpotFileCount(total),
            [parts componentsJoinedByString:@", "]];
    } else if (total == 0) {
        // The empty list shows its own drop instructions.
        self.statusLabel.stringValue = @"";
    } else {
        self.statusLabel.stringValue = [NSString stringWithFormat:
            @"%@. Choose Analyze Selected or Analyze All.", LUFSpotFileCount(total)];
    }
    if (self.worker.unprocessedPaths.count && !self.applyDone)
        self.statusLabel.stringValue = [NSString stringWithFormat:@"%@ %@",
            [self unprocessedBatchSummary], self.statusLabel.stringValue];
    self.statusLabel.toolTip = self.statusLabel.stringValue;
}

- (void)setBusy:(BOOL)busy {
    self.operationInProgress = busy;
    if (!busy) {
        self.replacingFiles = NO;
        self.analysisProgress = nil;
        self.analysisPaths = nil;
    }
    [self updateWindowTitle];
    if (busy) [self updateNormalizationControls];
    self.targetField.enabled = !busy;
    self.reviewModeView.acceptsImports = !busy;
    if (busy) {
        self.progressBar.doubleValue = 0;
        self.progressBar.hidden = NO;
        [self.dockProgress start];
        [self.dryRunBtn setEnabled:NO];
        [self.dryRunSelectedBtn setEnabled:NO];
        [self.applySelectedBtn setEnabled:NO];
        [self.applyBtn setHidden:YES];
        [self.removeBtn setEnabled:NO];
        [self.addMoreBtn setEnabled:NO];
        [self.cancelBtn setHidden:NO];
    } else {
        self.progressBar.hidden = YES;
        [self.dockProgress finish];
        [self.cancelBtn setHidden:YES];
        [self.applyBtn setHidden:NO];
        [self.removeBtn setEnabled:YES];
        [self.addMoreBtn setEnabled:YES];
        [self updateTargetValidation];
    }
    // The reason that Before and After are unavailable depends on the run.
    [self closeVersionHint];
    [self refreshPlayer];
}

- (void)cancelTask:(id)sender {
    (void)sender;
    self.workerLaunchGeneration++;
    if (self.worker) {
        [self.worker cancel];
    } else if (self.operationInProgress) {
        [self resetInFlightStatus];
        [self setBusy:NO];
        [self drainDeferredImports];
    }
}

// ---------------------------------------------------------------------------
#pragma mark - Worker runs
// ---------------------------------------------------------------------------

- (void)launchWorkerWithRequest:(NSDictionary *)request {
    if (self.worker) return;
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
            [self launchWorkerWithRequest:request python:py];
        });
    });
}

- (void)launchWorkerWithRequest:(NSDictionary *)request python:(NSString *)py {
    self.worker = [[LUFSpotWorker alloc] initWithRequest:request];
    self.worker.delegate = self;
    NSError *error = nil;
    if ([self.worker startWithPython:py arguments:[self workerArguments]
                         environment:[self workerEnvironment] error:&error]) return;
    self.worker = nil;
    NSUInteger generation = self.workerLaunchGeneration;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (generation != self.workerLaunchGeneration) return;
        [self setBusy:NO];
        [self updateStatusForCount];
        [self alertWithTitle:@"Couldn\u2019t start processing"
                     message:error.localizedDescription ?: @"Could not start audio processing."
                       style:NSAlertStyleCritical];
        [self drainDeferredImports];
    });
}

- (void)handleFileStart:(NSString *)path {
    NSNumber *index = self.pathIndex[path];
    if (!index || index.unsignedIntegerValue >= self.fileList.count) return;
    self.fileList[index.unsignedIntegerValue].processing = YES;
    NSNumber *filteredIndex = self.filteredPathIndex[path];
    NSInteger column = [self.tableView columnWithIdentifier:@"status"];
    if (filteredIndex && column >= 0)
        [self.tableView reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:filteredIndex.unsignedIntegerValue]
            columnIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)column]];
}

- (void)handleProgressLine:(NSDictionary *)dict {
    NSNumber *current = dict[@"current"];
    NSNumber *total = dict[@"total"];
    NSString *fileName = dict[@"file"] ?: [dict[@"path"] lastPathComponent] ?: @"";

    if (!current || !total) return;

    unsigned long shownCurrent = current.unsignedIntegerValue;
    unsigned long shownTotal = total.unsignedIntegerValue;

    // Update the progress label.
    NSString *progress = [NSString stringWithFormat:@"%@ %lu of %lu",
        self.worker.analyzing ? @"Analyzed" : @"Processed", shownCurrent, shownTotal];
    if (self.worker.analyzing) self.analysisProgress = progress;
    [self updateWindowTitle];
    self.statusLabel.stringValue = [NSString stringWithFormat:@"%@: %@", progress, fileName];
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
    NSNumber *rowNum = self.pathIndex[inputPath];
    if (!rowNum) return;
    NSUInteger i = rowNum.unsignedIntegerValue;
    if (i >= self.fileList.count) return;
    FileEntry *e = self.fileList[i];
    e.processing = NO;

    BOOL comparable = [self plannedGainOfEntry:e] != 0;
    if (self.worker.analyzing) {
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
        BOOL replaced = LUFSpotFileWasReplaced(st);
        if (replaced) {
            [self.analysisCache[@"entries"] removeObjectForKey:inputPath];
            [self refreshIdentityForEntry:e];
        }
        if (st.length) e.status = st;
        e.analyzed = NO;
        e.reason = row[@"reason"] ?: @"";
        e.warnings = row[@"warnings"] ?: @"";
        e.resultingLufs = replaced ? (row[@"resulting_lufs"] ?: @"") : @"";
        e.resultingTruePeak = replaced ? (row[@"resulting_tp"] ?: @"") : @"";
        e.gain = row[@"actual_mp3_gain_db"] ?: @"";
        e.lufs = e.resultingLufs.length ? e.resultingLufs : (row[@"original_lufs"] ?: @"");
        e.truePeak = e.resultingTruePeak.length ? e.resultingTruePeak : (row[@"original_tp"] ?: @"");
    }
    // A failed row reports no availability, so leave the command usable.
    e.nothingToRestore = ![row[@"can_restore"] boolValue] && ![e.status isEqualToString:@"FAILED"];

    if (e == self.playerEntry) {
        // Only a choice of version changes the sound of a playing track.
        if (!comparable) self.prefersAfter = NO;
        [self closeVersionHint];
        [self refreshPlayer];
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
            [self.dockProgress updateFraction:self.progressBar.doubleValue];
        }
    }
}

- (void)workerDidFinish:(LUFSpotWorker *)worker {
    BOOL quitting = self.terminationPending;
    // An alert below can block until it is dismissed, so restore the Dock icon first.
    [self.dockProgress finish];
    if (quitting || worker.outcome == LUFSpotWorkerCancelled) {
        [self cancelCompleted];
    } else if (worker.outcome == LUFSpotWorkerFailed) {
        [self invalidateUnfinishedRequestPaths];
        [self resetInFlightStatus];
        [self alertWithTitle:[LUFSpotOperationName(worker.operation) stringByAppendingString:@" couldn\u2019t finish"]
                     message:worker.errorMessage style:NSAlertStyleCritical];
    } else {
        [self invalidateUnfinishedRequestPaths];
        if (worker.analyzing) {
            [self handleDryRunResult];
            [self resetInFlightStatus];
        } else {
            NSString *summary = worker.summary;
            if (worker.unprocessedPaths.count)
                summary = LUFSpotJoinSentences(summary ?: @"Processing finished", [self unprocessedBatchSummary]);
            self.lastApplySummary = summary;
            [self showResult:summary.length ? summary :
                @"Processing finished, but no completion summary was returned."];
        }
    }
    self.worker = nil;
    [self setBusy:NO];
    if (quitting) {
        self.terminationPending = NO;
        [NSApp replyToApplicationShouldTerminate:YES];
    } else {
        [self drainDeferredImports];
    }
}

- (void)clearPreviewForEntry:(FileEntry *)entry reason:(NSString *)reason {
    // Cached source measurements are target-independent. The worker must
    // revalidate their fingerprint before reuse, even after interruption.
    NSDictionary *analysis = self.analysisCache[@"entries"][entry.path][@"analysis"];
    NSNumber *lufs = analysis[@"integrated_lufs"], *peak = analysis[@"true_peak_dbtp"];
    entry.lufs = lufs ? [NSString stringWithFormat:@"%.2f", lufs.doubleValue] : @"";
    entry.truePeak = peak ? [NSString stringWithFormat:@"%.2f", peak.doubleValue] : @"";
    entry.analyzed = NO;
    entry.processing = NO;
    entry.status = @"";
    entry.gain = @"";
    entry.reason = reason;
    entry.warnings = @"";
    entry.resultingLufs = @"";
    entry.resultingTruePeak = @"";
}

- (void)invalidateUnfinishedRequestPaths {
    NSString *reason = [self.worker.operation isEqualToString:@"restore"] ?
        @"Try restoring this track again." : @"Analyze this track before retrying.";
    for (NSString *path in self.worker.paths) {
        if (self.worker.statuses[path]) continue;
        NSNumber *index = self.pathIndex[path];
        if (!index || index.unsignedIntegerValue >= self.fileList.count) continue;
        FileEntry *entry = self.fileList[index.unsignedIntegerValue];
        [self clearPreviewForEntry:entry reason:reason];
        // An interrupted worker may have replaced the file without reporting it.
        entry.nothingToRestore = NO;
        [self refreshIdentityForEntry:entry];
    }
}

- (void)cancelCompleted {
    NSUInteger completed = 0;
    for (NSString *path in self.worker.statuses) {
        NSNumber *index = self.pathIndex[path];
        if (index && index.unsignedIntegerValue < self.fileList.count) {
            if (LUFSpotFileWasReplaced(self.fileList[index.unsignedIntegerValue].status)) completed++;
        }
    }
    [self invalidateUnfinishedRequestPaths];
    self.applyDone = NO;
    self.lastApplySummary = nil;
    [self updateFilteredFileList];
    NSString *cancelled = [LUFSpotOperationName(self.worker.operation) stringByAppendingString:@" cancelled."];
    if (!self.worker.analyzing)
        cancelled = [cancelled stringByAppendingFormat:@" %lu %@.", (unsigned long)completed,
            [self.worker.operation isEqualToString:@"restore"] ? @"restored" : @"normalized"];
    self.statusLabel.stringValue = [cancelled stringByAppendingFormat:@" %lu ready remaining.",
        (unsigned long)[self readyInputPathsSelectedOnly:NO].count];
    self.statusLabel.toolTip = self.statusLabel.stringValue;
}

- (void)resetInFlightStatus {
    for (FileEntry *entry in self.fileList) entry.processing = NO;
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
    // A shorter list drops the selection until it is restored below.
    self.reloadingList = YES;
    [self.tableView reloadData];
    NSMutableIndexSet *selection = [NSMutableIndexSet indexSet];
    [self.filteredFileList enumerateObjectsUsingBlock:^(FileEntry *entry, NSUInteger index, BOOL *stop) {
        (void)stop;
        if ([selectedPaths containsObject:entry.path]) [selection addIndex:index];
    }];
    [self.tableView selectRowIndexes:selection byExtendingSelection:NO];
    self.reloadingList = NO;
    [self updateStatusColumnWidth];
    [self updateNormalizationControls];
    [self refreshPlayer];
}

// Status widens to its longest text, so every reason can be read by scrolling
// the list horizontally. When the text is shorter, it fills the visible width.
- (void)fitStatusColumn {
    NSTableColumn *status = [self.tableView tableColumnWithIdentifier:@"status"];
    if (!status) return;
    CGFloat available = NSWidth(self.scrollView.contentView.bounds) -
        self.tableView.intercellSpacing.width * self.tableView.numberOfColumns;
    for (NSTableColumn *column in self.tableView.tableColumns)
        if (column != status) available -= column.width;
    self.fittingStatusColumn = YES;
    status.width = MAX(MAX(status.minWidth, floor(available)), self.maximumStatusWidth);
    self.fittingStatusColumn = NO;
}

- (void)listViewportDidResize:(NSNotification *)notification {
    (void)notification;
    [self fitStatusColumn];
}

// Resizing another column changes the space left for Status.
- (void)tableViewColumnDidResize:(NSNotification *)notification {
    NSTableColumn *column = notification.userInfo[@"NSTableColumn"];
    if (self.fittingStatusColumn || [column.identifier isEqualToString:@"status"]) return;
    [self fitStatusColumn];
}

- (CGFloat)statusWidthForText:(NSString *)text {
    return ceil([text sizeWithAttributes:@{NSFontAttributeName: [NSFont systemFontOfSize:13]}].width) +
        LUFSpotStatusSymbolSlot + 12;
}

- (CGFloat)statusWidthForEntry:(FileEntry *)entry {
    NSString *status = LUFSpotShownStatus(entry);
    NSString *label = status.length ? LUFSpotStatusLabel(status) : @"";
    NSString *detail = LUFSpotDetailMessage(entry);
    return [self statusWidthForText:label.length && detail.length ?
        [NSString stringWithFormat:@"%@   %@", label, detail] : [label stringByAppendingString:detail]];
}

// A streamed result measures only its own row; the column only grows mid-batch.
- (void)updateStatusWidthForEntry:(FileEntry *)entry {
    CGFloat width = [self statusWidthForEntry:entry];
    if (width <= self.maximumStatusWidth) return;
    self.maximumStatusWidth = width;
    [self fitStatusColumn];
}

- (void)updateStatusColumnWidth {
    self.maximumStatusWidth = 0;
    for (FileEntry *entry in self.filteredFileList)
        self.maximumStatusWidth = MAX(self.maximumStatusWidth, [self statusWidthForEntry:entry]);
    [self fitStatusColumn];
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
    if ([ident isEqualToString:@"lufs"]) return LUFSpotDisplayNumber(e.lufs);
    if ([ident isEqualToString:@"truePeak"]) return LUFSpotDisplayTruePeak(e.truePeak);
    if ([ident isEqualToString:@"gain"]) return LUFSpotDisplayNumber(e.gain);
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
        [parts addObject:LUFSpotStatusLabel(LUFSpotShownStatus(entry))];
    }
    if (entry.processing) return parts.firstObject;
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
    if ([c isKindOfClass:NameCell.class]) {
        ((NameCell *)c).inPlayer = e == self.playerEntry;
        if (e == self.playerEntry) c.accessibilityLabel = [c.accessibilityLabel stringByAppendingString:@", in player"];
    }
    
    if (![tableColumn.identifier isEqualToString:@"status"]) return;
    NSString *status = LUFSpotShownStatus(e);
    c.representedObject = @[status, status.length ? LUFSpotStatusLabel(status) : @"",
        LUFSpotDetailMessage(e)];
}

- (NSMenu *)tableView:(NSTableView *)tableView menuForEvent:(NSEvent *)event {
    NSInteger row = [tableView rowAtPoint:[tableView convertPoint:event.locationInWindow fromView:nil]];
    if (row < 0 || row >= (NSInteger)self.filteredFileList.count) return nil;
    
    FileEntry *entry = self.filteredFileList[row];
    // Commands in this menu act on the selection, so a click outside it selects
    // the clicked row first, as in Mail and Music.
    if (![tableView isRowSelected:row])
        [tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Row Context Menu"];
    NSMenuItem *playItem = [menu addItemWithTitle:@"Play" action:@selector(togglePlayback:) keyEquivalent:@""];
    playItem.target = self;
    playItem.representedObject = entry;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Analyze Selected" action:@selector(performDryRunSelected:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Normalize Selected" action:@selector(performApplySelected:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Restore Original" action:@selector(restoreSelected:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *revealItem = [[NSMenuItem alloc] initWithTitle:@"Reveal in Finder"
                                                               action:@selector(revealInFinder:)
                                                        keyEquivalent:@""];
    revealItem.target = self;
    revealItem.representedObject = entry;
    [menu addItem:revealItem];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Remove from List" action:@selector(removeSelected:) keyEquivalent:@""].target = self;
    return menu;
}

- (void)revealInFinder:(id)sender {
    NSMenuItem *item = (NSMenuItem *)sender;
    FileEntry *entry = item.representedObject;
    if (entry && entry.path.length) {
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:entry.path]]];
    }
}

// ---------------------------------------------------------------------------
#pragma mark - Open panels
// ---------------------------------------------------------------------------

- (void)showOpenPanelChooseFiles:(BOOL)files
               chooseDirectories:(BOOL)dirs
                    allowedTypes:(nullable NSArray<UTType *> *)types {
    if (self.operationInProgress) return;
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
    (void)sender;
    if (self.settingsWindow) {
        [self.window endSheet:self.settingsWindow];
        self.settingsWindow = nil;
        return;
    }

    self.settingsNotificationsCheckbox = [NSButton checkboxWithTitle:@"Show notifications on completion"
        target:nil action:nil];
    self.settingsNotificationsCheckbox.state = self.showNotifications ? NSControlStateValueOn : NSControlStateValueOff;

    NSStackView *stack = [NSStackView stackViewWithViews:@[[self sheetHeading:@"Settings"],
        self.settingsNotificationsCheckbox]];
    stack.spacing = 16;
    [stack.widthAnchor constraintEqualToConstant:360].active = YES;

    NSButton *done = [NSButton buttonWithTitle:@"Done" target:self action:@selector(saveSettings:)];
    NSWindow *sheet = [self sheetWithContent:stack done:done];
    sheet.title = @"Settings";
    sheet.delegate = self;
    self.settingsWindow = sheet;
    __weak typeof(self) weakSelf = self;
    [self.window beginSheet:sheet completionHandler:^(NSModalResponse returnCode) {
        (void)returnCode;
        if (weakSelf.settingsWindow == sheet) weakSelf.settingsWindow = nil;
    }];
}

- (void)windowWillClose:(NSNotification *)notification {
    if (notification.object == self.settingsWindow) self.settingsWindow = nil;
}

- (void)saveSettings:(id)sender {
    (void)sender;
    self.showNotifications = self.settingsNotificationsCheckbox.state == NSControlStateValueOn;
    [[NSUserDefaults standardUserDefaults] setBool:self.showNotifications forKey:@"LUFSpotShowNotifications"];
    if (self.showNotifications) [self setupNotifications];

    [self.window endSheet:self.settingsWindow];
    self.settingsWindow = nil;
}

// ---------------------------------------------------------------------------
#pragma mark - Dry run
// ---------------------------------------------------------------------------

- (NSDictionary *)workerRequestForOperation:(NSString *)operation paths:(NSArray<NSString *> *)paths {
    NSMutableDictionary *entries = [NSMutableDictionary dictionary];
    for (NSString *path in paths) {
        NSDictionary *cached = self.analysisCache[@"entries"][path];
        if (cached) entries[path] = cached;
    }
    NSMutableDictionary *request = [@{
        @"protocol_version": @(LUFSpotWorkerProtocolVersion), @"operation": operation, @"paths": paths,
    } mutableCopy];
    // Restoring undoes recorded changes, so it has no target.
    if (![operation isEqualToString:@"restore"]) request[@"target_lufs"] = @(self.targetLUFS);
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
    if (self.operationInProgress) return;
    NSSet *selected = selectedOnly ? [self selectedInputPaths] : nil;
    if (![self commitTargetInput]) return;
    NSMutableArray *paths = [NSMutableArray array];
    for (FileEntry *entry in self.fileList) {
        if (!selectedOnly || [selected containsObject:entry.path]) [paths addObject:entry.path];
    }
    if (!paths.count) return;
    // The worker revalidates fingerprints even when reusing measurements.
    self.analysisProgress = @"Analyzing files…";
    self.analysisPaths = [NSSet setWithArray:paths];
    [self setBusy:YES];
    self.statusLabel.stringValue = self.analysisProgress;
    [self launchWorkerWithRequest:[self workerRequestForOperation:@"analyze" paths:paths]];
}

- (void)handleDryRunResult {
    self.applyDone = NO;
    self.lastApplySummary = nil;
    self.dryRunDone = YES;
    self.targetPreviewStale = NO;
    [self updateFilteredFileList];
    [self updateStatusForCount];

    if (self.showNotifications && self.worker.paths.count) {
        UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:[NSUUID UUID].UUIDString
            content:[self analysisCompletionNotificationContent] trigger:nil];
        [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:request withCompletionHandler:nil];
    }
}

- (NSString *)unprocessedBatchSummary {
    return [NSString stringWithFormat:@"%@ %@ not processed. %@",
        LUFSpotFileCount(self.worker.unprocessedPaths.count), self.worker.unprocessedPaths.count == 1 ? @"was" : @"were",
        [self.worker.operation isEqualToString:@"restore"] ? @"Try restoring again." : @"Analyze before retrying."];
}

- (NSDictionary<NSString *, NSNumber *> *)batchStatusCounts {
    NSMutableDictionary *counts = [NSMutableDictionary dictionary];
    for (NSString *path in self.worker.paths) {
        NSString *status = self.worker.statuses[path] ?: @"unprocessed";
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
    content.body = [NSString stringWithFormat:@"%@: %@", LUFSpotFileCount(self.worker.paths.count),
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
    if (self.operationInProgress) return;
    if (![self commitTargetInput] || !self.dryRunDone || self.targetPreviewStale) return;
    NSArray *paths = [self readyInputPathsSelectedOnly:selectedOnly];
    if (!paths.count) return;
    [self changeFilesAtPaths:paths operation:@"normalize" progress:@"Normalizing files\u2026"];
}

- (NSArray<NSString *> *)restorableSelectedPaths {
    NSSet *selected = [self selectedInputPaths];
    NSMutableArray *paths = [NSMutableArray array];
    for (FileEntry *entry in self.fileList) {
        if ([selected containsObject:entry.path] && !entry.nothingToRestore) [paths addObject:entry.path];
    }
    return paths;
}

- (void)restoreSelected:(id)sender {
    (void)sender;
    if (self.operationInProgress) return;
    NSArray *paths = [self restorableSelectedPaths];
    if (paths.count) [self changeFilesAtPaths:paths operation:@"restore" progress:@"Restoring files\u2026"];
}

- (void)changeFilesAtPaths:(NSArray<NSString *> *)paths operation:(NSString *)operation progress:(NSString *)progress {
    // The player would keep playing the old version of a replaced file.
    [self closePlayer:nil];
    self.replacingFiles = YES;
    [self setBusy:YES];
    self.applyDone = NO;
    self.lastApplySummary = nil;
    self.statusLabel.stringValue = progress;
    [self launchWorkerWithRequest:[self workerRequestForOperation:operation paths:paths]];
}

- (UNMutableNotificationContent *)completionNotificationContent:(NSString *)summary {
    NSDictionary *counts = [self batchStatusCounts];
    BOOL hasFailures = [counts[@"FAILED"] unsignedIntegerValue] > 0;
    BOOL hasUnprocessed = [counts[@"unprocessed"] unsignedIntegerValue] > 0;
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    NSString *name = LUFSpotOperationName(self.worker.operation);
    content.title = hasFailures ? [name stringByAppendingString:@" finished with errors"] :
        (hasUnprocessed ? @"Some files were not processed" : [name stringByAppendingString:@" finished"]);
    content.body = summary;
    content.sound = [UNNotificationSound defaultSound];
    content.categoryIdentifier = @"APPLY_COMPLETE";
    return content;
}

- (void)showResult:(NSString *)outStr {
    if (self.showNotifications && self.worker.paths.count) {
        UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:[NSUUID UUID].UUIDString
            content:[self completionNotificationContent:outStr] trigger:nil];
        [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:request withCompletionHandler:nil];
    }

    // Batch completion does not invalidate previews for untouched inputs.
    self.applyDone = YES;
    self.finishedOperation = self.worker.operation;
    [self updateFilteredFileList];
    [self updateStatusForCount];
}

// ---------------------------------------------------------------------------
#pragma mark - Alerts
// ---------------------------------------------------------------------------

// Alerts attach to the window they concern, or to its open sheet, so the rest
// of the app stays usable. AppKit queues a sheet while another is attached.
- (void)alertWithTitle:(NSString *)title message:(NSString *)message style:(NSAlertStyle)style {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = title;
    alert.informativeText = message;
    alert.alertStyle = style;
    NSWindow *host = self.window;
    while (host.attachedSheet) host = host.attachedSheet;
    if (host.isVisible) {
        [alert beginSheetModalForWindow:host completionHandler:nil];
    } else {
        [alert runModal];
    }
}

- (void)showAbout:(id)sender {
    // An empty build version hides the "(1.0.0)" that repeats the short version.
    [NSApp orderFrontStandardAboutPanelWithOptions:@{NSAboutPanelOptionVersion: @""}];
    (void)sender;
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))completionHandler {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *action = response.actionIdentifier;

        if ([action isEqualToString:@"SHOW_APP"] || [action isEqualToString:UNNotificationDefaultActionIdentifier]) {
            [NSApp activate];
            [self.window makeKeyAndOrderFront:nil];
        } else if ([action isEqualToString:@"DO_APPLY"]) {
            [NSApp activate];
            [self performApply:nil];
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
