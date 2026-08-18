//
//  LUFSpot main.m — native macOS drop-target window.
//
//  This is the app's executable. It:
//    * shows a window with a dashed "drop here" zone when opened directly,
//    * accepts file/folder drops both on the app icon (NSApplication openFiles:)
//      and inside the window (custom DropView),
//    * offers "Open Files…" / "Open Folder…" buttons,
//    * lets the user dry-run to preview changes, then apply them.
//
//  No Electron, no web view, no extra framework beyond AppKit.
//
#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@class AppDelegate;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

@interface DropView : NSView
@property (nonatomic, assign) BOOL highlight;
@end

@implementation DropView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    }
    return self;
}
- (BOOL)isOpaque { return NO; }

- (NSArray<NSURL *> *)fileURLsFromPasteboard:(NSPasteboard *)pb {
    return [pb readObjectsForClasses:@[[NSURL class]]
                            options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
}

- (BOOL)hasUsableContent:(NSPasteboard *)pb {
    for (NSURL *url in [self fileURLsFromPasteboard:pb]) {
        NSString *path = url.path;
        BOOL isDir = NO;
        [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir];
        if (isDir) return YES;
        if ([[path pathExtension].lowercaseString isEqualToString:@"mp3"]) return YES;
    }
    return NO;
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    if ([self hasUsableContent:[sender draggingPasteboard]]) {
        self.highlight = YES;
        [self setNeedsDisplay:YES];
        return NSDragOperationCopy;
    }
    return NSDragOperationNone;
}
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    return [self hasUsableContent:[sender draggingPasteboard]] ? NSDragOperationCopy : NSDragOperationNone;
}
- (void)draggingExited:(id)sender { self.highlight = NO; [self setNeedsDisplay:YES]; }

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    self.highlight = NO;
    [self setNeedsDisplay:YES];
    NSArray<NSURL *> *urls = [self fileURLsFromPasteboard:[sender draggingPasteboard]];
    if (urls.count) {
        NSMutableArray *paths = [NSMutableArray arrayWithCapacity:urls.count];
        for (NSURL *url in urls) [paths addObject:url.path];
        id del = [NSApp delegate];
        if ([del respondsToSelector:@selector(addFiles:)])
            [del performSelector:@selector(addFiles:) withObject:paths];
    }
    return YES;
}

- (void)drawRect:(NSRect)dirty {
    [super drawRect:dirty];
    NSRect b = NSInsetRect(self.bounds, 14, 14);
    CGFloat dash[] = {7, 5};
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:b xRadius:14 yRadius:14];
    [path setLineWidth:2.5];
    NSColor *stroke = self.highlight
        ? [NSColor colorWithCalibratedRed:0.15 green:0.55 blue:0.95 alpha:1.0]
        : [NSColor colorWithCalibratedRed:0.2 green:0.55 blue:0.9 alpha:0.55];
    [stroke set];
    [path setLineDash:dash count:2 phase:0];
    [path stroke];

    NSString *t1 = @"Drop MP3 files or folders here";
    NSString *t2 = @"or use the buttons below  ·  output goes to \u201cSpotify Normalized/\u201d";
    NSDictionary *a = @{NSFontAttributeName:[NSFont systemFontOfSize:19 weight:NSFontWeightMedium],
                        NSForegroundColorAttributeName:[NSColor labelColor]};
    NSDictionary *b2 = @{NSFontAttributeName:[NSFont systemFontOfSize:11],
                         NSForegroundColorAttributeName:[NSColor secondaryLabelColor]};
    NSSize s1 = [t1 sizeWithAttributes:a];
    NSSize s2 = [t2 sizeWithAttributes:b2];
    CGFloat gap = 8;
    CGFloat totalH = s1.height + gap + s2.height;
    CGFloat cx = NSMidX(self.bounds);
    CGFloat y = NSMidY(self.bounds) + totalH/2 - s1.height;
    [t1 drawAtPoint:NSMakePoint(cx - s1.width/2, y) withAttributes:a];
    [t2 drawAtPoint:NSMakePoint(cx - s2.width/2, y - s1.height - gap) withAttributes:b2];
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
    return e;
}
@end


