//
//  LUFSpot main.m — native macOS drop-target window.
//
//  This is the app's executable. It:
//    * shows a window with a dashed "drop here" zone when opened directly,
//    * accepts file/folder drops both on the app icon (NSApplication openFiles:)
//      and inside the window (custom DropView),
//    * offers "Open Files…" / "Open Folder…" buttons,
//    * runs the bundled Python backend and shows the result.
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
- (void)awakeFromNib {
    [self registerForDraggedTypes:@[NSFilenamesPboardType, NSPasteboardTypeFileURL]];
}
- (BOOL)isOpaque { return NO; }

- (BOOL)hasUsableContent:(NSPasteboard *)pb {
    NSArray *files = [pb propertyListForType:NSFilenamesPboardType];
    for (NSString *f in files) {
        BOOL isDir = NO;
        [[NSFileManager defaultManager] fileExistsAtPath:f isDirectory:&isDir];
        if (isDir) return YES;
        if ([[f pathExtension].lowercaseString isEqualToString:@"mp3"]) return YES;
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
    NSArray *files = [[sender draggingPasteboard] propertyListForType:NSFilenamesPboardType];
    if (files.count) {
        id del = [NSApp delegate];
        if ([del respondsToSelector:@selector(processFiles:)])
            [del performSelector:@selector(processFiles:) withObject:files];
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
    NSString *t2 = @"or use the buttons below  ·  output goes to “Spotify Normalized/”";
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


@interface AppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSMutableArray *pendingFiles;
@end

@implementation AppDelegate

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

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    [self buildMenu];
    [self buildWindow];
    if (self.pendingFiles.count) {
        NSArray *p = [self.pendingFiles copy];
        self.pendingFiles = nil;
        [self processFiles:p];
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
        [self processFiles:filenames];
    } else {
        self.pendingFiles = [NSMutableArray arrayWithArray:filenames];
    }
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app {
    return YES;
}

- (void)buildWindow {
    NSRect r = NSMakeRect(0, 0, 540, 400);
    NSUInteger style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
    self.window = [[NSWindow alloc] initWithContentRect:r
                                              styleMask:style
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"LUFSpot";
    self.window.releasedWhenClosed = NO;
    NSView *content = self.window.contentView;

    DropView *dv = [[DropView alloc] initWithFrame:NSMakeRect(20, 80, 500, 280)];
    dv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [content addSubview:dv];

    NSButton *filesBtn = [NSButton buttonWithTitle:@"Open Files…"
                                           target:self
                                           action:@selector(openFiles:)];
    NSButton *folderBtn = [NSButton buttonWithTitle:@"Open Folder…"
                                            target:self
                                            action:@selector(openFolder:)];
    [filesBtn setFrame:NSMakeRect(110, 28, 160, 32)];
    [folderBtn setFrame:NSMakeRect(290, 28, 160, 32)];
    [content addSubview:filesBtn];
    [content addSubview:folderBtn];

    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)openFiles:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = YES;
    panel.allowedContentTypes = @[[UTType typeWithIdentifier:@"public.mp3"]];
    if ([panel runModal] == NSModalResponseOK) {
        NSMutableArray *paths = [NSMutableArray array];
        for (NSURL *u in panel.URLs) [paths addObject:u.path];
        [self processFiles:paths];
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
        [self processFiles:paths];
    }
}

- (void)processFiles:(NSArray *)files {
    if (!files.count) return;

    NSString *py = [self findPython];
    if (![[NSFileManager defaultManager] fileExistsAtPath:py]) {
        [self alertWithTitle:@"LUFSpot — setup needed"
                      message:@"Python 3 was not found. Please run setup.sh first."];
        return;
    }
    NSString *backend = [self backendScript];
    if (![[NSFileManager defaultManager] fileExistsAtPath:backend]) {
        [self alertWithTitle:@"LUFSpot — error"
                      message:@"Backend script not found inside the app bundle."];
        return;
    }

    NSTask *task = [[NSTask alloc] init];
    task.launchPath = py;
    NSMutableArray *args = [NSMutableArray arrayWithObjects:backend, @"--no-notify", nil];
    [args addObjectsFromArray:files];
    task.arguments = args;
    task.standardOutput = [NSPipe pipe];
    task.standardError = [NSPipe pipe];

    [NSTask launchedTaskWithExecutableURL:[NSURL fileURLWithPath:py]
                                 arguments:args
                                     error:nil
                        terminationHandler:^(NSTask *t) {
        NSData *outData = [[t.standardOutput fileHandleForReading] readDataToEndOfFile];
        NSData *errData = [[t.standardError fileHandleForReading] readDataToEndOfFile];
        NSString *outStr = [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding];
        if (!outStr.length)
            outStr = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showResult:outStr ? outStr : @"(no output)"];
        });
    }];
}

- (void)showResult:(NSString *)outStr {
    NSString *outPath = nil, *repPath = nil;
    for (NSString *line in [outStr componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:@"Output:"]) outPath = [line substringFromIndex:8];
        else if ([line hasPrefix:@"Report:"]) repPath = [line substringFromIndex:8];
    }
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"LUFSpot — done";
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
}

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
