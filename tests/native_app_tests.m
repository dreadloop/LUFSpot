// Run AppDelegate behavior without launching the user's app or sweeping its outputs.
#define main LUFSpotApplicationMain
// Including an implementation makes Clang apply header-only nullability warnings.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#include "../app/main.m"
#pragma clang diagnostic pop
#undef main

static void Check(BOOL condition, NSString *message) {
    if (!condition) {
        fprintf(stderr, "Native regression failed: %s\n", message.UTF8String);
        exit(1);
    }
}

@interface TestTable : LUFSpotTableView
@end
@implementation TestTable
- (NSInteger)rowAtPoint:(NSPoint)point { (void)point; return 0; }
@end

@interface TestDelegate : AppDelegate
@property (nonatomic, strong) NSDictionary *capturedRequest;
@property (nonatomic, assign) NSUInteger launchCount;
@property (nonatomic, assign) NSUInteger widthMeasurements;
@end
@implementation TestDelegate
- (NSString *)findPython { return @"/usr/bin/python3"; }
- (NSString *)workerScript { return [NSString stringWithUTF8String:__FILE__]; }
- (void)launchWorkerWithRequest:(NSDictionary *)request isDryRun:(BOOL)isDryRun {
    self.capturedRequest = request;
    self.activeTaskIsDryRun = isDryRun;
    self.launchCount++;
}
- (CGFloat)statusWidthForText:(NSString *)text {
    self.widthMeasurements++;
    return [super statusWidthForText:text];
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 2) return 2;
        [NSApplication sharedApplication];
        NSString *root = [NSString stringWithUTF8String:argv[1]];
        TestDelegate *app = [TestDelegate new];
        app.fileList = [NSMutableArray array];
        app.pathSet = [NSMutableSet set];
        app.fileIdentitySet = [NSMutableSet set];
        app.defaultOutputDirectory = root;
        app.statusLabel = [NSTextField labelWithString:@""];
        app.applyBtn = [NSButton new];
        app.dryRunBtn = [NSButton new];
        app.openOutputBtn = [NSButton new];
        app.reviewModeView = [[ReviewModeView alloc] initWithFrame:NSZeroRect];
        app.tableView = [[TestTable alloc] initWithFrame:NSMakeRect(0, 0, 800, 400)];
        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:@"status"];
        column.title = @"Status";
        [app.tableView addTableColumn:column];
        __weak TestDelegate *owner = app;
        ((TestTable *)app.tableView).rowMenu = ^NSMenu *(NSEvent *event) {
            return [owner tableView:owner.tableView menuForEvent:event];
        };
        NSString *path = [app canonicalInputPath:[root stringByAppendingPathComponent:@"Library/Artist/Album/track.mp3"]];
        NSString *contentRoot = [app canonicalInputPath:[root stringByAppendingPathComponent:@"Library"]];
        [app addFiles:@[contentRoot, path.stringByDeletingLastPathComponent, path]];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
        while (!app.fileList.count && deadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        Check(app.fileList.count == 1, @"overlapping imports collected one input");
        [app performDryRun:nil];
        Check([app.capturedRequest[@"protocol_version"] isEqual:@3], @"request version");
        Check([app.capturedRequest[@"content_roots"][path] isEqual:contentRoot], [NSString stringWithFormat:@"folder root survived import: expected %@ for %@, got %@", contentRoot, path, app.capturedRequest]);
        NSDictionary *firstRequest = app.capturedRequest;
        [app handleFileDone:@{@"row": @{@"input_path": path, @"status": @"FAILED", @"warnings": @"damaged"}}];
        Check(!app.fileList[0].analyzed, @"failed result is retryable");
        NSUInteger launches = app.launchCount;
        [app setBusy:NO];
        [app performDryRun:nil];
        Check(app.launchCount == launches + 1 && [app.capturedRequest[@"paths"] containsObject:path], @"Analyze retries failure");
        app.fileList[0].analyzed = YES;
        [app setBusy:NO];
        [app performDryRun:nil];
        Check([app.capturedRequest[@"paths"] containsObject:path], @"Analyze revalidates successful input");

        app.activeTask = [NSTask new];
        NSUInteger oldCount = app.fileList.count;
        [app addFiles:@[[root stringByAppendingPathComponent:@"rejected.mp3"]]];
        Check(app.fileList.count == oldCount, @"busy import rejected");
        NSMenuItem *addItem = [[NSMenuItem alloc] initWithTitle:@"Add" action:@selector(addMoreFiles:) keyEquivalent:@""];
        Check(![app validateMenuItem:addItem], @"busy File menu disabled");
        [app setBusy:YES];
        Check(!app.reviewModeView.acceptsImports, @"busy drag disabled");
        NSString *late = [root stringByAppendingPathComponent:@"late.mp3"];
        [app commitImportedPaths:@[late] contentRoots:@{}];
        Check(app.fileList.count == oldCount && app.deferredImports.count == 1, @"late import deferred");
        app.activeTask = nil;
        [app setBusy:NO];
        [app drainDeferredImports];
        Check(app.fileList.count == oldCount + 1 && app.deferredImports.count == 0, @"late import applied after finalization");

        [app setBusy:YES];
        Check(![app validateMenuItem:addItem], @"request preparation disables imports without an NSTask");
        [app commitImportedPaths:@[[root stringByAppendingPathComponent:@"prepared.mp3"]] contentRoots:@{}];
        Check(app.deferredImports.count == 1, @"preparation interval defers imports");
        [app setBusy:NO];
        [app drainDeferredImports];
        app.cleanupInProgress = YES;
        launches = app.launchCount;
        [app performApply:nil];
        Check(app.launchCount == launches, @"startup cleanup blocks Normalize");
        app.cleanupInProgress = NO;
        app.activeTaskIsDryRun = NO;
        NSString *output = [root stringByAppendingPathComponent:@"published.mp3"];
        app.outputRoot = root;
        [app handleFileDone:@{@"row": @{@"input_path": path, @"status": @"NORMALIZED",
            @"output_path": output, @"actual_mp3_gain_db": @"-3.00",
            @"original_lufs": @"-11.00", @"original_tp": @"-0.50",
            @"resulting_lufs": @"-14.01", @"resulting_tp": @"-3.51"}}];
        Check([app.fileList[0].gain isEqual:@"-3.00"] && [app.fileList[0].lufs isEqual:@"-14.01"], @"actual result replaces stale preview");
        [app cancelCompleted];
        Check(!app.openOutputBtn.hidden && [app.fileList[0].outputPath isEqual:output], @"cancel preserves output access");
        NSEvent *event = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:NSMakePoint(1, 1)
            modifierFlags:0 timestamp:0 windowNumber:0 context:nil eventNumber:0 clickCount:1 pressure:1];
        NSMenu *menu = [app.tableView menuForEvent:event];
        Check(menu.numberOfItems == 2, @"real table menu exposes input and published output");
        Check([menu.itemArray[1].representedObject outputPath] == app.fileList[0].outputPath, @"menu uses actual output mapping");
        app.fileList[0].status = @"FAILED";
        Check([app.tableView menuForEvent:event].numberOfItems == 1, @"failed output is not offered");

        // A whole batch must measure one changed string per event, not every row.
        app.fileList = [NSMutableArray array];
        for (NSUInteger i = 0; i < 5000; i++) {
            FileEntry *entry = [FileEntry withPath:[NSString stringWithFormat:@"/fixture/%lu.mp3", (unsigned long)i]];
            [app.fileList addObject:entry];
        }
        [app rebuildPathIndex];
        [app updateFilteredFileList];
        app.widthMeasurements = 0;
        CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        for (FileEntry *entry in app.fileList) {
            [app handleFileDone:@{@"row": @{@"input_path": entry.path, @"status": @"NORMALIZED",
                @"reason": @"attenuate -3.0 dB to approach -14 LUFS"}}];
        }
        double elapsed = CFAbsoluteTimeGetCurrent() - started;
        Check(app.widthMeasurements == 5000, @"status measurements scale linearly");
        app.filterMode = 2;
        [app updateFilteredFileList];
        Check(app.filteredFileList.count == 0, @"Ready filter rebuilt");
        NSData *data = [NSJSONSerialization dataWithJSONObject:@{
            @"request": firstRequest, @"dependency_request": LUFSpotDependencyRequest(), @"large_table_seconds": @(elapsed), @"status_measurements": @5000
        } options:0 error:nil];
        fwrite(data.bytes, 1, data.length, stdout);
        fputc('\n', stdout);
    }
    return 0;
}