// ---------------------------------------------------------------------------
#pragma mark - AppDelegate
// ---------------------------------------------------------------------------

@interface AppDelegate : NSObject <NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSMutableArray *pendingFiles;

// Drop mode views
@property (nonatomic, strong) NSView *dropModeView;

// Review mode views
@property (nonatomic, strong) NSView *reviewModeView;
@property (nonatomic, strong) NSScrollView *scrollView;
@property (nonatomic, strong) NSTableView *tableView;
@property (nonatomic, strong) NSButton *removeBtn;
@property (nonatomic, strong) NSButton *addMoreBtn;
@property (nonatomic, strong) NSButton *dryRunBtn;
@property (nonatomic, strong) NSButton *applyBtn;
@property (nonatomic, strong) NSProgressIndicator *spinner;
@property (nonatomic, strong) NSTextField *statusLabel;

// Data
@property (nonatomic, strong) NSMutableArray<FileEntry *> *fileList;
@property (nonatomic, assign) BOOL dryRunDone;
@property (nonatomic, assign) NSString *outputRoot;
@end

@implementation AppDelegate

// ---------------------------------------------------------------------------
#pragma mark - Tooling helpers
// ---------------------------------------------------------------------------

- (NSString *)findPython {
    NSArray *cands = @[@"/opt/homebrew/bin/python3", @"/usr/local/bin/python3"];
    for (NSString *c in cands)
        if ([[NSFileManager defaultManager] fileExistsAtPath:c]) return c;
    return @"python3";
}

- (NSString *)backendScript {
    return [[[NSBundle mainBundle] resourcePath]
            stringByAppendingPathComponent:@"lufspot/lufspot_cli.py"];
}

// ---------------------------------------------------------------------------
#pragma mark - App lifecycle
// ---------------------------------------------------------------------------

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    [self buildMenu];
    [self buildWindow];
    if (self.pendingFiles.count) {
        NSArray *p = [self.pendingFiles copy];
        self.pendingFiles = nil;
        [self addFiles:p];
    }
}

- (void)buildMenu {
    NSMenu *mainMenu = [[NSMenu alloc] initWithTitle:@"MainMenu"];
    NSMenuItem *appMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:appMenuItem];

    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"LUFSpot"];
    [appMenuItem setSubmenu:appMenu];
    [appMenu addItemWithTitle:@"Quit LUFSpot"
                        action:@selector(terminate:)
                 keyEquivalent:@"q"];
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
    return YES;
}

// ---------------------------------------------------------------------------
#pragma mark - Window construction
// ---------------------------------------------------------------------------

