//
//  LUFSpot main.m — native macOS drop-target window.
//
//  This is the app's executable. It:
//    * shows a single drop-target window (a file list with a drop overlay),
//    * accepts file/folder drops both on the app icon (NSApplication openFiles:)
//      and inside the window (ReviewModeView),
//    * offers an "Add Files\u2026" action for files and folders,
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
// Shown in place of the status while the worker handles this track. The status
// stays as it was, so filters, counts and eligibility ignore a run's progress.
@property (nonatomic, assign) BOOL processing;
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

static NSString *LUFSpotShownStatus(FileEntry *entry) {
    return entry.processing ? @"processing" : entry.status ?: @"";
}

static NSString *LUFSpotStatusMessage(FileEntry *entry) {
    // A reason from an earlier run does not describe the track being processed.
    if (entry.processing) return LUFSpotStatusLabel(@"processing");
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSString *label = LUFSpotStatusLabel(entry.status);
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
            @"FAILED": red, @"processing": gray, @"SKIPPED_NOT_MP3": gray, @"SKIPPED_NOT_FOUND": gray,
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

@interface AppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSPathControlDelegate, UNUserNotificationCenterDelegate, NSMenuItemValidation>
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
@property (nonatomic, strong) NSProgressIndicator *progressBar;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSStackView *statusRow;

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
    @property (nonatomic, strong) NSPathControl *settingsPathControl;
    @property (nonatomic, strong) NSWindow *helpWindow;
    @property (nonatomic, strong) NSButton *settingsAskCheckbox;
    @property (nonatomic, strong) NSButton *settingsNotificationsCheckbox;

    // Streaming task support
    @property (nonatomic, strong) NSTask *activeTask;
    @property (nonatomic, strong) NSMutableData *taskOutputBuffer;
    @property (nonatomic, strong) NSMutableData *taskErrorBuffer;
    @property (nonatomic, assign) BOOL activeTaskIsDryRun;
    @property (nonatomic, copy) NSString *applySummary;
    @property (nonatomic, copy) NSString *applyOutputPath;
    @property (nonatomic, strong) NSMutableDictionary *analysisCache;
    @property (nonatomic, assign) BOOL operationInProgress;
    @property (nonatomic, strong) NSMutableArray<NSDictionary *> *deferredImports;
    @property (nonatomic, assign) CGFloat maximumStatusWidth;
    @property (nonatomic, assign) BOOL fittingStatusColumn;
    @property (nonatomic, copy) NSString *activeOperation;
    @property (nonatomic, copy) NSArray<NSString *> *activeRequestPaths;
    @property (nonatomic, copy) NSSet<NSString *> *activeRequestPathSet;
    @property (nonatomic, strong) NSMutableSet<NSString *> *startedRequestPaths;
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
    UNNotificationAction *showAppAction = [UNNotificationAction actionWithIdentifier:@"SHOW_APP"
        title:@"Show App" options:UNNotificationActionOptionForeground];
    UNNotificationAction *applyAction = [UNNotificationAction actionWithIdentifier:@"DO_APPLY"
        title:@"Normalize All" options:UNNotificationActionOptionForeground];
    UNNotificationCategory *applyCategory = [UNNotificationCategory categoryWithIdentifier:@"APPLY_COMPLETE"
        actions:@[showAppAction, openFolderAction] intentIdentifiers:@[] options:UNNotificationCategoryOptionCustomDismissAction];
    UNNotificationCategory *applyNoOutputCategory = [UNNotificationCategory categoryWithIdentifier:@"APPLY_COMPLETE_NO_OUTPUT"
        actions:@[showAppAction] intentIdentifiers:@[] options:UNNotificationCategoryOptionCustomDismissAction];
    UNNotificationCategory *dryRunCategory = [UNNotificationCategory categoryWithIdentifier:@"DRY_RUN_COMPLETE"
        actions:@[showAppAction, applyAction] intentIdentifiers:@[] options:UNNotificationCategoryOptionCustomDismissAction];
    [center setNotificationCategories:[NSSet setWithObjects:applyCategory, applyNoOutputCategory, dryRunCategory, nil]];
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
    [fileMenu addItemWithTitle:@"Analyze Selected" action:@selector(performDryRunSelected:) keyEquivalent:@""];
    [fileMenu addItemWithTitle:@"Analyze All" action:@selector(performDryRun:) keyEquivalent:@"r"];
    [fileMenu addItemWithTitle:@"Normalize Selected" action:@selector(performApplySelected:) keyEquivalent:@""];
    [fileMenu addItemWithTitle:@"Normalize All" action:@selector(performApply:) keyEquivalent:@""];
    [fileMenu addItemWithTitle:@"Cancel" action:@selector(cancelTask:) keyEquivalent:@"."];
    [fileMenu addItem:[NSMenuItem separatorItem]];
    [fileMenu addItemWithTitle:@"Open Output Folder" action:@selector(openOutputFolder:) keyEquivalent:@""];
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
        @[@"checkmark.circle", @"Normalize", (@"Normalize All or Normalize Selected saves verified copies in a "
            "LUFSpot Normalized Audio folder inside your chosen folder. Original files stay unchanged.")],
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
        @"Files that need no gain change produce no copy."]) {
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
    // -fitStatusColumn sizes Status to its content or the remaining width.
    self.tableView.columnAutoresizingStyle = NSTableViewNoColumnAutoresizing;
    // The scroll view owns the document view's frame. Autoresizing-mask
    // constraints from the initial frame once grew the window during reloadData.
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;

    NSTableColumn *colName = [self addColumn:@"name" title:@"File" numeric:NO
        cell:[[CenteredTextCell alloc] initTextCell:@""]];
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

    // Status row: run summary, then output access or progress, then the selection.
    self.statusLabel = [NSTextField labelWithString:@""];
    self.statusLabel.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.statusLabel.textColor = NSColor.secondaryLabelColor;
    self.statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    // Long summaries truncate instead of widening the window.
    [self.statusLabel setContentHuggingPriority:NSLayoutPriorityDefaultLow
        forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.statusLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
        forOrientation:NSLayoutConstraintOrientationHorizontal];

    self.openOutputBtn = [NSButton buttonWithTitle:@"Open Output Folder" target:self
        action:@selector(openOutputFolder:)];
    self.openOutputBtn.image = [NSImage imageWithSystemSymbolName:@"folder" accessibilityDescription:nil];
    self.openOutputBtn.imagePosition = NSImageLeading;
    self.openOutputBtn.controlSize = NSControlSizeSmall;
    self.openOutputBtn.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    self.openOutputBtn.toolTip = @"Open the folder containing your copies in Finder";
    self.openOutputBtn.accessibilityHelp = self.openOutputBtn.toolTip;
    self.openOutputBtn.hidden = YES;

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

    self.statusRow = [NSStackView stackViewWithViews:@[self.statusLabel, self.openOutputBtn,
        self.progressBar, self.selectionLabel]];
    self.statusRow.distribution = NSStackViewDistributionFill;
    self.statusRow.spacing = 12;
    self.statusRow.edgeInsets = NSEdgeInsetsMake(0, 2, 0, 2);
    self.statusRow.translatesAutoresizingMaskIntoConstraints = NO;
    [self.reviewModeView addSubview:self.statusRow];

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
        help:@"Normalize only ready tracks in the selection" action:@selector(performApplySelected:)];
    self.dryRunBtn = [self actionButton:@"Analyze All"
        help:@"Analyze all tracks, including tracks hidden by the filter" action:@selector(performDryRun:)];
    self.dryRunBtn.keyEquivalent = @"r";
    self.dryRunBtn.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    self.applyBtn = [self actionButton:@"Normalize All"
        help:@"Normalize all ready tracks, including tracks hidden by the filter" action:@selector(performApply:)];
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
    // A fixed status row keeps the list still when the output button appears.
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

    // Focus moves from the list through its tools, then the Selected and All actions.
    self.tableView.nextKeyView = self.addMoreBtn;
    self.addMoreBtn.nextKeyView = self.removeBtn;
    self.removeBtn.nextKeyView = self.settingsBtn;
    self.settingsBtn.nextKeyView = self.dryRunSelectedBtn;
    self.dryRunSelectedBtn.nextKeyView = self.applySelectedBtn;
    self.applySelectedBtn.nextKeyView = self.dryRunBtn;
    self.dryRunBtn.nextKeyView = self.applyBtn;
    self.applyBtn.nextKeyView = self.cancelBtn;
    self.cancelBtn.nextKeyView = self.openOutputBtn;
    self.openOutputBtn.nextKeyView = self.targetField;
    self.targetField.nextKeyView = self.filterControl;
    self.filterControl.nextKeyView = self.tableView;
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
    self.reviewModeView.dropOverlay.emptyState = empty;
    self.reviewModeView.dropOverlay.hidden = empty ? NO : YES;
    // The empty state explains itself; filtering and summaries need files.
    self.filterControl.hidden = empty;
    self.statusRow.hidden = empty;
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
    // List and batch commands mirror their buttons, and wait while a sheet is open.
    NSDictionary<NSString *, NSButton *> *buttons = @{
        NSStringFromSelector(@selector(removeSelected:)): self.removeBtn,
        NSStringFromSelector(@selector(performDryRunSelected:)): self.dryRunSelectedBtn,
        NSStringFromSelector(@selector(performDryRun:)): self.dryRunBtn,
        NSStringFromSelector(@selector(performApplySelected:)): self.applySelectedBtn,
        NSStringFromSelector(@selector(performApply:)): self.applyBtn,
        NSStringFromSelector(@selector(cancelTask:)): self.cancelBtn,
        NSStringFromSelector(@selector(openOutputFolder:)): self.openOutputBtn,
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
        NSUInteger ready = [self readyInputPathsSelectedOnly:NO].count;
        NSString *finished = ready ? [NSString stringWithFormat:
            @"Normalization finished. %lu ready remaining.", (unsigned long)ready] : @"Normalization finished.";
        self.statusLabel.stringValue = LUFSpotJoinSentences(finished, self.lastApplySummary);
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
        // The empty list shows its own drop instructions.
        self.statusLabel.stringValue = @"";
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
        self.progressBar.doubleValue = 0;
        self.progressBar.hidden = NO;
        [self.dryRunBtn setEnabled:NO];
        [self.dryRunSelectedBtn setEnabled:NO];
        [self.applySelectedBtn setEnabled:NO];
        [self.applyBtn setHidden:YES];
        [self.removeBtn setEnabled:NO];
        [self.addMoreBtn setEnabled:NO];
        [self.cancelBtn setHidden:NO];
    } else {
        self.progressBar.hidden = YES;
        [self.cancelBtn setHidden:YES];
        [self.applyBtn setHidden:NO];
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
        [self alertWithTitle:@"Couldn\u2019t start processing"
                      message:serializationError.localizedDescription ?: @"Could not prepare the processing request."
                        style:NSAlertStyleCritical];
        [self drainDeferredImports];
        return;
    }

    self.taskOutputBuffer = [NSMutableData data];
    self.taskErrorBuffer = [NSMutableData data];
    self.activeTaskIsDryRun = isDryRun;
    self.activeOperation = request[@"operation"];
    self.activeRequestPaths = [request[@"paths"] isKindOfClass:[NSArray class]] ? request[@"paths"] : @[];
    self.activeRequestPathSet = [NSSet setWithArray:self.activeRequestPaths];
    self.startedRequestPaths = [NSMutableSet set];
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
        [self alertWithTitle:@"Couldn\u2019t start processing"
                      message:@"Could not start audio processing. The input connection failed."
                        style:NSAlertStyleCritical];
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
        self.startedRequestPaths = nil;
        self.completedRequestPaths = nil;
        self.batchResultStatuses = nil;
        self.unprocessedRequestPaths = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != weakSelf.workerLaunchGeneration) return;
            [weakSelf setBusy:NO];
            [weakSelf updateStatusForCount];
            [weakSelf alertWithTitle:@"Couldn\u2019t start processing"
                             message:launchError.localizedDescription ?: @"Could not start audio processing."
                               style:NSAlertStyleCritical];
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
        if ([type isEqualToString:@"file_start"]) {
            NSString *path = [obj[@"path"] isKindOfClass:NSString.class] ? obj[@"path"] : nil;
            if (self.terminalEventReceived) self.workerProtocolError = @"Worker started a file after its terminal event.";
            else if (!path || ![self.activeRequestPathSet containsObject:path])
                self.workerProtocolError = @"Worker started a file outside the request.";
            else if ([self.startedRequestPaths containsObject:path] || [self.completedRequestPaths containsObject:path])
                self.workerProtocolError = @"Worker started a file more than once.";
            else [self handleFileStart:path];
        } else if ([type isEqualToString:@"progress"]) {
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

- (void)handleFileStart:(NSString *)path {
    [self.startedRequestPaths addObject:path];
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
    e.processing = NO;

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
        [self alertWithTitle:self.activeTaskIsDryRun ? @"Analysis couldn\u2019t finish" : @"Normalization couldn\u2019t finish"
                     message:message style:NSAlertStyleCritical];
    } else if (!self.activeTaskIsDryRun) {
        // Build the completion message from the captured result line.
        NSString *outStr = self.applySummary.length ? self.applySummary :
            @"Processing finished, but no completion summary was returned.";
        if (self.applyOutputPath.length) outStr = [outStr stringByAppendingFormat:@"\n\nOutput folder: %@", self.applyOutputPath];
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
    self.activeOperation = nil;
    self.activeRequestPaths = nil;
    self.activeRequestPathSet = nil;
    self.startedRequestPaths = nil;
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
    entry.processing = NO;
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
    [menu addItemWithTitle:@"Analyze Selected" action:@selector(performDryRunSelected:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Normalize Selected" action:@selector(performApplySelected:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];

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
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Remove from List" action:@selector(removeSelected:) keyEquivalent:@""].target = self;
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
    (void)sender;
    if (self.settingsWindow) {
        [self.window endSheet:self.settingsWindow];
        self.settingsWindow = nil;
        return;
    }
    NSString *directory = self.defaultOutputDirectory ?: [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"];

    NSTextField *folderLabel = [NSTextField labelWithString:@"Save copies inside"];
    self.settingsPathControl = [[NSPathControl alloc] initWithFrame:NSZeroRect];
    self.settingsPathControl.pathStyle = NSPathStylePopUp;
    self.settingsPathControl.URL = [NSURL fileURLWithPath:directory isDirectory:YES];
    self.settingsPathControl.delegate = self;
    self.settingsPathControl.target = self;
    self.settingsPathControl.action = @selector(settingsPathChosen:);
    self.settingsPathControl.accessibilityLabel = @"Save copies inside";
    NSTextField *folderHint = [self wrappingLabel:@"Copies go in the LUFSpot Normalized Audio subfolder."
        size:11 width:360];

    self.settingsAskCheckbox = [NSButton checkboxWithTitle:@"Choose a save folder before normalizing"
        target:nil action:nil];
    self.settingsAskCheckbox.state = self.askBeforeApply ? NSControlStateValueOn : NSControlStateValueOff;
    self.settingsNotificationsCheckbox = [NSButton checkboxWithTitle:@"Show notifications on completion"
        target:nil action:nil];
    self.settingsNotificationsCheckbox.state = self.showNotifications ? NSControlStateValueOn : NSControlStateValueOff;

    NSStackView *stack = [NSStackView stackViewWithViews:@[[self sheetHeading:@"Settings"], folderLabel,
        self.settingsPathControl, folderHint, self.settingsAskCheckbox, self.settingsNotificationsCheckbox]];
    stack.spacing = 8;
    [stack setCustomSpacing:16 afterView:stack.arrangedSubviews[0]];
    [stack setCustomSpacing:4 afterView:folderLabel];
    [stack setCustomSpacing:4 afterView:self.settingsPathControl];
    [stack setCustomSpacing:18 afterView:folderHint];
    [self.settingsPathControl.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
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

// A pop-up path control reports a chosen ancestor through clickedPathItem
// without changing its own URL; Choose sets the URL directly.
- (void)settingsPathChosen:(NSPathControl *)sender {
    NSURL *url = sender.clickedPathItem.URL ?: sender.URL;
    if (url) sender.URL = url;
}

- (void)pathControl:(NSPathControl *)pathControl willDisplayOpenPanel:(NSOpenPanel *)panel {
    (void)pathControl;
    panel.canChooseDirectories = YES;
    panel.canChooseFiles = NO;
    panel.canCreateDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.message = @"Choose a default save folder for normalized audio files";
    panel.prompt = @"Choose";
}

- (void)saveSettings:(id)sender {
    (void)sender;
    NSString *dirPath = self.settingsPathControl.URL.path;
    if (!dirPath.length) dirPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"];
    BOOL isDirectory = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:dirPath isDirectory:&isDirectory] || !isDirectory) {
        [self alertWithTitle:@"Invalid output location" message:@"Choose an existing folder."
                       style:NSAlertStyleWarning];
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
    content.categoryIdentifier = self.applyOutputPath.length ? @"APPLY_COMPLETE" : @"APPLY_COMPLETE_NO_OUTPUT";
    content.userInfo = @{@"outputPath": self.applyOutputPath ?: @""};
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
    [self restorePublishedOutputAccess];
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
        NSDictionary *userInfo = response.notification.request.content.userInfo;
        NSString *outPath = [userInfo[@"outputPath"] isKindOfClass:[NSString class]]
            ? userInfo[@"outputPath"] : nil;
        NSString *action = response.actionIdentifier;

        if ([action isEqualToString:@"SHOW_APP"] || [action isEqualToString:UNNotificationDefaultActionIdentifier]) {
            [NSApp activate];
            [self.window makeKeyAndOrderFront:nil];
        } else if ([action isEqualToString:@"DO_APPLY"]) {
            [NSApp activate];
            [self performApply:nil];
        } else if ([action isEqualToString:@"OPEN_FOLDER"] && outPath.length) {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:outPath]];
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