- (void)buildWindow {
    NSRect r = NSMakeRect(0, 0, 580, 440);
    NSUInteger style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
                     | NSWindowStyleMaskResizable;
    self.window = [[NSWindow alloc] initWithContentRect:r
                                              styleMask:style
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"LUFSpot";
    self.window.releasedWhenClosed = NO;
    self.window.minSize = NSMakeSize(520, 340);
    NSView *content = self.window.contentView;

    self.fileList = [NSMutableArray array];
    self.dryRunDone = NO;

    // --- Drop mode view ---
    self.dropModeView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 580, 440)];
    self.dropModeView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    DropView *dv = [[DropView alloc] initWithFrame:NSMakeRect(20, 80, 540, 320)];
    dv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [self.dropModeView addSubview:dv];

    NSButton *filesBtn = [NSButton buttonWithTitle:@"Open Files\u2026"
                                            target:self
                                            action:@selector(openFiles:)];
    NSButton *folderBtn = [NSButton buttonWithTitle:@"Open Folder\u2026"
                                             target:self
                                             action:@selector(openFolder:)];
    [filesBtn setFrame:NSMakeRect(110, 34, 160, 32)];
    [folderBtn setFrame:NSMakeRect(310, 34, 160, 32)];
    [self.dropModeView addSubview:filesBtn];
    [self.dropModeView addSubview:folderBtn];

    [content addSubview:self.dropModeView];

    // --- Review mode view (initially hidden) ---
    self.reviewModeView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 580, 440)];
    self.reviewModeView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.reviewModeView.hidden = YES;

    // Table with scroll
    self.scrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(20, 74, 540, 340)];
    self.scrollView.hasVerticalScroller = YES;
    self.scrollView.hasHorizontalScroller = NO;
    self.scrollView.autohidesScrollers = YES;
    self.scrollView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.scrollView.borderType = NSBezelBorder;

    self.tableView = [[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, 536, 340)];
    self.tableView.allowsMultipleSelection = YES;
    self.tableView.usesAlternatingRowBackgroundColors = YES;
    self.tableView.rowHeight = 22;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;

    NSTableColumn *colName = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    colName.title = @"File";
    colName.width = 200;
    colName.minWidth = 120;
    [self.tableView addTableColumn:colName];

    NSTableColumn *colLufs = [[NSTableColumn alloc] initWithIdentifier:@"lufs"];
    colLufs.title = @"LUFS";
    colLufs.width = 72;
    colLufs.minWidth = 60;
    [self.tableView addTableColumn:colLufs];

    NSTableColumn *colTp = [[NSTableColumn alloc] initWithIdentifier:@"truePeak"];
    colTp.title = @"True Peak";
    colTp.width = 80;
    colTp.minWidth = 65;
    [self.tableView addTableColumn:colTp];

    NSTableColumn *colGain = [[NSTableColumn alloc] initWithIdentifier:@"gain"];
    colGain.title = @"Gain";
    colGain.width = 72;
    colGain.minWidth = 60;
    [self.tableView addTableColumn:colGain];

    NSTableColumn *colStatus = [[NSTableColumn alloc] initWithIdentifier:@"status"];
    colStatus.title = @"Status";
    colStatus.width = 120;
    colStatus.minWidth = 90;
    [self.tableView addTableColumn:colStatus];

    self.scrollView.documentView = self.tableView;
    [self.reviewModeView addSubview:self.scrollView];

    // Buttons row
    self.removeBtn = [NSButton buttonWithTitle:@"Remove"
                                        target:self
                                        action:@selector(removeSelected:)];
    [self.removeBtn setFrame:NSMakeRect(20, 30, 90, 28)];
    [self.removeBtn setEnabled:NO];
    [self.reviewModeView addSubview:self.removeBtn];

    self.addMoreBtn = [NSButton buttonWithTitle:@"Add More\u2026"
                                         target:self
                                         action:@selector(switchToDropMode:)];
    [self.addMoreBtn setFrame:NSMakeRect(120, 30, 100, 28)];
    [self.reviewModeView addSubview:self.addMoreBtn];

    self.dryRunBtn = [NSButton buttonWithTitle:@"Dry Run"
                                        target:self
                                        action:@selector(performDryRun:)];
    [self.dryRunBtn setFrame:NSMakeRect(340, 30, 90, 28)];
    [self.dryRunBtn setKeyEquivalent:@"r"];
    [self.dryRunBtn setKeyEquivalentModifierMask:NSEventModifierFlagCommand];
    [self.reviewModeView addSubview:self.dryRunBtn];

    self.applyBtn = [NSButton buttonWithTitle:@"Apply"
                                       target:self
                                       action:@selector(performApply:)];
    [self.applyBtn setFrame:NSMakeRect(440, 30, 90, 28)];
    [self.applyBtn setKeyEquivalent:@"\r"];
    [self.applyBtn setEnabled:NO];
    [self.reviewModeView addSubview:self.applyBtn];

    // Status label
    self.statusLabel = [NSTextField labelWithString:@""];
    [self.statusLabel setFrame:NSMakeRect(20, 6, 400, 20)];
    [self.statusLabel setFont:[NSFont systemFontOfSize:11]];
    [self.statusLabel setTextColor:[NSColor secondaryLabelColor]];
    [self.reviewModeView addSubview:self.statusLabel];

    // Spinner
    self.spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(540, 8, 20, 20)];
    self.spinner.style = NSProgressIndicatorStyleSpinning;
    self.spinner.controlSize = NSControlSizeSmall;
    self.spinner.displayedWhenStopped = NO;
    [self.reviewModeView addSubview:self.spinner];

    [content addSubview:self.reviewModeView];

    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

// ---------------------------------------------------------------------------
#pragma mark - Mode switching
// ---------------------------------------------------------------------------

- (void)switchToReviewMode {
    self.dropModeView.hidden = YES;
    self.reviewModeView.hidden = NO;
    [self.window setTitle:[NSString stringWithFormat:@"LUFSpot \u2014 %lu file(s)",
                           (unsigned long)self.fileList.count]];
    [self.tableView reloadData];
}

- (void)switchToDropMode:(id)sender {
    self.reviewModeView.hidden = YES;
    self.dropModeView.hidden = NO;
    [self.window setTitle:@"LUFSpot"];
}

// ---------------------------------------------------------------------------
#pragma mark - File management
// ---------------------------------------------------------------------------

- (void)addFiles:(NSArray *)files {
    if (!files.count) return;

    NSString *py = [self findPython];
    if (![[NSFileManager defaultManager] fileExistsAtPath:py]) {
        [self alertWithTitle:@"LUFSpot \u2014 setup needed"
                      message:@"Python 3 was not found. Please run setup.sh first."];
        return;
    }
    NSString *backend = [self backendScript];
    if (![[NSFileManager defaultManager] fileExistsAtPath:backend]) {
        [self alertWithTitle:@"LUFSpot \u2014 error"
                      message:@"Backend script not found inside the app bundle."];
        return;
    }

    for (NSString *path in files) {
        BOOL isDir = NO;
        [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir];
        if (isDir) {
            [self addFolderContents:path];
        } else {
            [self.fileList addObject:[FileEntry withPath:path]];
        }
    }

    self.dryRunDone = NO;
    self.outputRoot = nil;
    [self.applyBtn setEnabled:NO];
    [self updateStatusForCount];
    [self switchToReviewMode];
}

- (void)addFolderContents:(NSString *)folderPath {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:folderPath];
    NSString *fileName;
    while ((fileName = [enumerator nextObject])) {
        BOOL isDir = NO;
        NSString *fullPath = [folderPath stringByAppendingPathComponent:fileName];
        [fm fileExistsAtPath:fullPath isDirectory:&isDir];
        if (!isDir && [[fileName pathExtension].lowercaseString isEqualToString:@"mp3"]) {
            [self.fileList addObject:[FileEntry withPath:fullPath]];
        }
    }
}

- (void)removeSelected:(id)sender {
    NSIndexSet *selected = [self.tableView selectedRowIndexes];
    if (!selected.count) return;

    [self.fileList removeObjectsAtIndexes:selected];
    [self.tableView reloadData];

    self.dryRunDone = NO;
    self.outputRoot = nil;
    [self.applyBtn setEnabled:NO];

    if (self.fileList.count == 0) {
        [self switchToDropMode:nil];
    } else {
        [self updateStatusForCount];
        [self.window setTitle:[NSString stringWithFormat:@"LUFSpot \u2014 %lu file(s)",
                               (unsigned long)self.fileList.count]];
    }
}

- (void)updateStatusForCount {
    NSUInteger total = self.fileList.count;
    if (self.dryRunDone) {
        // Compute from actual data
        NSUInteger ready = 0, normal = 0, limInc = 0, limDone = 0, skipped = 0, failed = 0;
        for (FileEntry *e in self.fileList) {
            if ([e.status isEqualToString:@"READY"]) ready++;
            else if ([e.status isEqualToString:@"NORMAL"]) normal++;
            else if ([e.status isEqualToString:@"LIMITED_INC"]) limInc++;
            else if ([e.status isEqualToString:@"LIMITED_DONE"]) limDone++;
            else if ([e.status isEqualToString:@"SKIPPED"]) skipped++;
            else failed++;
        }
        self.statusLabel.stringValue = [NSString stringWithFormat:
            @"%lu files: %lu ready, %lu normal, %lu limited (partial), %lu limited (capped), %lu skipped, %lu failed",
            (unsigned long)total, (unsigned long)ready, (unsigned long)normal,
            (unsigned long)limInc, (unsigned long)limDone,
            (unsigned long)skipped, (unsigned long)failed];
    } else {
        self.statusLabel.stringValue = [NSString stringWithFormat:
            @"%lu file(s) ready \u2014 click Dry Run to preview changes",
            (unsigned long)total];
    }
}

- (void)setBusy:(BOOL)busy {
    if (busy) {
        [self.spinner startAnimation:nil];
        [self.dryRunBtn setEnabled:NO];
        [self.applyBtn setEnabled:NO];
        [self.removeBtn setEnabled:NO];
        [self.addMoreBtn setEnabled:NO];
    } else {
        [self.spinner stopAnimation:nil];
        [self.removeBtn setEnabled:YES];
        [self.addMoreBtn setEnabled:YES];
        [self.dryRunBtn setEnabled:YES];
        [self.applyBtn setEnabled:self.dryRunDone];
    }
}

// ---------------------------------------------------------------------------
#pragma mark - NSTableViewDataSource
// ---------------------------------------------------------------------------

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    return self.fileList.count;
}

- (id)tableView:(NSTableView *)tableView objectValueForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.fileList.count) return @"";
    FileEntry *e = self.fileList[row];
    NSString *ident = column.identifier;
    if ([ident isEqualToString:@"name"]) return e.name;
    if ([ident isEqualToString:@"lufs"]) return e.lufs;
    if ([ident isEqualToString:@"truePeak"]) return e.truePeak;
    if ([ident isEqualToString:@"gain"]) return e.gain;
    if ([ident isEqualToString:@"status"]) return e.status;
    return @"";
}

// ---------------------------------------------------------------------------
#pragma mark - Open panels
// ---------------------------------------------------------------------------

- (void)openFiles:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = YES;
    panel.allowedContentTypes = @[[UTType typeWithIdentifier:@"public.mp3"]];
    if ([panel runModal] == NSModalResponseOK) {
        NSMutableArray *paths = [NSMutableArray array];
        for (NSURL *u in panel.URLs) [paths addObject:u.path];
        [self addFiles:paths];
    }
}

- (void)openFolder:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = YES;
    if ([panel runModal] == NSModalResponseOK) {
        NSMutableArray *paths = [NSMutableArray array];
        for (NSURL *u in panel.URLs) [paths addObject:u.path];
        [self addFiles:paths];
    }
}

// ---------------------------------------------------------------------------
#pragma mark - Dry run
// ---------------------------------------------------------------------------

- (void)performDryRun:(id)sender {
    if (!self.fileList.count) return;

    NSString *py = [self findPython];
    NSString *backend = [self backendScript];

    NSMutableArray *args = [NSMutableArray arrayWithObjects:backend, @"--no-notify", @"--dry-run", nil];
    for (FileEntry *e in self.fileList) {
        [args addObject:e.path];
    }

    [self setBusy:YES];
    self.statusLabel.stringValue = @"Analyzing files\u2026";

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:py];
    task.arguments = args;
    task.standardOutput = [NSPipe pipe];
    task.standardError = [NSPipe pipe];

    __weak typeof(self) weakSelf = self;
    task.terminationHandler = ^(NSTask *t) {
        NSData *outData = [[t.standardOutput fileHandleForReading] readDataToEndOfFile];
        NSData *errData = [[t.standardError fileHandleForReading] readDataToEndOfFile];
        NSString *outStr = [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding];
        if (!outStr.length)
            outStr = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding];
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf handleDryRunResult:outStr];
        });
    };

    [task launchAndReturnError:nil];
}

- (void)handleDryRunResult:(NSString *)jsonStr {
    if (!jsonStr.length) {
        [self setBusy:NO];
        [self alertWithTitle:@"LUFSpot \u2014 dry run failed"
                      message:@"No output from backend."];
        return;
    }

    NSError *jsonErr = nil;
    NSData *jsonData = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&jsonErr];
    if (!dict || jsonErr) {
        [self setBusy:NO];
        [self alertWithTitle:@"LUFSpot \u2014 dry run failed"
                      message:[NSString stringWithFormat:@"Could not parse backend output:\n%@",
                               jsonStr]];
        return;
    }

    NSArray *files = dict[@"files"];
    self.outputRoot = dict[@"output_root"];

    // Match results back to fileList by input_path
    NSMutableDictionary *lookup = [NSMutableDictionary dictionary];
    for (NSDictionary *f in files) {
        lookup[f[@"input_path"]] = f;
    }

    for (FileEntry *e in self.fileList) {
        NSDictionary *info = lookup[e.path];
        if (info) {
            e.lufs = info[@"original_lufs"] ?: @"";
            e.truePeak = info[@"original_tp"] ?: @"";
            e.gain = info[@"actual_mp3_gain_db"] ?: @"";
            e.status = info[@"status"] ?: @"";
        }
    }

    self.dryRunDone = YES;
    [self.tableView reloadData];
    [self updateStatusForCount];
    [self setBusy:NO];
}

// ---------------------------------------------------------------------------
#pragma mark - Apply
// ---------------------------------------------------------------------------

- (void)performApply:(id)sender {
    if (!self.fileList.count) return;

    NSString *py = [self findPython];
    NSString *backend = [self backendScript];

    NSMutableArray *args = [NSMutableArray arrayWithObjects:backend, @"--no-notify", nil];
    for (FileEntry *e in self.fileList) {
        [args addObject:e.path];
    }

    [self setBusy:YES];
    self.statusLabel.stringValue = @"Applying changes\u2026";

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:py];
    task.arguments = args;
    task.standardOutput = [NSPipe pipe];
    task.standardError = [NSPipe pipe];

    __weak typeof(self) weakSelf = self;
    task.terminationHandler = ^(NSTask *t) {
        NSData *outData = [[t.standardOutput fileHandleForReading] readDataToEndOfFile];
        NSData *errData = [[t.standardError fileHandleForReading] readDataToEndOfFile];
        NSString *outStr = [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding];
        if (!outStr.length)
            outStr = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding];
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf setBusy:NO];
            [weakSelf showResult:outStr ? outStr : @"(no output)"];
        });
    };

    [task launchAndReturnError:nil];
}

- (void)showResult:(NSString *)outStr {
    NSString *outPath = nil, *repPath = nil;
    for (NSString *line in [outStr componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:@"Output:"]) outPath = [line substringFromIndex:8];
        else if ([line hasPrefix:@"Report:"]) repPath = [line substringFromIndex:8];
    }
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"LUFSpot \u2014 done";
    alert.informativeText = outStr;
    alert.alertStyle = NSAlertStyleInformational;

    NSInteger openAction = -1;
    if (outPath) { [alert addButtonWithTitle:@"Open Output Folder"]; openAction = 1000; }
    else if (repPath) { [alert addButtonWithTitle:@"Open Report"]; openAction = 1001; }
    [alert addButtonWithTitle:@"OK"];

    NSModalResponse resp = [alert runModal];
    if (resp == NSAlertFirstButtonReturn) {
        NSString *target = (openAction == 1000) ? outPath : repPath;
        if (target)
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:target]];
    }

    // Reset to drop mode for next batch
    [self.fileList removeAllObjects];
    self.dryRunDone = NO;
    self.outputRoot = nil;
    [self switchToDropMode:nil];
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

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        AppDelegate *del = [[AppDelegate alloc] init];
        app.delegate = del;
        [app run];
    }
    return 0;
}

#pragma clang diagnostic pop
