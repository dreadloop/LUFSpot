// Run AppDelegate behavior without launching the user's app or touching its files.
#define main LUFSpotApplicationMain
// Including an implementation makes Clang apply header-only nullability warnings.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#include "../app/main.m"
#pragma clang diagnostic pop
#undef main
#include <objc/runtime.h>
#include <sys/wait.h>

static void Check(BOOL condition, NSString *message) {
    if (!condition) {
        fprintf(stderr, "Native regression failed: %s\n", message.UTF8String);
        exit(1);
    }
}

static NSMenuItem *MenuItemWithAction(NSMenu *menu, SEL action) {
    for (NSMenuItem *item in menu.itemArray) if (item.action == action) return item;
    return nil;
}

static NSRect LayoutRect(NSView *view) {
    // Auto Layout aligns content rectangles. Native control frames can include
    // shadows and other ornamentation whose insets differ between macOS versions.
    return [view alignmentRectForFrame:view.frame];
}

@interface PaddedLayoutView : NSView
@end
@implementation PaddedLayoutView
- (NSEdgeInsets)alignmentRectInsets { return NSEdgeInsetsMake(3, 6, 4, 6); }
@end

static void TestAlignmentGeometry(void) {
    PaddedLayoutView *selected = [PaddedLayoutView new];
    PaddedLayoutView *all = [PaddedLayoutView new];
    NSRect selectedContent = NSMakeRect(20, 60, 100, 28);
    NSRect allContent = NSMakeRect(20, 30, 100, 28);
    selected.frame = [selected frameForAlignmentRect:selectedContent];
    all.frame = [all frameForAlignmentRect:allContent];
    Check(NSIntersectsRect(selected.frame, all.frame),
        @"layout fixture includes overlapping decorative frames");
    Check(NSEqualRects(LayoutRect(selected), selectedContent) &&
        NSEqualRects(LayoutRect(all), allContent) &&
        NSMinY(LayoutRect(selected)) - NSMaxY(LayoutRect(all)) == 2,
        @"layout checks preserve the content gap despite decorative frame overlap");
}

// Model the interval after cancellation but before NSTask observes child exit.
@interface UnreapedTask : NSTask
@property (nonatomic, assign) BOOL terminateCalled;
@end
@implementation UnreapedTask
- (BOOL)isRunning { return YES; }
- (int)processIdentifier { return 0; }
- (void)terminate { self.terminateCalled = YES; }
@end

static void UseRequest(AppDelegate *app, NSString *operation, NSArray<NSString *> *paths) {
    app.worker = [[LUFSpotWorker alloc] initWithRequest:@{@"operation": operation, @"paths": paths}];
    app.worker.delegate = app;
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
@property (nonatomic, assign) NSUInteger importCompletions;
@end
@implementation TestDelegate
- (NSString *)mainWindowFrameAutosaveName { return nil; }
- (NSString *)findPython { return @"/usr/bin/python3"; }
- (NSString *)workerScript { return [NSString stringWithUTF8String:__FILE__]; }
- (void)launchWorkerWithRequest:(NSDictionary *)request {
    self.capturedRequest = request;
    UseRequest(self, request[@"operation"], request[@"paths"]);
    self.launchCount++;
}
- (void)handleFileDone:(NSDictionary *)dict {
    // Tests deliver results directly, so record them as the worker would.
    self.worker.statuses[dict[@"row"][@"input_path"]] = dict[@"row"][@"status"];
    [super handleFileDone:dict];
}
- (void)commitImportedPaths:(NSArray<NSString *> *)paths {
    [super commitImportedPaths:paths];
    self.importCompletions++;
}
- (CGFloat)statusWidthForText:(NSString *)text {
    self.widthMeasurements++;
    return [super statusWidthForText:text];
}
@end

@interface FrameDelegate : TestDelegate
@property (nonatomic, copy) NSString *frameName;
@end
@implementation FrameDelegate
- (NSString *)mainWindowFrameAutosaveName { return self.frameName; }
@end

@interface DelayedLaunchDelegate : AppDelegate
@property (nonatomic, strong) dispatch_semaphore_t lookupStarted;
@property (nonatomic, strong) dispatch_semaphore_t releaseLookup;
@property (nonatomic, assign) NSUInteger resolvedLaunches;
@end
@implementation DelayedLaunchDelegate
- (NSString *)findPython {
    dispatch_semaphore_signal(self.lookupStarted);
    dispatch_semaphore_wait(self.releaseLookup, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC * 2));
    return @"/usr/bin/python3";
}
- (void)launchWorkerWithRequest:(NSDictionary *)request python:(NSString *)py {
    (void)request; (void)py;
    self.resolvedLaunches++;
}
@end

@interface TestNotificationObject : NSObject
@property (nonatomic, strong) id notification;
@property (nonatomic, strong) id request;
@property (nonatomic, strong) id content;
@property (nonatomic, strong) NSDictionary *userInfo;
@property (nonatomic, copy) NSString *actionIdentifier;
@end
@implementation TestNotificationObject
@end

// Only UI presentation and executable discovery are substituted. Streaming, pipe
// draining, termination, cancellation and Normalize use the app's own classes.
@interface StreamDelegate : AppDelegate
@property (nonatomic, copy) NSString *script;
@property (nonatomic, copy) NSString *presentedError;
@property (nonatomic, copy) NSString *presentedResult;
@property (nonatomic, assign) BOOL didCancel;
@property (nonatomic, strong) UNNotificationContent *completionNotice;
@end
@implementation StreamDelegate
- (NSString *)findPython { return @"/bin/sh"; }
- (NSString *)workerScript { return self.script; }
- (void)alertWithTitle:(NSString *)title message:(NSString *)message style:(NSAlertStyle)style {
    (void)title;
    (void)style;
    self.presentedError = message;
}
- (void)showResult:(NSString *)message {
    self.presentedResult = message;
    self.completionNotice = [self completionNotificationContent:message];
    [super showResult:message];
}
- (void)handleDryRunResult {
    self.completionNotice = [self analysisCompletionNotificationContent];
    [super handleDryRunResult];
}
- (void)cancelCompleted {
    self.didCancel = YES;
    [super cancelCompleted];
}
@end

@interface FinalizationWorker : LUFSpotWorker
@property (nonatomic, assign) NSUInteger finalizations;
@end
@implementation FinalizationWorker
- (void)finish { self.finalizations++; }
@end

static NSData *EventData(NSDictionary *fields) {
    NSMutableDictionary *event = [@{@"protocol_version": @5, @"operation": @"normalize"} mutableCopy];
    if ([fields[@"type"] isEqual:@"file_done"]) {
        event[@"current"] = @1;
        event[@"total"] = @1;
    }
    [event addEntriesFromDictionary:fields];
    if ([event[@"row"] isKindOfClass:NSDictionary.class] && !event[@"row"][@"can_restore"]) {
        NSMutableDictionary *row = [event[@"row"] mutableCopy];
        row[@"can_restore"] = @NO;
        event[@"row"] = row;
    }
    NSMutableData *data = [[NSJSONSerialization dataWithJSONObject:event options:0 error:nil] mutableCopy];
    [data appendData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
    return data;
}

static StreamDelegate *StreamApp(void) {
    StreamDelegate *app = [StreamDelegate new];
    app.fileList = [NSMutableArray array];
    app.statusLabel = [NSTextField labelWithString:@""];
    app.showNotifications = NO;
    return app;
}

static StreamDelegate *ParserApp(NSString *operation, NSArray<NSString *> *paths) {
    StreamDelegate *app = StreamApp();
    UseRequest(app, operation, paths);
    return app;
}

static LUFSpotWorker *WaitForWorker(StreamDelegate *app) {
    LUFSpotWorker *worker = app.worker;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8];
    while (app.operationInProgress && deadline.timeIntervalSinceNow > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        // Normalize finds Python before it creates the worker.
        if (!worker) worker = app.worker;
    }
    if (app.operationInProgress || app.worker) {
        fprintf(stderr, "Worker state: busy=%d running=%d terminated=%d stdoutEOF=%d stderrEOF=%d error=%s\n",
            app.operationInProgress, worker.running, worker.processTerminated, worker.stdoutEOF, worker.stderrEOF,
            worker.protocolError.UTF8String ?: "none");
    }
    Check(!app.operationInProgress && !app.worker, @"stream worker finalized before deadline");
    Check(worker.processTerminated && worker.stdoutEOF && worker.stderrEOF, @"finalization waits for process and both pipe EOFs");
    return worker;
}

static void TestStreams(NSString *root) {
    for (NSUInteger state = 0; state < 8; state++) {
        FinalizationWorker *gate = [[FinalizationWorker alloc] initWithRequest:@{}];
        gate.processTerminated = (state & 1) != 0;
        gate.stdoutEOF = (state & 2) != 0;
        gate.stderrEOF = (state & 4) != 0;
        [gate finishIfReady];
        Check(gate.finalizations == (state == 7 ? 1U : 0U), @"each finalization prerequisite is required");
        [gate finishIfReady];
        Check(gate.finalizations <= 1, @"finalization runs exactly once");
    }
    NSDictionary *result = @{@"type": @"result", @"summary": @"1 file processed"};
    NSData *data = EventData(result);
    StreamDelegate *parser = ParserApp(@"normalize", @[]);
    [parser.worker.outputBuffer appendData:[data subdataWithRange:NSMakeRange(0, data.length - 1)]];
    [parser.worker processBufferedOutput];
    Check(!parser.worker.terminalEventReceived, @"partial event waits for newline");
    [parser.worker.outputBuffer appendData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
    [parser.worker processBufferedOutput];
    Check(parser.worker.terminalEventReceived && !parser.worker.protocolError, @"complete event accepted");
    Check([parser.worker.summary isEqual:@"1 file processed"], @"result summary retained");
    for (NSDictionary *extra in @[@{@"type": @"result"}, @{@"type": @"progress"}, @{@"type": @"fatal_error"}]) {
        StreamDelegate *duplicate = ParserApp(@"normalize", @[]);
        [duplicate.worker.outputBuffer appendData:data];
        [duplicate.worker.outputBuffer appendData:EventData(extra)];
        [duplicate.worker processBufferedOutput];
        Check(duplicate.worker.protocolError.length > 0, @"events after terminal are rejected");
    }
    for (id badType in @[NSNull.null, @7, @{}]) {
        StreamDelegate *bad = ParserApp(@"normalize", @[]);
        [bad.worker.outputBuffer appendData:EventData(@{@"type": badType})];
        [bad.worker processBufferedOutput];
        Check(bad.worker.protocolError.length > 0, @"non-string type fails without throwing");
    }
    for (NSDictionary *fields in @[
        @{@"type": @"result", @"protocol_version": @2},
        @{@"type": @"result", @"operation": @"analyze"},
        @{@"type": @"file_done", @"row": @{@"input_path": @"relative.mp3"}}
    ]) {
        StreamDelegate *bad = ParserApp(@"normalize", @[]);
        [bad.worker.outputBuffer appendData:EventData(fields)];
        [bad.worker processBufferedOutput];
        Check(bad.worker.protocolError.length > 0, @"invalid protocol envelope or file mapping rejected");
    }
    NSString *inside = [root stringByAppendingPathComponent:@"inside.mp3"];
    NSString *outside = [root stringByAppendingPathComponent:@"outside.mp3"];
    for (NSString *key in @[@"status", @"original_lufs", @"warnings", @"can_restore",
                           @"ideal_gain_db", @"peak_limited_max_gain_db", @"target_lufs"]) {
        StreamDelegate *bad = ParserApp(@"normalize", @[inside]);
        [bad.fileList addObject:[FileEntry withPath:inside]];
        [bad rebuildPathIndex];
        NSMutableDictionary *row = [@{@"input_path": inside, @"status": @"FAILED"} mutableCopy];
        row[key] = NSNull.null;
        [bad.worker.outputBuffer appendData:EventData(@{@"type": @"file_done", @"row": row})];
        [bad.worker processBufferedOutput];
        Check(bad.worker.protocolError.length && !bad.worker.statuses.count,
            @"invalid row fields fail before entering UI state");
    }
    for (NSDictionary *invalid in @[
        @{@"operation": @"analyze", @"row": @{@"status": @"NORMALIZED"}},
        @{@"operation": @"normalize", @"row": @{@"status": @"READY"}},
        @{@"operation": @"normalize", @"row": @{@"status": @"RESTORED"}},
        @{@"operation": @"restore", @"row": @{@"status": @"NORMALIZED"}},
        @{@"operation": @"restore", @"row": @{@"status": @"RESTORED", @"can_restore": @"yes"}},
        @{@"operation": @"restore", @"row": @{@"status": @"RESTORED", @"can_restore": @1}}
    ]) {
        StreamDelegate *bad = ParserApp(invalid[@"operation"], @[inside]);
        [bad.fileList addObject:[FileEntry withPath:inside]];
        [bad rebuildPathIndex];
        NSMutableDictionary *row = [invalid[@"row"] mutableCopy];
        row[@"input_path"] = inside;
        [bad.worker.outputBuffer appendData:EventData(@{@"type": @"file_done",
            @"operation": bad.worker.operation, @"row": row})];
        [bad.worker processBufferedOutput];
        Check(bad.worker.protocolError.length && !bad.worker.statuses.count,
            @"wrong-phase statuses and invalid restore availability fail before entering UI state");
    }
    for (NSDictionary *invalid in @[@{@"current": @"1"}, @{@"total": @0},
                                   @{@"current": @2}, @{@"status": NSNull.null}, @{@"status": @"done"}, @{@"file": @7}]) {
        StreamDelegate *bad = ParserApp(@"normalize", @[inside]);
        NSMutableDictionary *progress = [@{@"type": @"progress", @"path": inside,
            @"current": @1, @"total": @1, @"status": @"processing"} mutableCopy];
        [progress addEntriesFromDictionary:invalid];
        [bad.worker.outputBuffer appendData:EventData(progress)];
        [bad.worker processBufferedOutput];
        Check(bad.worker.protocolError.length, @"malformed progress cannot crash or misreport completion");
    }
    for (NSDictionary *invalid in @[@{@"current": NSNull.null}, @{@"total": NSNull.null},
                                   @{@"current": @YES}, @{@"total": @0}, @{@"current": @2},
                                   @{@"current": @1.5}, @{@"total": @"1"}, @{@"total": @1e100}]) {
        StreamDelegate *bad = ParserApp(@"normalize", @[inside]);
        NSMutableDictionary *event = [@{@"type": @"file_done", @"current": @1, @"total": @1,
            @"row": @{@"input_path": inside, @"status": @"FAILED"}} mutableCopy];
        [event addEntriesFromDictionary:invalid];
        [bad.worker.outputBuffer appendData:EventData(event)];
        [bad.worker processBufferedOutput];
        Check(bad.worker.protocolError.length && !bad.worker.statuses.count,
            @"invalid completion counters fail before changing UI state");
    }
    for (NSString *operation in @[@"analyze", @"normalize", @"restore"]) {
        for (NSString *type in @[@"progress", @"file_done"]) {
            StreamDelegate *scoped = ParserApp(operation, @[inside]);
            FileEntry *entry = [FileEntry withPath:outside];
            entry.status = @"READY";
            [scoped.fileList addObject:entry];
            [scoped rebuildPathIndex];
            NSDictionary *fields = [type isEqual:@"progress"] ?
                @{@"type": type, @"path": outside, @"current": @1, @"total": @1, @"status": @"processing"} :
                @{@"type": type, @"row": @{@"input_path": outside, @"status": @"FAILED"}};
            NSMutableDictionary *scopedFields = [fields mutableCopy];
            scopedFields[@"operation"] = operation;
            [scoped.worker.outputBuffer appendData:EventData(scopedFields)];
            [scoped.worker processBufferedOutput];
            Check(scoped.worker.protocolError.length && [entry.status isEqual:@"READY"],
                @"out-of-request progress and results fail before changing another row");
        }
    }
    StreamDelegate *missingResult = ParserApp(@"normalize", @[inside]);
    [missingResult.worker.outputBuffer appendData:data];
    [missingResult.worker processBufferedOutput];
    Check(!missingResult.worker.protocolError.length && missingResult.worker.terminalEventReceived &&
        [missingResult.worker.unprocessedPaths isEqual:[NSSet setWithObject:inside]],
        @"a valid terminal reports collection omissions without a protocol error");
    StreamDelegate *duplicateFile = ParserApp(@"normalize", @[inside]);
    NSData *fileDone = EventData(@{@"type": @"file_done", @"row": @{@"input_path": inside, @"status": @"FAILED"}});
    [duplicateFile.worker.outputBuffer appendData:fileDone];
    [duplicateFile.worker.outputBuffer appendData:fileDone];
    [duplicateFile.worker processBufferedOutput];
    Check(duplicateFile.worker.protocolError.length && duplicateFile.worker.statuses.count == 1,
        @"duplicate completion cannot count twice");

    StreamDelegate *malformed = ParserApp(@"normalize", @[]);
    [malformed.worker.outputBuffer appendData:[@"{bad json}\n" dataUsingEncoding:NSUTF8StringEncoding]];
    [malformed.worker processBufferedOutput];
    Check(malformed.worker.protocolError.length > 0, @"malformed JSON rejected");
    StreamDelegate *nullable = ParserApp(@"normalize", @[]);
    [nullable.worker.outputBuffer appendData:EventData(@{@"type": @"result", @"summary": NSNull.null})];
    [nullable.worker processBufferedOutput];
    Check(!nullable.worker.summary, @"a non-string summary never reaches a string property");
    StreamDelegate *invalid = ParserApp(@"normalize", @[]);
    const unsigned char invalidBytes[] = {0xff, '\n'};
    [invalid.worker.outputBuffer appendBytes:invalidBytes length:sizeof(invalidBytes)];
    [invalid.worker processBufferedOutput];
    Check([invalid.worker.protocolError containsString:@"UTF-8"], @"invalid UTF-8 fails closed");

    NSString *script = [root stringByAppendingPathComponent:@"stream-worker.sh"];
    StreamDelegate *launchFailure = StreamApp();
    launchFailure.script = script;
    [launchFailure setBusy:YES];
    [launchFailure launchWorkerWithRequest:@{@"operation": @"normalize"}
        python:[root stringByAppendingPathComponent:@"missing-python"]];
    NSDate *launchDeadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (launchFailure.operationInProgress && launchDeadline.timeIntervalSinceNow > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    Check(launchFailure.presentedError.length && !launchFailure.operationInProgress &&
        !launchFailure.worker,
        @"launch failure closes the request pipe and releases operation state without throwing");
    for (NSString *error in @[@"", @"fixture failure"]) {
        NSString *event = [[NSString alloc] initWithData:EventData(@{@"type": @"fatal_error", @"error": error}) encoding:NSUTF8StringEncoding];
        [[NSString stringWithFormat:@"cat >/dev/null\ncat <<'EVENT'\n%@EVENT\nexit 1\n", event]
            writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
        StreamDelegate *fatal = StreamApp();
        fatal.script = script;
        [fatal setBusy:YES];
        [fatal launchWorkerWithRequest:@{@"operation": @"normalize"} python:@"/bin/sh"];
        WaitForWorker(fatal);
        Check(fatal.presentedError.length && !fatal.presentedResult, @"even an empty fatal message cannot report success");
    }
    NSString *invalidCompletion = [[NSString alloc] initWithData:EventData(@{
        @"operation": @"analyze", @"type": @"result"}) encoding:NSUTF8StringEncoding];
    [[NSString stringWithFormat:@"cat >/dev/null\ncat <<'EVENT'\n%@EVENT\nexit 3\n", invalidCompletion]
        writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
    StreamDelegate *badExit = StreamApp();
    badExit.script = script;
    [badExit setBusy:YES];
    [badExit launchWorkerWithRequest:@{@"operation": @"analyze"} python:@"/bin/sh"];
    WaitForWorker(badExit);
    Check(badExit.presentedError.length && !badExit.completionNotice,
        @"analysis completion waits for a consistent process exit");
    for (NSString *type in @[@"result", @"fatal_error"]) {
        for (NSNumber *exitCode in @[@0, @1, @2, @3]) {
            NSDictionary *fields = [type isEqual:@"result"] ? result : @{@"type": type, @"error": @"fixture failure"};
            NSString *event = [[NSString alloc] initWithData:EventData(fields) encoding:NSUTF8StringEncoding];
            NSString *body = [NSString stringWithFormat:@"cat >/dev/null\ncat <<'EVENT'\n%@EVENT\nprintf 'diagnostic' >&2\nexit %@\n", event, exitCode];
            Check([body writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil], @"write worker fixture");
            StreamDelegate *app = StreamApp();
            app.script = script;
            [app setBusy:YES];
            [app launchWorkerWithRequest:@{@"operation": @"normalize"} python:@"/bin/sh"];
            WaitForWorker(app);
            BOOL success = [type isEqual:@"result"] && (exitCode.intValue == 0 || exitCode.intValue == 2);
            Check((app.presentedResult != nil) == success, @"result and exit status must agree");
            Check((app.presentedError != nil) == !success, @"failure is surfaced");
            if ([type isEqual:@"fatal_error"])
                Check([app.presentedError containsString:@"fixture failure"], @"fatal diagnostic retained");
        }
    }
    for (NSString *body in @[@"cat >/dev/null\n", @"cat >/dev/null\nprintf '{'\n"]) {
        [body writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
        StreamDelegate *app = StreamApp();
        app.script = script;
        [app setBusy:YES];
        [app launchWorkerWithRequest:@{@"operation": @"normalize"} python:@"/bin/sh"];
        WaitForWorker(app);
        Check(app.presentedError.length > 0 && !app.presentedResult, @"missing or incomplete terminal cannot succeed");
    }
    // A failure partway through must keep finished rows and invalidate unfinished ones.
    for (NSString *ending in @[@"exit 1\n", @"kill -KILL $$\n"]) {
        for (NSNumber *replaced in @[@NO, @YES]) {
            StreamDelegate *partial = StreamApp();
            partial.script = script;
            NSString *input = [root stringByAppendingPathComponent:@"source.mp3"];
            [partial.fileList addObject:[FileEntry withPath:input]];
            NSString *unfinished = [root stringByAppendingPathComponent:@"unfinished.mp3"];
            NSString *untouched = [root stringByAppendingPathComponent:@"untouched.mp3"];
            for (NSString *path in @[unfinished, untouched]) {
                FileEntry *entry = [FileEntry withPath:path];
                entry.status = @"READY";
                entry.analyzed = YES;
                [partial.fileList addObject:entry];
            }
            partial.dryRunDone = YES;
            [partial rebuildPathIndex];
            NSDictionary *row = @{@"input_path": input,
                @"status": replaced.boolValue ? @"NORMALIZED" : @"FAILED"};
            NSString *done = [[NSString alloc] initWithData:EventData(@{@"type": @"file_done", @"row": row}) encoding:NSUTF8StringEncoding];
            NSString *fatal = [ending hasPrefix:@"exit"] ? [[NSString alloc] initWithData:
                EventData(@{@"type": @"fatal_error", @"error": @"worker fixture failure"}) encoding:NSUTF8StringEncoding] : @"";
            [[NSString stringWithFormat:@"cat >/dev/null\ncat <<'EVENT'\n%@%@EVENT\n%@", done, fatal, ending]
                writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
            [partial setBusy:YES];
            [partial launchWorkerWithRequest:@{@"operation": @"normalize", @"paths": @[input, unfinished]} python:@"/bin/sh"];
            WaitForWorker(partial);
            Check(partial.presentedError.length > 0 && !partial.presentedResult, @"partial failure remains an error");
            Check(!partial.fileList[1].status.length && !partial.fileList[1].analyzed &&
                [partial.fileList[2].status isEqual:@"READY"] && partial.dryRunDone &&
                [[partial readyInputPathsSelectedOnly:NO] isEqual:@[untouched]],
                @"fatal and crashed workers invalidate only unfinished requested rows");
            Check([partial.fileList[0].status isEqual:row[@"status"]], @"a finished row keeps its result after a later failure");
        }
    }
    for (NSString *ending in @[@"exit 1\n", @"kill -KILL $$\n"]) {
        StreamDelegate *partial = StreamApp();
        partial.script = script;
        NSString *input = [root stringByAppendingPathComponent:@"measured.mp3"];
        NSString *unfinished = [root stringByAppendingPathComponent:@"unfinished-analysis.mp3"];
        NSString *untouched = [root stringByAppendingPathComponent:@"untouched-analysis.mp3"];
        for (NSString *path in @[input, unfinished, untouched]) {
            FileEntry *entry = [FileEntry withPath:path];
            entry.status = @"READY";
            entry.analyzed = YES;
            [partial.fileList addObject:entry];
        }
        partial.dryRunDone = YES;
        partial.analysisCache = [@{@"version": @1, @"entries": [@{input: @{}, unfinished: @{}, untouched: @{}} mutableCopy]} mutableCopy];
        [partial rebuildPathIndex];
        NSString *done = [[NSString alloc] initWithData:EventData(@{@"operation": @"analyze", @"type": @"file_done",
            @"row": @{@"input_path": input, @"status": @"CAP_READY"}, @"analysis_cache_entry": @{}}) encoding:NSUTF8StringEncoding];
        NSString *fatal = [ending hasPrefix:@"exit"] ? [[NSString alloc] initWithData:EventData(
            @{@"operation": @"analyze", @"type": @"fatal_error", @"error": @"analysis fixture failure"}) encoding:NSUTF8StringEncoding] : @"";
        [[NSString stringWithFormat:@"cat >/dev/null\ncat <<'EVENT'\n%@%@EVENT\n%@", done, fatal, ending]
            writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [partial setBusy:YES];
        [partial launchWorkerWithRequest:@{@"operation": @"analyze", @"paths": @[input, unfinished]} python:@"/bin/sh"];
        WaitForWorker(partial);
        Check(partial.presentedError.length > 0 && [partial.fileList[0].status isEqual:@"CAP_READY"] &&
            !partial.fileList[1].status.length && !partial.fileList[1].analyzed &&
            [partial.fileList[2].status isEqual:@"READY"] && partial.dryRunDone &&
            [partial.analysisCache[@"entries"] allKeys].count == 3 &&
            [[partial readyInputPathsSelectedOnly:NO] isEqual:@[input, untouched]],
            @"analysis fatal errors and crashes keep completed previews while invalidating unfinished inputs");
    }
    StreamDelegate *incoming = StreamApp();
    [incoming setBusy:YES];
    NSString *importPath = [root stringByAppendingPathComponent:@"Library/Artist/Album/track.mp3"];
    [incoming addFiles:@[importPath]];
    Check(incoming.pendingFiles.count == 1 && !incoming.fileList.count,
        @"app-icon imports are retained during an operation");
    [incoming setBusy:NO];
    [incoming drainDeferredImports];
    NSDate *importDeadline = [NSDate dateWithTimeIntervalSinceNow:2];
    while (!incoming.fileList.count && importDeadline.timeIntervalSinceNow > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    Check(incoming.fileList.count == 1 && !incoming.pendingFiles.count,
        @"queued app-icon imports are processed after the operation");

    NSString *input = [root stringByAppendingPathComponent:@"source.mp3"];
    NSString *done = [[NSString alloc] initWithData:EventData(@{@"type": @"file_done",
        @"row": @{@"input_path": input, @"status": @"NORMALIZED"}}) encoding:NSUTF8StringEncoding];
    NSString *event = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    [[NSString stringWithFormat:@"cat >/dev/null\ncat <<'EVENT'\n%@%@EVENT\n", done, event]
        writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
    StreamDelegate *apply = StreamApp();
    apply.script = script;
    [apply.fileList addObject:[FileEntry withPath:[root stringByAppendingPathComponent:@"source.mp3"]]];
    apply.fileList[0].status = @"READY";
    [apply rebuildPathIndex];
    apply.dryRunDone = YES;
    [apply performApply:nil];
    WaitForWorker(apply);
    Check(apply.applyDone && [apply.fileList[0].status isEqual:@"NORMALIZED"] && !apply.presentedError,
        @"Normalize happy path records the returned result");

    [@"cat >/dev/null\nexec sleep 30\n" writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
    StreamDelegate *cancel = StreamApp();
    cancel.script = script;
    [cancel setBusy:YES];
    [cancel launchWorkerWithRequest:@{@"operation": @"normalize"} python:@"/bin/sh"];
    NSTask *task = cancel.worker.task;
    [cancel cancelTask:nil];
    WaitForWorker(cancel);
    Check(cancel.didCancel && !cancel.presentedResult && !cancel.presentedError && !task.running,
        @"running worker cancellation is finalized without success or error");

    NSString *readyPath = [root stringByAppendingPathComponent:@"ignoring-term-ready"];
    [[NSString stringWithFormat:@"trap '' TERM\ncat >/dev/null\nprintf ready > '%@'\nwhile :; do sleep 0.1; done\n", readyPath]
        writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
    StreamDelegate *stubborn = StreamApp();
    stubborn.script = script;
    [stubborn setBusy:YES];
    [stubborn launchWorkerWithRequest:@{@"operation": @"normalize"} python:@"/bin/sh"];
    NSDate *readyDeadline = [NSDate dateWithTimeIntervalSinceNow:2];
    while (![[NSFileManager defaultManager] fileExistsAtPath:readyPath] && readyDeadline.timeIntervalSinceNow > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    Check([[NSFileManager defaultManager] fileExistsAtPath:readyPath], @"stubborn worker installed its signal handler");
    NSTask *stubbornTask = stubborn.worker.task;
    [stubborn cancelTask:nil];
    WaitForWorker(stubborn);
    Check(stubborn.didCancel && !stubborn.presentedError && !stubbornTask.running &&
        stubbornTask.terminationStatus == SIGKILL, @"Cancel escalates an unresponsive worker without reporting a crash");

    NSString *orphanPID = [root stringByAppendingPathComponent:@"orphan.pid"];
    [[NSString stringWithFormat:@"cat >/dev/null\nsleep 30 &\nprintf '%%s' $! > '%@'\nprintf '%%s' '%@'\nexit 0\n", orphanPID, event]
        writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
    StreamDelegate *orphan = StreamApp();
    orphan.script = script;
    [orphan setBusy:YES];
    [orphan launchWorkerWithRequest:@{@"operation": @"normalize"} python:@"/bin/sh"];
    WaitForWorker(orphan);
    Check([orphan.presentedError containsString:@"pipes did not close"], @"inherited pipes cannot hang finalization");
    NSString *pidText = [NSString stringWithContentsOfFile:orphanPID encoding:NSUTF8StringEncoding error:nil];
    if (pidText.intValue > 0) kill(pidText.intValue, SIGKILL);

    // A worker that has not started reading must not block the main thread on
    // a request larger than the pipe buffer. Cancellation must still run.
    [@"exec /bin/sleep 10\n" writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
    StreamDelegate *blocked = StreamApp();
    blocked.script = script;
    [blocked setBusy:YES];
    NSString *padding = [@"x" stringByPaddingToLength:1024 * 1024 withString:@"x" startingAtIndex:0];
    [blocked launchWorkerWithRequest:@{@"operation": @"normalize", @"padding": padding} python:@"/bin/sh"];
    Check(blocked.worker.running, @"launch returns while the worker is alive and not reading its full stdin pipe");
    [blocked cancelTask:nil];
    WaitForWorker(blocked);
    Check(blocked.didCancel && !blocked.presentedResult && !blocked.presentedError,
        @"cancellation interrupts a worker before it reads its request without a pipe error alert");

    StreamDelegate *race = ParserApp(@"normalize", @[]);
    UnreapedTask *unreaped = [UnreapedTask new];
    race.worker.task = unreaped;
    [race cancelTask:nil];
    [race.worker handleRequestWriteError:@"broken pipe"];
    Check(unreaped.terminateCalled && race.worker.running && !race.worker.protocolError,
        @"cancel intent suppresses a write error even before NSTask reaps the child");
    UseRequest(race, @"normalize", @[]);
    unreaped.terminateCalled = NO;
    race.worker.task = unreaped;
    [race.worker handleRequestWriteError:@"broken pipe"];
    Check([race.worker.protocolError isEqual:@"broken pipe"] && unreaped.terminateCalled,
        @"a current uncancelled request write failure still terminates and reports its worker");
}

static void SaveWindowImage(TestDelegate *app, NSString *path) {
    // PNGs are manual-review artifacts. Automated checks below assert geometry
    // and control behavior; successful image encoding is not a visual assertion.
    // Let AppKit finish a pending resize before reading the content bounds.
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
        beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    [app.window.contentView layoutSubtreeIfNeeded];
    NSView *view = app.window.contentView;
    // The window normally supplies this background, outside cacheDisplay's view
    // snapshot. Include it so text and buttons are visible in the saved PNG.
    view.wantsLayer = YES;
    [view.effectiveAppearance performAsCurrentDrawingAppearance:^{
        view.layer.backgroundColor = NSColor.windowBackgroundColor.CGColor;
    }];
    NSBitmapImageRep *image = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:image];
    Check([[image representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
        writeToFile:path atomically:YES], @"save rendered target layout");
}

static void ClickWindow(NSWindow *window, NSPoint point) {
    // Supply a complete click so native controls can finish their mouse tracking.
    NSEvent *up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp location:point
        modifierFlags:0 timestamp:0 windowNumber:window.windowNumber context:nil
        eventNumber:1 clickCount:1 pressure:0];
    [NSApp postEvent:up atStart:YES];
    NSEvent *down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:point
        modifierFlags:0 timestamp:0 windowNumber:window.windowNumber context:nil
        eventNumber:0 clickCount:1 pressure:1];
    [window sendEvent:down];
}

static void TestOmittedRequests(NSString *root) {
    NSString *script = [root stringByAppendingPathComponent:@"omitted-worker.sh"];
    NSString *first = [root stringByAppendingPathComponent:@"omitted-first.mp3"];
    NSString *missing = [root stringByAppendingPathComponent:@"omitted-second.mp3"];
    NSString *untouched = [root stringByAppendingPathComponent:@"omitted-untouched.mp3"];
    for (NSString *operation in @[@"analyze", @"normalize"]) {
        for (NSNumber *mixed in @[@NO, @YES]) {
            BOOL analyze = [operation isEqual:@"analyze"];
            StreamDelegate *app = StreamApp();
            app.script = script;
            app.dryRunDone = YES;
            for (NSString *path in @[first, missing, untouched]) {
                FileEntry *entry = [FileEntry withPath:path];
                entry.status = @"READY";
                entry.analyzed = YES;
                [app.fileList addObject:entry];
            }
            [app rebuildPathIndex];
            NSArray *paths = mixed.boolValue ? @[first, missing] : @[missing];
            NSDictionary *row = @{@"input_path": first, @"status": analyze ? @"READY" : @"NORMALIZED"};
            NSString *done = mixed.boolValue ? [[NSString alloc] initWithData:EventData(
                @{@"operation": operation, @"type": @"file_done", @"row": row, @"current": @1, @"total": @1})
                encoding:NSUTF8StringEncoding] : @"";
            NSString *terminal = [[NSString alloc] initWithData:EventData(@{@"operation": operation,
                @"type": @"result", @"summary": @"fixture completed"})
                encoding:NSUTF8StringEncoding];
            [[NSString stringWithFormat:@"cat >/dev/null\ncat <<'EVENT'\n%@%@EVENT\n", done, terminal]
                writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
            [app setBusy:YES];
            [app launchWorkerWithRequest:@{@"operation": operation, @"paths": paths} python:@"/bin/sh"];
            LUFSpotWorker *worker = WaitForWorker(app);
            Check(!app.presentedError && worker.terminalEventReceived && !app.fileList[1].status.length &&
                !app.fileList[1].analyzed && [app.fileList[1].reason containsString:@"before retrying"] &&
                [app.fileList[2].status isEqual:@"READY"],
                @"all-excluded and mixed batches finish without a backend error and keep only processed rows eligible");
            Check([app.statusLabel.stringValue containsString:@"1 file was not processed"] &&
                [app.statusLabel.toolTip isEqual:app.statusLabel.stringValue],
                @"completion exposes omitted inputs and the full summary");
            if (analyze) {
                Check([app.completionNotice.body containsString:@"1 unprocessed"], @"Analyze counts omitted requests");
            } else {
                Check(app.presentedResult.length && [app.completionNotice.title containsString:@"not processed"],
                    @"Normalize names omitted requests");
            }
        }
    }
}

static NSString *ShownStatus(AppDelegate *app, NSUInteger row) {
    return [app tableView:app.tableView
        objectValueForTableColumn:[app.tableView tableColumnWithIdentifier:@"status"] row:(NSInteger)row];
}

static NSData *StartData(NSString *operation, id path) {
    return EventData(@{@"type": @"file_start", @"operation": operation, @"path": path});
}

static StreamDelegate *ProcessingApp(NSString *operation, NSArray<NSString *> *paths) {
    StreamDelegate *app = StreamApp();
    [app buildWindow];
    UseRequest(app, operation, paths);
    for (NSString *path in paths) {
        FileEntry *entry = [FileEntry withPath:path];
        entry.status = @"READY";
        entry.analyzed = YES;
        entry.lufs = @"-20.00";
        entry.truePeak = @"-6.00";
        entry.gain = @"+6.02";
        entry.reason = @"Earlier reason.";
        [app.fileList addObject:entry];
    }
    app.dryRunDone = YES;
    [app rebuildPathIndex];
    [app updateFilteredFileList];
    return app;
}

static void TestProcessingRows(NSString *root) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSString *name in @[@"one.mp3", @"two.mp3", @"three.mp3", @"four.mp3"])
        [paths addObject:[root stringByAppendingPathComponent:name]];
    NSString *waiting = @"Ready — Earlier reason.";
    for (NSString *operation in @[@"analyze", @"normalize", @"restore"]) {
        BOOL analyze = [operation isEqual:@"analyze"], restore = [operation isEqual:@"restore"];
        StreamDelegate *app = ProcessingApp(operation, paths);
        app.filterMode = 2;
        [app updateFilteredFileList];
        [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:1] byExtendingSelection:NO];
        NSArray *order = [app.filteredFileList copy];
        for (NSUInteger i = 0; i < 2; i++) [app.worker.outputBuffer appendData:StartData(operation, paths[i])];
        [app.worker processBufferedOutput];
        Check(!app.worker.protocolError && [ShownStatus(app, 0) isEqual:@"Processing"] &&
            [ShownStatus(app, 1) isEqual:@"Processing"] && [ShownStatus(app, 2) isEqual:waiting],
            @"every started row shows Processing and waiting rows keep their appearance");
        NSTableColumn *status = [app.tableView tableColumnWithIdentifier:@"status"];
        NSCell *cell = [status.dataCell copy];
        cell.stringValue = ShownStatus(app, 0);
        [app tableView:app.tableView willDisplayCell:cell forTableColumn:status row:0];
        NSRect rect = NSZeroRect;
        Check([cell.representedObject isEqual:@[@"processing", @"Processing", @""]] &&
            [cell.accessibilityLabel isEqual:@"Status, Processing"] &&
            [[app tableView:app.tableView toolTipForCell:cell rect:&rect tableColumn:status row:0
                mouseLocation:NSZeroPoint] isEqual:@"Processing"],
            @"the drawn, spoken and tooltip status agree without an earlier reason");
        FileEntry *entry = app.fileList[0];
        Check([entry.lufs isEqual:@"-20.00"] && [entry.truePeak isEqual:@"-6.00"] && [entry.gain isEqual:@"+6.02"],
            @"a started row keeps its measurements and planned gain");
        Check(app.progressBar.doubleValue == 0 && !app.statusLabel.stringValue.length,
            @"a start does not count as finished work");
        [app updateFilteredFileList];
        Check([app.filteredFileList isEqual:order] &&
            [app.tableView.selectedRowIndexes isEqual:[NSIndexSet indexSetWithIndex:1]],
            @"started rows stay in the Ready filter with their order and selection");

        [app.worker.outputBuffer appendData:EventData(@{@"type": @"file_done", @"operation": operation,
            @"current": @1, @"total": @4, @"row": @{@"input_path": paths[0],
                @"status": analyze ? @"CAP_READY" : restore ? @"RESTORED" : @"NORMALIZED"}})];
        [app.worker processBufferedOutput];
        NSString *finished = analyze ? @"Ready (peak-limited)" : restore ? @"Restored" : @"Normalized";
        Check(!app.worker.protocolError && [ShownStatus(app, 0) isEqual:finished] &&
            [ShownStatus(app, 1) isEqual:@"Processing"] && app.progressBar.doubleValue == 0.25 &&
            [app.filteredFileList isEqual:order] &&
            [app.tableView.selectedRowIndexes isEqual:[NSIndexSet indexSetWithIndex:1]],
            @"a finished row shows its result in place while another continues");

        app.filterMode = 0;
        [app cancelCompleted];
        Check([ShownStatus(app, 0) isEqual:finished], @"cancel keeps a finished result");
        for (NSUInteger i = 1; i < 4; i++)
            Check(!app.fileList[i].processing && !app.fileList[i].status.length,
                @"cancel leaves no unfinished row on Processing");

        NSData *result = EventData(@{@"type": @"result", @"operation": operation});
        NSData *done = EventData(@{@"type": @"file_done", @"operation": operation,
            @"row": @{@"input_path": paths[0], @"status": @"FAILED"}});
        NSData *start = StartData(operation, paths[0]);
        for (NSArray<NSData *> *events in @[
            @[start, start], @[start, done, start], @[done, start], @[result, start],
            @[StartData(operation, [root stringByAppendingPathComponent:@"unknown.mp3"])],
            @[StartData(operation, NSNull.null)]]) {
            StreamDelegate *bad = ProcessingApp(operation, paths);
            for (NSData *event in events) {
                Check(!bad.worker.protocolError, @"only the last event of each sequence is invalid");
                [bad.worker.outputBuffer appendData:event];
                [bad.worker processBufferedOutput];
            }
            Check(bad.worker.protocolError.length > 0,
                @"duplicate, late, unknown and malformed starts are protocol errors");
        }

        // End a real worker after a start by crash, fatal error, omission and Cancel.
        NSString *script = [root stringByAppendingPathComponent:@"processing-worker.sh"];
        NSString *started = [[NSString alloc] initWithData:start encoding:NSUTF8StringEncoding];
        NSString *fatal = [[NSString alloc] initWithData:EventData(@{@"type": @"fatal_error",
            @"operation": operation, @"error": @"fixture"}) encoding:NSUTF8StringEncoding];
        NSString *omitted = [[NSString alloc] initWithData:result encoding:NSUTF8StringEncoding];
        for (NSArray<NSString *> *ending in @[@[@"", @"kill -KILL $$"], @[fatal, @"exit 1"],
                                             @[omitted, @"exit 0"], @[@"", @"exec sleep 30"]]) {
            StreamDelegate *run = ProcessingApp(operation, paths);
            run.worker = nil;
            run.script = script;
            [[NSString stringWithFormat:@"cat >/dev/null\ncat <<'EVENT'\n%@EVENT\nsleep 0.2\ncat <<'EVENT'\n%@EVENT\n%@\n",
                started, ending[0], ending[1]] writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
            [run setBusy:YES];
            [run launchWorkerWithRequest:@{@"operation": operation, @"paths": paths} python:@"/bin/sh"];
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
            while (!run.fileList[0].processing && run.operationInProgress && deadline.timeIntervalSinceNow > 0)
                [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                    beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
            Check([ShownStatus(run, 0) isEqual:@"Processing"], @"a live worker's start reaches its row");
            if ([ending[1] hasPrefix:@"exec"]) [run cancelTask:nil];
            WaitForWorker(run);
            for (FileEntry *row in run.fileList)
                Check(!row.processing && !row.status.length, @"no ending leaves a row on Processing");
            Check([ShownStatus(run, 0) hasSuffix:restore ? @"Try restoring this track again." :
                @"Analyze this track before retrying."],
                @"an unfinished row explains how to retry");
            [run.window close];
        }
        [app.window close];
    }
}

// Records what the Dock would show without touching the real Dock.
@interface TestDockTile : NSObject
@property (nonatomic, strong) NSView *contentView;
@property (nonatomic, assign) NSUInteger displays;
@end
@implementation TestDockTile
- (NSSize)size { return NSMakeSize(128, 128); }
- (void)display { self.displays++; }
- (double)fraction { return ((DockProgressView *)self.contentView).fraction; }
@end

@interface DockDelegate : StreamDelegate
@property (nonatomic, strong) TestDockTile *tile;
@property (nonatomic, assign) BOOL alertedWithProgress;
@end
@implementation DockDelegate
- (void)alertWithTitle:(NSString *)title message:(NSString *)message style:(NSAlertStyle)style {
    self.alertedWithProgress = self.tile.contentView != nil;
    [super alertWithTitle:title message:message style:style];
}
@end

static BOOL WaitUntil(NSTimeInterval limit, BOOL (^condition)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:limit];
    while (!condition() && deadline.timeIntervalSinceNow > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    return condition();
}

static LUFSpotDockProgress *DockProgress(TestDockTile *tile, NSTimeInterval delay, NSTimeInterval duration) {
    LUFSpotDockProgress *progress = [[LUFSpotDockProgress alloc] initWithTile:(NSDockTile *)tile];
    progress.showDelay = delay;
    progress.minimumDuration = duration;
    return progress;
}

static void TestDockProgress(NSString *root) {
    TestDockTile *tile = [TestDockTile new];
    LUFSpotDockProgress *defaults = [[LUFSpotDockProgress alloc] initWithTile:(NSDockTile *)tile];
    Check(defaults.showDelay == 1 && defaults.minimumDuration == 0.5, @"the Dock bar skips runs shorter than a second");
    LUFSpotDockProgress *progress = DockProgress(tile, 0.05, 0);
    [progress start];
    [progress updateFraction:1];
    [progress finish];
    WaitUntil(0.15, ^{ return NO; });
    Check(!tile.contentView && !tile.displays, @"a run that finishes at once never changes the Dock icon");

    [progress start];
    [progress updateFraction:0.25];
    [progress start];
    Check(WaitUntil(2, ^{ return (BOOL)(tile.contentView != nil); }) && tile.fraction == 0.25,
        @"the Dock bar opens at the run's current progress");
    NSUInteger displays = tile.displays;
    for (NSUInteger i = 1250; i <= 5000; i++) [progress updateFraction:i / 5000.0];
    Check(tile.fraction == 1 && tile.displays - displays <= 75, @"a large batch redraws the Dock at most once per percent");
    [progress finish];
    Check(!tile.contentView, @"finishing restores the Dock icon");
    displays = tile.displays;
    [progress updateFraction:0.5];
    [progress finish];
    Check(!tile.contentView && tile.displays == displays, @"late progress cannot bring the bar back");

    progress = DockProgress(tile, 0, 0.5);
    [progress start];
    Check(WaitUntil(2, ^{ return (BOOL)(tile.contentView != nil); }), @"the Dock bar appears");
    [progress finish];
    Check(tile.contentView != nil, @"a bar that just appeared does not flash");
    Check(WaitUntil(2, ^{ return (BOOL)(tile.contentView == nil); }), @"the held bar still clears");
    [progress start];
    WaitUntil(2, ^{ return (BOOL)(tile.contentView != nil); });
    [progress finish];
    progress.showDelay = 0.3;
    [progress start];
    Check(!tile.contentView, @"a new run does not inherit the previous run's bar");
    WaitUntil(0.15, ^{ return NO; });
    [progress finish];
    WaitUntil(0.3, ^{ return NO; });
    Check(!tile.contentView, @"a bar held from an earlier run leaves no timer behind");

    // Real worker processes: each reports one of two files, then ends in its own way.
    NSString *script = [root stringByAppendingPathComponent:@"dock-worker.sh"];
    NSString *release = [root stringByAppendingPathComponent:@"dock-release"];
    NSString *first = [root stringByAppendingPathComponent:@"dock-1.mp3"], *second = [root stringByAppendingPathComponent:@"dock-2.mp3"];
    for (NSArray<NSString *> *run in @[@[@"analyze", @"result"], @[@"normalize", @"result"], @[@"restore", @"result"],
            @[@"normalize", @"fatal"], @[@"normalize", @"crash"], @[@"normalize", @"cancel"]]) {
        NSString *operation = run[0], *ending = run[1];
        NSString *status = @{@"analyze": @"READY", @"normalize": @"NORMALIZED", @"restore": @"RESTORED"}[operation];
        NSString *(^event)(NSDictionary *) = ^(NSDictionary *fields) {
            NSMutableDictionary *all = [fields mutableCopy];
            all[@"operation"] = operation;
            return [[NSString alloc] initWithData:EventData(all) encoding:NSUTF8StringEncoding];
        };
        NSString *(^done)(NSString *, NSNumber *, NSString *) = ^(NSString *path, NSNumber *current, NSString *result) {
            return event(@{@"type": @"file_done", @"current": current, @"total": @2,
                @"row": @{@"input_path": path, @"status": result}});
        };
        NSString *tail = [ending isEqual:@"result"] ?
            [done(second, @2, @"FAILED") stringByAppendingString:event(@{@"type": @"result", @"summary": @"fixture"})] :
            [ending isEqual:@"fatal"] ? event(@{@"type": @"fatal_error", @"error": @"fixture"}) : @"";
        [NSFileManager.defaultManager removeItemAtPath:release error:nil];
        [[NSString stringWithFormat:@"cat >/dev/null\ncat <<'EVENT'\n%@EVENT\nwhile [ ! -e '%@' ]; do sleep 0.02; done\ncat <<'EVENT'\n%@EVENT\n%@",
            done(first, @1, status), release, tail, [ending isEqual:@"crash"] ? @"kill -KILL $$\n" :
                [ending isEqual:@"result"] ? @"exit 2\n" : @"exit 1\n"]
            writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
        DockDelegate *app = [DockDelegate new];
        app.tile = [TestDockTile new];
        app.dockProgress = DockProgress(app.tile, 0, 0);
        app.progressBar = [NSProgressIndicator new];
        app.progressBar.maxValue = 1;
        app.progressBar.indeterminate = NO;
        app.statusLabel = [NSTextField labelWithString:@""];
        app.fileList = [@[[FileEntry withPath:first], [FileEntry withPath:second]] mutableCopy];
        [app rebuildPathIndex];
        app.script = script;
        [app setBusy:YES];
        [app launchWorkerWithRequest:@{@"operation": operation, @"paths": @[first, second]} python:@"/bin/sh"];
        Check(WaitUntil(5, ^{ return (BOOL)(app.tile.contentView && app.tile.fraction == 0.5); }) &&
            app.progressBar.doubleValue == 0.5,
            [NSString stringWithFormat:@"%@ shows the window's progress on the Dock", operation]);
        if ([ending isEqual:@"cancel"]) {
            [app cancelTask:nil];
        } else {
            [NSFileManager.defaultManager createFileAtPath:release contents:nil attributes:nil];
        }
        WaitForWorker(app);
        BOOL failed = [@[@"fatal", @"crash"] containsObject:ending];
        Check(!app.tile.contentView, [NSString stringWithFormat:@"the Dock icon returns to normal after %@ (%@)", operation, ending]);
        Check((app.presentedError != nil) == failed && !app.alertedWithProgress,
            @"a failure alert, which can block, opens after the Dock icon is restored");
    }

    DockDelegate *unlaunched = [DockDelegate new];
    unlaunched.tile = [TestDockTile new];
    unlaunched.script = script;
    unlaunched.dockProgress = DockProgress(unlaunched.tile, 0, 0);
    [unlaunched setBusy:YES];
    Check(WaitUntil(2, ^{ return (BOOL)(unlaunched.tile.contentView != nil); }), @"the Dock bar covers a slow start");
    [unlaunched launchWorkerWithRequest:@{@"operation": @"normalize"}
        python:[root stringByAppendingPathComponent:@"missing-python"]];
    Check(WaitUntil(5, ^{ return (BOOL)!unlaunched.operationInProgress; }) && !unlaunched.tile.contentView,
        @"the Dock icon returns to normal when the worker cannot start");
}

// A path keeps test preferences in the temporary folder. Removing a named domain
// still leaves an empty file in the user's Preferences folder.
static void TestTargets(NSString *root) {
    NSString *suite = [root stringByAppendingPathComponent:@"LUFSpotTargetTests"];
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
    TestDelegate *app = [TestDelegate new];
    app.targetDefaults = defaults;
    [app loadTargetPreference];
    Check(app.targetLUFS == -14, @"missing preference uses default");
    for (id bad in @[@YES, @"-16", @(-31), @(-4), @(-14.25), @(NAN)]) {
        [defaults setObject:bad forKey:@"LUFSpotTargetLUFS"];
        [app loadTargetPreference];
        Check(app.targetLUFS == -14, @"invalid persisted value uses default");
    }
    [defaults setDouble:nextafter(-16.5, -INFINITY) forKey:@"LUFSpotTargetLUFS"];
    [app loadTargetPreference];
    Check(app.targetLUFS == -16.5, @"persisted decimal canonicalized despite binary representation noise");
    [app buildMenu];
    [app buildWindow];
    Check([app.targetField.stringValue isEqual:@"16.5"], @"saved magnitude loaded into field");
    Check([app.targetField.accessibilityValue isEqual:@"-16.5"], @"accessibility exposes signed loudness");
    [app.window makeFirstResponder:app.targetField];
    NSEvent *selectAll = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:NSEventModifierFlagCommand timestamp:0 windowNumber:app.window.windowNumber
        context:nil characters:@"a" charactersIgnoringModifiers:@"a" isARepeat:NO keyCode:0];
    Check([NSApp.mainMenu performKeyEquivalent:selectAll], @"Cmd+A has a standard Edit action");
    Check(((NSTextView *)app.targetField.currentEditor).selectedRange.length == 4,
        @"Cmd+A selects target text");
    NSTextView *editor = (NSTextView *)app.targetField.currentEditor;
    [editor insertText:@"18.5" replacementRange:editor.selectedRange];
    NSEvent *undo = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:NSEventModifierFlagCommand timestamp:0 windowNumber:app.window.windowNumber
        context:nil characters:@"z" charactersIgnoringModifiers:@"z" isARepeat:NO keyCode:6];
    Check([NSApp.mainMenu performKeyEquivalent:undo], @"Cmd+Z has a standard Undo action");
    Check([app.targetField.stringValue isEqual:@"16.5"], @"Undo restores target editing text");
    Check(editor.undoManager.canRedo, @"target text edit has a redo operation");
    [NSApp.mainMenu.itemArray[2].submenu update];
    NSEvent *redo = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:NSEventModifierFlagCommand | NSEventModifierFlagShift timestamp:0
        windowNumber:app.window.windowNumber context:nil characters:@"Z"
        charactersIgnoringModifiers:@"Z" isARepeat:NO keyCode:6];
    Check([NSApp.mainMenu performKeyEquivalent:redo], @"Cmd+Shift+Z has a standard Redo action");
    Check([app.targetField.stringValue isEqual:@"18.5"], @"Redo reapplies target editing text");
    [NSApp.mainMenu.itemArray[2].submenu update];
    [NSApp.mainMenu performKeyEquivalent:undo];
    Check([app.targetField.cell isKindOfClass:TargetLUFSCell.class] &&
        [app.targetLabel.stringValue isEqual:@"Target loudness:"] && app.targetField.frame.size.width == 64,
        @"compact native field owns the fixed minus sign");
    NSPoint prefixPoint = [app.targetField convertPoint:NSMakePoint(6, 12) toView:nil];
    ClickWindow(app.window, prefixPoint);
    Check(app.targetField.currentEditor != nil && app.targetLUFS == -16.5,
        @"clicking the fixed sign stays inside the editor without committing");
    [app.targetField selectText:nil];
    editor = (NSTextView *)app.targetField.currentEditor;
    [editor insertText:@"30.0" replacementRange:editor.selectedRange];
    NSRect editorBounds = [app.targetField convertRect:editor.bounds fromView:editor];
    Check(NSMinX(editorBounds) >= 10 && NSMaxX(editorBounds) <= NSWidth(app.targetField.bounds),
        @"editable text cannot overlap the fixed sign or exceed the field");
    CGFloat signEnd = 5 + [@"−" sizeWithAttributes:@{NSFontAttributeName: app.targetField.font}].width;
    Check(fabs(NSMinX(editorBounds) + editor.textContainer.lineFragmentPadding - signEnd) < 1,
        @"fixed sign sits against the magnitude like one number");
    NSSize widest = [@"14.33" sizeWithAttributes:@{NSFontAttributeName: editor.font}];
    Check(widest.width <= NSWidth(editor.bounds), @"excessive-precision magnitude fits for correction");
    SaveWindowImage(app, [root stringByAppendingPathComponent:@"target-focused.png"]);
    app.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    SaveWindowImage(app, [root stringByAppendingPathComponent:@"target-focused-dark.png"]);
    app.window.appearance = nil;
    NSPoint labelPoint = [app.targetLabel convertPoint:NSMakePoint(5, 5) toView:nil];
    ClickWindow(app.window, labelPoint);
    Check(!app.targetField.currentEditor && app.targetLUFS == -30 &&
        [app.targetField.stringValue isEqual:@"30"], @"clicking the label commits and dismisses focus");
    [app.targetField selectText:nil];
    editor = (NSTextView *)app.targetField.currentEditor;
    [editor insertText:@"invalid" replacementRange:editor.selectedRange];
    ClickWindow(app.window, [app.reviewModeView convertPoint:NSMakePoint(5, 5) toView:nil]);
    Check(!app.targetField.currentEditor && !app.targetInputValid && app.targetLUFS == -30 &&
        [defaults doubleForKey:@"LUFSpotTargetLUFS"] == -30,
        @"blank-area click dismisses invalid editing without saving it");
    app.targetField.stringValue = @"16.5";
    [app commitTargetInput];
    SaveWindowImage(app, [root stringByAppendingPathComponent:@"target-empty.png"]);
    NSSize minimum = app.window.minSize;
    [app.window setFrame:NSMakeRect(100, 100, minimum.width, minimum.height) display:YES];
    SaveWindowImage(app, [root stringByAppendingPathComponent:@"target-minimum.png"]);
    Check(fabs(app.window.frame.size.height - minimum.height) < 1,
        @"window actually resized to its minimum height");
    Check(!app.targetField.hidden && NSContainsRect(app.reviewModeView.bounds, app.targetField.frame),
        @"target visible at minimum size");
    Check(NSMaxY(app.scrollView.frame) < NSMinY(app.targetField.frame), @"target above list");
    Check(NSMaxY(app.reviewModeView.dropOverlay.frame) < NSMinY(app.targetField.frame),
        @"empty-state overlay does not cover target");
    FileEntry *entry = [FileEntry withPath:[root stringByAppendingPathComponent:@"Library/Artist/Album/track.mp3"]];
    entry.status = @"NORMALIZED";
    entry.gain = @"-3.00";
    entry.lufs = @"-16.50";
    entry.resultingLufs = @"-16.50";
    entry.resultingTruePeak = @"-4.00";
    app.analysisCache = [@{@"version": @1, @"entries": [@{
        entry.path: @{@"analysis": @{@"integrated_lufs": @(-13.5), @"true_peak_dbtp": @(-1)}}}
        mutableCopy]} mutableCopy];
    [app.fileList addObject:entry];
    [app rebuildPathIndex];
    [app switchToReviewMode];
    app.dryRunDone = YES;
    app.targetLUFS = nextafter(-16.5, -INFINITY);
    for (NSString *equivalent in @[@"16.5", @"-16.5", @"−16,5", @"  −16.5  "]) {
        app.targetField.stringValue = equivalent;
        Check([app commitTargetInput] && app.dryRunDone && !app.targetPreviewStale,
            @"equivalent signed decimal does not invalidate the preview");
        Check([app.targetField.stringValue isEqual:@"16.5"], @"signed input committed as a magnitude");
    }
    double savedBeforeInvalid = [defaults doubleForKey:@"LUFSpotTargetLUFS"];
    NSString *rangeError = @"Target must be between -30 and -5 LUFS.";
    NSString *precisionError = @"Use up to one decimal place.";
    NSArray<NSArray<NSString *> *> *invalidCases = @[
        @[@"", @"Enter a target loudness."], @[@"  −  ", @"Enter a target loudness."],
        @[@"abc", @"Enter a valid number."], @[@"4.9", rangeError], @[@"30.1", rangeError],
        @[@"14.25", precisionError], @[@"--14", @"Enter a valid number."],
        @[@"−-14", @"Enter a valid number."], @[@"14x", @"Enter a valid number."],
        // Both errors: range wins, then precision surfaces after range correction.
        @[@"30.25", rangeError], @[@"29.25", precisionError], @[@"-4.999", rangeError],
        @[@"−5,999", precisionError], @[@"30.00", precisionError], @[@"5.00", precisionError],
        @[@"14.000000000000000000000001", precisionError], @[@"30.00001", rangeError],
    ];
    for (NSArray<NSString *> *invalidCase in invalidCases) {
        NSString *bad = invalidCase[0];
        app.targetField.stringValue = bad;
        [app controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification
            object:app.targetField]];
        Check(!app.targetInputValid && !app.dryRunBtn.enabled && !app.dryRunSelectedBtn.enabled && !app.applyBtn.enabled && !app.applySelectedBtn.enabled,
            @"invalid edit disables actions immediately");
        Check([app.targetErrorLabel.stringValue isEqual:invalidCase[1]],
            [NSString stringWithFormat:@"specific target error for %@: %@", bad, app.targetErrorLabel.stringValue]);
        Check([app.targetField.accessibilityHelp hasPrefix:app.targetErrorLabel.stringValue],
            @"visible validation and accessibility use the same specific error");
        NSUInteger launches = app.launchCount;
        [app performDryRun:nil];
        [app performDryRunSelected:nil];
        [app performApply:nil];
        [app performApplySelected:nil];
        Check(app.launchCount == launches && !app.operationInProgress, @"invalid actions cannot launch worker");
        Check([defaults doubleForKey:@"LUFSpotTargetLUFS"] == savedBeforeInvalid, @"invalid edit not persisted");
    }
    SaveWindowImage(app, [root stringByAppendingPathComponent:@"target-invalid.png"]);
    Check([app control:app.targetField textView:[NSTextView new] doCommandBySelector:@selector(cancelOperation:)],
        @"Escape handled");
    Check([app.targetField.stringValue isEqual:@"16.5"] && app.targetInputValid && app.dryRunDone,
        @"Escape restores valid target and existing preview");
    app.targetField.stringValue = @"18.5";
    NSUInteger launches = app.launchCount;
    [app performApply:nil];
    Check(app.launchCount == launches && !app.dryRunDone && app.targetPreviewStale,
        @"Normalize commits pending target but refuses stale preview");
    Check([defaults doubleForKey:@"LUFSpotTargetLUFS"] == -18.5, @"valid target persisted");
    Check(!entry.gain.length && !entry.status.length && !entry.analyzed, @"obsolete plan cleared");
    Check([entry.lufs isEqual:@"-13.50"], @"source measurement shown instead of the earlier result");
    Check(!entry.resultingLufs.length && !entry.resultingTruePeak.length,
        @"obsolete result fields cleared");
    Check([app.statusLabel.stringValue containsString:@"Target changed"], @"stale preview explained");
    SaveWindowImage(app, [root stringByAppendingPathComponent:@"target-populated.png"]);
    [app performDryRun:nil];
    Check([app.capturedRequest[@"target_lufs"] isEqual:@(-18.5)] && app.launchCount == launches + 1,
        @"Analyze carries new target");
    Check(!app.targetField.enabled && ![app commitTargetInput], @"busy operation freezes target");
    [app handleFileDone:@{@"row": @{@"input_path": entry.path, @"status": @"READY"}}];
    [app handleDryRunResult];
    [app setBusy:NO];
    Check(app.targetField.enabled && app.applyBtn.enabled && !app.targetPreviewStale,
        @"completed preview permits normalization");
    [app performApply:nil];
    Check([app.capturedRequest[@"target_lufs"] isEqual:@(-18.5)] && app.launchCount == launches + 2,
        @"Normalize uses same target as preview");
    [app setBusy:NO];
    TestDelegate *reopened = [TestDelegate new];
    reopened.targetDefaults = defaults;
    [reopened loadTargetPreference];
    Check(reopened.targetLUFS == -18.5, @"target persists across delegates");
    for (NSString *valid in @[@"30", @"5", @"16,5", @"-16.5", @"−16.5"]) {
        app.targetField.stringValue = valid;
        Check([app commitTargetInput], @"endpoints and decimal comma accepted");
    }
    Check(app.targetPreviewStale, @"target change has a stale preview before removal");
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [app removeSelected:nil];
    Check(!app.fileList.count && !app.targetPreviewStale && !app.dryRunBtn.enabled && !app.removeBtn.enabled,
        @"empty list clears stale target state and disables Analyze");
    [app commitImportedPaths:@[entry.path]];
    Check(app.dryRunBtn.enabled && !app.targetPreviewStale &&
        ![app.statusLabel.stringValue containsString:@"Target changed"],
        @"reimport after empty list shows the normal ready state");
    [app.window close];
    [defaults removePersistentDomainForName:suite];
}

static void WaitForImport(TestDelegate *app, NSArray<NSString *> *files) {
    app.importCompletions = 0;
    [app addFiles:files];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!app.importCompletions && deadline.timeIntervalSinceNow > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    Check(app.importCompletions == 1, @"import finishes");
}

static void SelectPaths(TestDelegate *app, NSArray<NSString *> *paths) {
    NSMutableIndexSet *rows = [NSMutableIndexSet indexSet];
    for (NSString *path in paths) [rows addIndex:app.filteredPathIndex[path].unsignedIntegerValue];
    [app.tableView selectRowIndexes:rows byExtendingSelection:NO];
}

static void FinishAnalysis(TestDelegate *app, NSDictionary<NSString *, NSString *> *statuses) {
    for (NSString *path in app.capturedRequest[@"paths"])
        [app handleFileDone:@{@"row": @{@"input_path": path, @"status": statuses[path] ?: @"READY",
            @"original_lufs": @"-20.00", @"original_tp": @"-9.00", @"actual_mp3_gain_db": @"+6.00"},
            @"analysis_cache_entry": @{@"fixture": path}}];
    [app handleDryRunResult];
    [app setBusy:NO];
    [app drainDeferredImports];
}

static BOOL PressReturn(TestDelegate *app) {
    return [app.window.contentView performKeyEquivalent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:0 timestamp:0 windowNumber:app.window.windowNumber context:nil characters:@"\r"
        charactersIgnoringModifiers:@"\r" isARepeat:NO keyCode:36]];
}

static void TestListChanges(NSString *root) {
    TestDelegate *app = [TestDelegate new];
    NSString *suite = [root stringByAppendingPathComponent:@"LUFSpotListChanges"];
    app.targetDefaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
    [app buildWindow];
    NSString *folder = [root stringByAppendingPathComponent:@"list-changes"];
    [[NSFileManager defaultManager] createDirectoryAtPath:[folder stringByAppendingPathComponent:@"album"]
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSString *name in @[@"a.mp3", @"b.mp3", @"c.mp3", @"d.mp3", @"album/e.mp3", @"album/f.mp3"]) {
        NSString *path = [folder stringByAppendingPathComponent:name];
        [name writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [paths addObject:[app canonicalInputPath:path]];
    }
    NSString *a = paths[0], *b = paths[1], *c = paths[2], *d = paths[3], *e = paths[4], *f = paths[5];

    WaitForImport(app, @[a, b, c]);
    Check([ShownStatus(app, 0) isEqual:@"Needs analysis"] && !app.applyBtn.enabled && !PressReturn(app) &&
        [app.statusLabel.stringValue isEqual:@"3 files. Choose Analyze Selected or Analyze All."],
        @"a new list needs analysis and Return does nothing");
    [app performDryRun:nil];
    FinishAnalysis(app, @{c: @"NORMAL"});

    // Adding a track, or a listed one again, keeps every plan.
    WaitForImport(app, @[a, d, d]);
    FileEntry *kept = app.fileList[0];
    Check(app.fileList.count == 4 && [kept.status isEqual:@"READY"] && [kept.gain isEqual:@"+6.00"] &&
        [kept.lufs isEqual:@"-20.00"] && app.analysisCache[@"entries"][a] && app.applyBtn.enabled,
        @"adding keeps measurements, planned gain, status and cached analysis");
    Check([ShownStatus(app, 3) isEqual:@"Needs analysis"] && [app.statusLabel.stringValue isEqual:
        @"4 files. 2 ready, 1 needs analysis, 1 unchanged"], @"an added track shows that it needs analysis");
    SelectPaths(app, @[a, d]);
    Check([app.selectionLabel.stringValue isEqual:@"2 selected, 1 ready"] && app.applySelectedBtn.enabled,
        @"the selection counts only analyzed ready tracks");
    SelectPaths(app, @[d]);
    Check(!app.applySelectedBtn.enabled && app.dryRunSelectedBtn.enabled, @"an added track can only be analyzed");
    Check(PressReturn(app) && [app.capturedRequest[@"operation"] isEqual:@"normalize"] &&
        [app.capturedRequest[@"paths"] isEqual:@[a, b]] &&
        [app.capturedRequest[@"analysis_cache"][@"entries"] count] == 2,
        @"Return normalizes only the ready tracks and sends their fingerprints to the worker");
    // An import that arrives during a run waits, then leaves the results alone.
    [app commitImportedPaths:@[e]];
    [app handleFileDone:@{@"row": @{@"input_path": a, @"status": @"NORMALIZED"}}];
    app.lastApplySummary = @"1 normalized";
    [app showResult:@"1 normalized"];
    Check([app.statusLabel.stringValue isEqual:
        @"Normalization finished. 1 ready remaining. 1 needs analysis. 1 normalized"],
        @"a finished batch says which tracks it left out");
    [app setBusy:NO];
    [app drainDeferredImports];
    Check(app.fileList.count == 5 && [app.fileList[0].status isEqual:@"NORMALIZED"] && app.applyBtn.enabled &&
        [app.statusLabel.stringValue isEqual:@"5 files. 1 ready, 2 need analysis, 1 normalized, 1 unchanged"],
        @"an import during a run keeps the results and remaining plans");

    // A folder import skips the listed file inside it. The Ready filter hides new tracks but still counts them.
    app.filterMode = 2;
    [app updateFilteredFileList];
    WaitForImport(app, @[[folder stringByAppendingPathComponent:@"album"]]);
    Check(app.fileList.count == 6 && [app.fileList[5].path isEqual:f] && app.filteredFileList.count == 1 &&
        app.applyBtn.enabled && [app.statusLabel.stringValue containsString:@"3 need analysis"],
        @"a folder import under a filter keeps plans and counts hidden tracks");

    // Removing the last ready track leaves nothing to normalize.
    SelectPaths(app, @[b]);
    [app removeSelected:nil];
    NSUInteger launches = app.launchCount;
    Check(!app.applyBtn.enabled && !PressReturn(app) && app.launchCount == launches &&
        [app.statusLabel.stringValue isEqual:@"5 files. 3 need analysis, 1 normalized, 1 unchanged"],
        @"removing the last ready track disables Normalize All and Return");
    // Adding the same file again starts over.
    app.filterMode = 0;
    [app updateFilteredFileList];
    WaitForImport(app, @[b]);
    FileEntry *again = app.fileList.lastObject;
    Check([again.path isEqual:b] && !again.status.length && !again.gain.length && !again.lufs.length &&
        !app.analysisCache[@"entries"][b] && !app.applyBtn.enabled, @"a file added again has no earlier plan");

    // A target change still clears every plan, and later list changes do not bring one back.
    [app performDryRun:nil];
    FinishAnalysis(app, @{});
    Check(app.applyBtn.enabled, @"analysis plans the whole list");
    app.targetField.stringValue = @"18";
    [app commitTargetInput];
    SelectPaths(app, @[a]);
    [app removeSelected:nil];
    WaitForImport(app, @[a]);
    Check(!app.applyBtn.enabled && !PressReturn(app) && ![app readyInputPathsSelectedOnly:NO].count &&
        [app.statusLabel.stringValue hasPrefix:@"Target changed."],
        @"a target change clears plans that a list change cannot restore");

    // An interrupted track shows how to retry, and a later batch still counts it.
    SelectPaths(app, @[b, c]);
    [app performDryRunSelected:nil];
    [app handleFileDone:@{@"row": @{@"input_path": b, @"status": @"READY"}}];
    [app cancelCompleted];
    [app setBusy:NO];
    [app performApply:nil];
    [app handleFileDone:@{@"row": @{@"input_path": b, @"status": @"NORMALIZED"}}];
    app.lastApplySummary = @"1 normalized";
    [app showResult:@"1 normalized"];
    [app setBusy:NO];
    Check([ShownStatus(app, app.pathIndex[c].unsignedIntegerValue) isEqual:@"Analyze this track before retrying."] &&
        [app.statusLabel.stringValue isEqual:@"Normalization finished. 5 need analysis. 1 normalized"],
        @"a finished batch counts interrupted tracks that still need analysis");

    // With no results left, the summary returns to the first instruction.
    SelectPaths(app, @[b]);
    [app performDryRunSelected:nil];
    FinishAnalysis(app, @{});
    [app removeSelected:nil];
    Check(!app.applyBtn.enabled && [app.statusLabel.stringValue isEqual:
        @"5 files. Choose Analyze Selected or Analyze All."], @"a list without results asks for analysis");
    [app.tableView selectAll:nil];
    [app removeSelected:nil];
    Check(!app.fileList.count && !app.applyBtn.enabled && !app.dryRunBtn.enabled && !PressReturn(app) &&
        ![app.analysisCache[@"entries"] count] && !app.statusLabel.stringValue.length,
        @"removing everything leaves an empty list with nothing to run");
    [app.targetDefaults removePersistentDomainForName:suite];
    [app.window close];
}

static NSDictionary *TestAnalysisSelected(NSString *root) {
    TestDelegate *app = [TestDelegate new];
    NSString *suite = [root stringByAppendingPathComponent:@"LUFSpotAnalysisSelection"];
    app.targetDefaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
    [app buildWindow];
    app.targetField.stringValue = @"18.5";
    [app commitTargetInput];
    NSString *library = [app canonicalInputPath:[root stringByAppendingPathComponent:@"Library"]];
    NSArray *statuses = @[@"", @"NORMALIZED", @"FAILED", @"READY", @"FAILED", @"CAP_READY"];
    for (NSUInteger i = 0; i < statuses.count; i++) {
        FileEntry *entry = [FileEntry withPath:[library stringByAppendingPathComponent:
            [NSString stringWithFormat:@"Artist/Album/analysis%lu.mp3", (unsigned long)i]]];
        entry.status = statuses[i];
        entry.analyzed = entry.status.length > 0;
        [app.fileList addObject:entry];
    }
    [app rebuildPathIndex];
    app.dryRunDone = YES;
    app.targetPreviewStale = NO;
    [app updateFilteredFileList];
    Check(!app.dryRunSelectedBtn.enabled && app.dryRunBtn.enabled, @"empty selection disables only selected analysis");
    [app performDryRunSelected:nil];
    Check(app.launchCount == 0, @"empty selected analysis cannot launch");
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, 3)] byExtendingSelection:NO];
    [app performDryRunSelected:nil];
    NSDictionary *analysisRequest = app.capturedRequest;
    NSArray *selected = @[app.fileList[0].path, app.fileList[1].path, app.fileList[2].path];
    Check([app.capturedRequest[@"paths"] isEqual:selected] &&
        [app.capturedRequest[@"target_lufs"] isEqual:@(-18.5)],
        @"selected analysis includes pending, completed and failed rows in file order with the target");
    Check(!app.dryRunSelectedBtn.enabled && !app.dryRunBtn.enabled && app.applyBtn.hidden &&
        !app.applySelectedBtn.enabled && !app.cancelBtn.hidden, @"analysis disables all actions and exposes Cancel");
    Check([app.selectionLabel.stringValue isEqual:@"3 selected"], @"busy label does not claim stale readiness");
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:3] byExtendingSelection:NO];
    Check([app.selectionLabel.stringValue isEqual:@"1 selected"], @"busy label tracks selection changes");
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, 3)] byExtendingSelection:NO];
    for (NSUInteger i = 0; i < selected.count; i++) {
        [app handleFileDone:@{@"row": @{@"input_path": selected[i], @"status": i == 1 ? @"NORMAL" : @"READY"}}];
    }
    UNNotificationContent *notice = [app analysisCompletionNotificationContent];
    Check([notice.body hasPrefix:@"3 files:"] && ![notice.body containsString:@"failed"],
        @"analysis notification counts only selected results");
    NSMutableDictionary *savedIndex = app.pathIndex;
    app.pathIndex = [NSMutableDictionary dictionary];
    Check([[app analysisCompletionNotificationContent].body isEqual:notice.body],
        @"notifications retain batch results even when rows are absent from the index");
    app.pathIndex = savedIndex;
    [app handleDryRunResult];
    [app setBusy:NO];
    Check([app.fileList[3].status isEqual:@"READY"] && [app.fileList[4].status isEqual:@"FAILED"] &&
        [app.fileList[5].status isEqual:@"CAP_READY"] && app.applySelectedBtn.enabled,
        @"selected analysis leaves other previews available");
    app.fileList[1].status = @"ALREADY_NORMAL";
    app.fileList[5].status = @"ALREADY_CAP_NORMAL";
    [app updateStatusForCount];
    Check([app.statusLabel.stringValue containsString:@"1 unchanged"] &&
        [app.statusLabel.stringValue containsString:@"1 unable to boost"] &&
        [app.statusLabel.toolTip isEqual:app.statusLabel.stringValue],
        @"whole-list summary includes unchanged statuses from Normalize and exposes its full text");
    app.fileList[1].status = @"NORMAL";
    app.fileList[5].status = @"CAP_READY";
    // Analyze Selected works in both filtered lists, and Analyze All ignores filters.
    app.filterMode = 1;
    [app updateFilteredFileList];
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [app performDryRunSelected:nil];
    Check([app.capturedRequest[@"paths"] isEqual:@[app.fileList[4].path]], @"Failures filter scopes selected analysis by path");
    [app handleFileDone:@{@"row": @{@"input_path": app.fileList[4].path, @"status": @"READY"}}];
    [app handleDryRunResult];
    [app setBusy:NO];
    Check(app.tableView.selectedRowIndexes.count == 0 && !app.dryRunSelectedBtn.enabled,
        @"a refreshed failure leaving the filter loses selection");
    app.filterMode = 2;
    [app updateFilteredFileList];
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:4] byExtendingSelection:NO];
    [app performDryRunSelected:nil];
    Check([app.capturedRequest[@"paths"] isEqual:@[app.fileList[5].path]], @"Ready filter selects the peak-capped input");
    [app setBusy:NO];
    app.filterMode = 1;
    [app updateFilteredFileList];
    [app performDryRun:nil];
    Check([app.capturedRequest[@"paths"] isEqual:[app.fileList valueForKey:@"path"]],
        @"Analyze All includes every track hidden by an empty filter");
    [app setBusy:NO];
    // A target change invalidates every preview; analyzing a subset restores only that subset.
    app.filterMode = 0;
    [app updateFilteredFileList];
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    app.targetField.stringValue = @"19";
    [app performDryRunSelected:nil];
    Check([app.capturedRequest[@"paths"] isEqual:@[selected[0]]] &&
        [app.capturedRequest[@"target_lufs"] isEqual:@(-19)] && !app.dryRunDone,
        @"selected analysis commits changed target before building its request");
    [app handleFileDone:@{@"row": @{@"input_path": selected[0], @"status": @"READY"}}];
    [app handleDryRunResult];
    [app setBusy:NO];
    Check([[app readyInputPathsSelectedOnly:NO] isEqual:@[selected[0]]] && app.applySelectedBtn.enabled &&
        [app.statusLabel.stringValue containsString:@"5 need analysis"] &&
        ![app.statusLabel.stringValue containsString:@"failed"],
        @"only refreshed rows become eligible at the new target");
    // Partial cancellation retains completed analysis and untouched ready previews.
    app.fileList[3].status = @"READY";
    app.fileList[3].analyzed = YES;
    NSDictionary *retainedCache = @{@"analysis": @{@"integrated_lufs": @(-11), @"true_peak_dbtp": @(-2)}};
    app.analysisCache[@"entries"][selected[1]] = retainedCache;
    app.fileList[1].lufs = @"-19.00";
    app.fileList[1].truePeak = @"-10.00";
    app.fileList[1].resultingLufs = @"-19.00";
    app.fileList[1].resultingTruePeak = @"-10.00";
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, 2)] byExtendingSelection:NO];
    [app performDryRunSelected:nil];
    [app handleFileDone:@{@"row": @{@"input_path": selected[0], @"status": @"CAP_READY"}}];
    [app cancelCompleted];
    [app setBusy:NO];
    Check([app.fileList[0].status isEqual:@"CAP_READY"] && !app.fileList[1].status.length &&
        !app.fileList[1].analyzed && [app.fileList[3].status isEqual:@"READY"] && app.applySelectedBtn.enabled,
        @"cancelled analysis preserves completed and untouched previews, and invalidates unfinished tracks");
    Check([app.analysisCache[@"entries"][selected[1]] isEqual:retainedCache] &&
        [app.fileList[1].lufs isEqual:@"-11.00"] && [app.fileList[1].truePeak isEqual:@"-2.00"] &&
        !app.fileList[1].resultingLufs.length &&
        !app.fileList[1].resultingTruePeak.length &&
        [app.statusLabel.stringValue containsString:@"2 ready remaining"],
        @"interrupted previews retain the source cache and clear stale result fields");
    [app performDryRunSelected:nil];
    Check([app.capturedRequest[@"paths"] isEqual:@[selected[0], selected[1]]],
        @"interrupted analysis can be retried with Analyze Selected");
    [app setBusy:NO];
    [app commitImportedPaths:@[[library stringByAppendingPathComponent:@"new.mp3"]]];
    [app performApply:nil];
    Check([app.capturedRequest[@"operation"] isEqual:@"normalize"] &&
        [app.capturedRequest[@"paths"] isEqual:@[app.fileList[0].path, app.fileList[3].path]],
        @"an import keeps the plans of listed tracks and leaves the new track out of Normalize All");
    [app setBusy:NO];
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:6] byExtendingSelection:NO];
    [app removeSelected:nil];
    Check(app.applyBtn.enabled && [app.fileList[3].status isEqual:@"READY"],
        @"a removal keeps the plans of the remaining tracks");
    [app.targetDefaults removePersistentDomainForName:suite];
    [app.window close];
    return analysisRequest;
}

static NSDictionary *TestSelected(NSString *root) {
    TestDelegate *app = [TestDelegate new];
    NSString *suite = [root stringByAppendingPathComponent:@"LUFSpotSelectedTests"];
    app.targetDefaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
    [app buildWindow];
    app.targetField.stringValue = @"18.5";
    [app commitTargetInput];
    NSString *library = [app canonicalInputPath:[root stringByAppendingPathComponent:@"Library"]];
    NSArray *names = @[@"track.mp3", @"capped.mp3", @"normal.mp3", @"failed.mp3", @"later.mp3", @"safe.mp3"];
    NSArray *statuses = @[@"READY", @"CAP_READY", @"NORMAL", @"FAILED", @"READY", @"CAP_NORMAL"];
    NSMutableDictionary *cache = [NSMutableDictionary dictionary];
    char resolvedRoot[PATH_MAX];
    Check(realpath(root.fileSystemRepresentation, resolvedRoot) != NULL, @"resolve fingerprint directory");
    NSString *fingerprintRoot = [NSString stringWithUTF8String:resolvedRoot];
    for (NSUInteger i = 0; i < names.count; i++) {
        NSString *path = [library stringByAppendingPathComponent:
            [@"Artist/Album" stringByAppendingPathComponent:names[i]]];
        FileEntry *entry = [FileEntry withPath:path];
        entry.status = statuses[i];
        entry.analyzed = YES;
        [app.fileList addObject:entry];
        NSString *fingerprintPath = [fingerprintRoot stringByAppendingPathComponent:
            [@"Library/Artist/Album" stringByAppendingPathComponent:names[i]]];
        cache[path] = @{@"fingerprint": @{@"canonical_path": fingerprintPath, @"size": @1, @"mtime_ns": @1,
            @"sha256": @"0000000000000000000000000000000000000000000000000000000000000000"},
            @"analysis": @{@"ok": @YES, @"integrated_lufs": @(-10), @"true_peak_dbtp": @(-1), @"probe_info": @{}}};
    }
    app.analysisCache = [@{@"version": @1, @"entries": cache} mutableCopy];
    [app rebuildPathIndex];
    [app updateOverlayVisibility];
    app.dryRunDone = YES;
    app.targetPreviewStale = NO;
    [app updateFilteredFileList];
    [app updateTargetValidation];
    Check(app.applyBtn.enabled && !app.applySelectedBtn.enabled, @"empty selection disables only selected action");
    [app performApplySelected:nil];
    Check(app.launchCount == 0, @"empty selection does not launch");
    NSMutableIndexSet *mixed = [NSMutableIndexSet indexSetWithIndex:0];
    [mixed addIndex:2]; [mixed addIndex:3];
    [app.tableView selectRowIndexes:mixed byExtendingSelection:NO];
    Check(app.applySelectedBtn.enabled && [app.selectionLabel.stringValue isEqual:@"3 selected, 1 ready"],
        @"mixed selection exposes eligible count");
    [app performApplySelected:nil];
    NSDictionary *subsetRequest = app.capturedRequest;
    NSString *first = app.fileList[0].path;
    Check([subsetRequest[@"paths"] isEqual:@[first]] &&
        [subsetRequest[@"analysis_cache"][@"entries"] allKeys].count == 1 &&
        [subsetRequest[@"target_lufs"] isEqual:@(-18.5)], @"selected request has exact paths, cache and target");
    Check(app.applyBtn.hidden && !app.applySelectedBtn.enabled && !app.cancelBtn.hidden &&
        !app.dryRunBtn.enabled && !app.dryRunSelectedBtn.enabled,
        @"busy state replaces Normalize All with Cancel and disables every batch action");
    [app handleFileDone:@{@"row": @{@"input_path": first, @"status": @"NORMALIZED"}}];
    Check(!app.analysisCache[@"entries"][first] && !app.fileList[0].analyzed,
        @"a replaced file discards its earlier analysis");
    app.lastApplySummary = @"1 normalized";
    [app showResult:@"1 normalized"];
    [app setBusy:NO];
    Check(app.dryRunDone && app.applyBtn.enabled && !app.applySelectedBtn.enabled &&
        [app.statusLabel.stringValue containsString:@"2 ready remaining"], @"partial run retains remaining previews");
    Check([app.fileList[4].status isEqual:@"READY"] && [app.fileList[3].status isEqual:@"FAILED"],
        @"unrequested rows stay unchanged");
    Check(![[app completionNotificationContent:@"done"].title containsString:@"errors"],
        @"unrelated failure does not affect batch notification");
    // Ready filter must preserve the selected path when preceding rows disappear.
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:4] byExtendingSelection:NO];
    app.filterMode = 2;
    [app updateFilteredFileList];
    Check([app.selectedInputPaths isEqual:[NSSet setWithObject:app.fileList[4].path]] &&
        [app.tableView.selectedRowIndexes isEqual:[NSIndexSet indexSetWithIndex:1]],
        @"selection follows path through filtering");
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [app performApplySelected:nil];
    Check(app.launchCount == 2 && [app.capturedRequest[@"paths"] isEqual:@[app.fileList[1].path]],
        @"second selected batch includes peak-capped Ready and excludes completed track");
    [app handleFileDone:@{@"row": @{@"input_path": app.fileList[1].path, @"status": @"CAP_NORMALIZED"}}];
    [app showResult:@"1 normalized"];
    [app setBusy:NO];
    Check(app.tableView.selectedRowIndexes.count == 0 && app.filteredFileList.count == 1,
        @"disappearing selected row cannot select a different ready track");
    app.filterMode = 1;
    [app updateFilteredFileList];
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    Check(!app.applySelectedBtn.enabled && app.applyBtn.enabled, @"failure filter disables Selected but not All");
    [app performApply:nil];
    Check([app.capturedRequest[@"paths"] isEqual:@[app.fileList[4].path]],
        @"All includes remaining Ready hidden by filter");
    [app handleFileDone:@{@"row": @{@"input_path": app.fileList[4].path, @"status": @"FAILED"}}];
    Check([[app completionNotificationContent:@"failed"].title containsString:@"errors"],
        @"requested failure affects batch notification");
    [app showResult:@"1 failed"];
    [app setBusy:NO];
    Check(!app.applyBtn.enabled && !app.applySelectedBtn.enabled, @"no ready rows disables both actions");
    [app performApply:nil];
    Check(app.launchCount == 3, @"completed and failed tracks cannot be reapplied without Analyze");
    // Refresh with Analyze restores eligibility, then change the target.
    app.filterMode = 0;
    [app performDryRun:nil];
    [app handleFileDone:@{@"row": @{@"input_path": first, @"status": @"READY"}}];
    [app handleDryRunResult];
    [app setBusy:NO];
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    app.targetField.stringValue = @"bad";
    [app updateTargetValidation];
    Check(!app.applyBtn.enabled && !app.applySelectedBtn.enabled, @"invalid target disables both selected and all actions");
    NSUInteger launches = app.launchCount;
    [app performApplySelected:nil];
    Check(app.launchCount == launches, @"invalid target prevents selected launch");
    app.targetField.stringValue = @"19";
    [app performApplySelected:nil];
    Check(app.launchCount == launches && app.targetPreviewStale && !app.dryRunDone,
        @"pending target change invalidates selected preview before snapshot");
    app.targetField.stringValue = @"18.5";
    [app commitTargetInput];
    [app handleFileDone:@{@"row": @{@"input_path": first, @"status": @"READY"}}];
    [app handleDryRunResult];
    [app setBusy:NO];

    // Interrupted requested rows lose readiness; untouched rows can continue.
    app.fileList[1].status = @"CAP_READY";
    app.fileList[4].status = @"READY";
    UseRequest(app, @"normalize", @[first, app.fileList[1].path]);
    [app handleFileDone:@{@"row": @{@"input_path": first, @"status": @"NORMALIZED"}}];
    [app cancelCompleted];
    [app setBusy:NO];
    Check(!app.fileList[1].status.length && !app.fileList[1].analyzed &&
        [app.fileList[4].status isEqual:@"READY"] && app.applyBtn.enabled &&
        [app.fileList[0].status isEqual:@"NORMALIZED"],
        @"cancellation preserves completed and untouched tracks but invalidates unfinished request");
    Check([app.statusLabel.stringValue isEqual:@"Normalization cancelled. 1 normalized. 1 ready remaining."],
        @"cancellation counts only this batch's normalized files");
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:4] byExtendingSelection:NO];
    [app performApplySelected:nil];
    Check([app.capturedRequest[@"paths"] isEqual:@[app.fileList[4].path]], @"selected failure test requests only its selected input");
    [app handleFileDone:@{@"row": @{@"input_path": app.fileList[4].path, @"status": @"FAILED"}}];
    Check([[app completionNotificationContent:@"1 failed"].title containsString:@"errors"],
        @"a failed Selected batch posts completed-with-errors notification");
    [app showResult:@"1 failed"];
    [app setBusy:NO];
    app.fileList[4].status = @"READY"; // Render fixture only.
    // Render mixed selections at both window sizes.
    app.fileList[2].status = @"NORMAL";
    app.fileList[3].status = @"FAILED";
    app.fileList[5].status = @"CAP_NORMAL";
    [app updateFilteredFileList];
    [app updateStatusForCount];
    NSMutableIndexSet *renderSelection = [NSMutableIndexSet indexSetWithIndex:3];
    [renderSelection addIndex:4];
    [app.tableView selectRowIndexes:renderSelection byExtendingSelection:NO];
    NSTableColumn *statusColumn = [app.tableView tableColumnWithIdentifier:@"status"];
    NSRect tooltipRect = NSZeroRect;
    NSString *statusTooltip = [app tableView:app.tableView toolTipForCell:statusColumn.dataCell rect:&tooltipRect
        tableColumn:statusColumn row:2 mouseLocation:NSZeroPoint];
    Check([statusTooltip hasPrefix:LUFSpotStatusLabel(@"NORMAL")],
        @"status tooltip includes the complete status when its column is offscreen");
    Check([app tableView:app.tableView toolTipForCell:statusColumn.dataCell rect:&tooltipRect
        tableColumn:statusColumn row:-1 mouseLocation:NSZeroPoint] == nil,
        @"status tooltip ignores invalid rows");
    for (NSNumber *dark in @[@NO, @YES]) {
        app.window.appearance = [NSAppearance appearanceNamed:dark.boolValue ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
        [app.window setFrame:[app.window frameRectForContentRect:NSMakeRect(100, 100, 720, 500)] display:YES];
        SaveWindowImage(app, [root stringByAppendingPathComponent:dark.boolValue ? @"selected-default-dark.png" : @"selected-default.png"]);
        // AppKit clamps windows to minimum height when the sandbox exposes no display.
        // Full-size geometry is checked when this same test has desktop access.
        Check(NSHeight(app.window.screen.visibleFrame) == 0 ||
            (fabs(NSHeight(app.window.contentView.bounds) - 500) < 1 &&
             fabs(NSWidth(app.window.contentView.bounds) - 720) < 1), @"default content size rendered with a display");
    }
    for (NSNumber *dark in @[@NO, @YES]) {
        app.window.appearance = [NSAppearance appearanceNamed:dark.boolValue ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
        NSSize minimum = app.window.minSize;
        [app.window setFrame:NSMakeRect(100, 100, minimum.width, minimum.height) display:YES];
        SaveWindowImage(app, [root stringByAppendingPathComponent:dark.boolValue ? @"selected-minimum-dark.png" : @"selected-minimum.png"]);
        NSRect analyzeSelected = LayoutRect(app.dryRunSelectedBtn), selected = LayoutRect(app.applySelectedBtn);
        NSRect analyzeAll = LayoutRect(app.dryRunBtn), all = LayoutRect(app.applyBtn);
        NSRect add = LayoutRect(app.addMoreBtn), remove = LayoutRect(app.removeBtn), settings = LayoutRect(app.settingsBtn);
        NSRect status = [app.statusRow convertRect:LayoutRect(app.statusLabel) toView:app.reviewModeView];
        NSRect selection = [app.statusRow convertRect:LayoutRect(app.selectionLabel) toView:app.reviewModeView];
        NSArray<NSValue *> *row = @[[NSValue valueWithRect:add], [NSValue valueWithRect:remove],
            [NSValue valueWithRect:settings], [NSValue valueWithRect:analyzeSelected],
            [NSValue valueWithRect:selected], [NSValue valueWithRect:analyzeAll], [NSValue valueWithRect:all]];
        BOOL ordered = YES;
        for (NSUInteger i = 1; i < row.count; i++) {
            ordered = ordered && NSMaxX(row[i - 1].rectValue) < NSMinX(row[i].rectValue) &&
                fabs(NSMidY(row[i - 1].rectValue) - NSMidY(row[i].rectValue)) < 1;
        }
        Check(ordered && NSMinX(add) >= 19 && NSMaxX(all) <= NSWidth(app.reviewModeView.bounds) - 19 &&
            NSMaxX(status) < NSMinX(selection) &&
            NSMaxX(selection) <= NSWidth(app.reviewModeView.bounds) - 19 &&
            NSMinY(status) > NSMaxY(all) && NSMaxY(status) < NSMinY(app.scrollView.frame),
            [NSString stringWithFormat:@"one action row fits without overlap below the status row. "
                "Add=%@, Remove=%@, Settings=%@, Analyze=%@/%@, Normalize=%@/%@, Status=%@, Selection=%@",
                NSStringFromRect(add), NSStringFromRect(remove), NSStringFromRect(settings),
                NSStringFromRect(analyzeSelected), NSStringFromRect(analyzeAll), NSStringFromRect(selected),
                NSStringFromRect(all), NSStringFromRect(status), NSStringFromRect(selection)]);
    }
    BOOL sawAnalyzeSelected = NO, sawSelected = NO, sawAnalyzeAll = NO, sawAllAfterSelected = NO;
    NSView *focusView = app.addMoreBtn.nextKeyView;
    for (NSUInteger step = 0; focusView && step < 80; step++, focusView = focusView.nextKeyView) {
        if (focusView == app.dryRunSelectedBtn || [focusView isDescendantOf:app.dryRunSelectedBtn]) sawAnalyzeSelected = YES;
        if (sawAnalyzeSelected && (focusView == app.applySelectedBtn || [focusView isDescendantOf:app.applySelectedBtn])) sawSelected = YES;
        if (sawSelected && (focusView == app.dryRunBtn || [focusView isDescendantOf:app.dryRunBtn])) sawAnalyzeAll = YES;
        if (sawAnalyzeAll && (focusView == app.applyBtn || [focusView isDescendantOf:app.applyBtn])) {
            sawAllAfterSelected = YES;
            break;
        }
    }
    Check(sawAllAfterSelected && [app.applyBtn.keyEquivalent isEqual:@"\r"] &&
        app.applySelectedBtn.accessibilityHelp.length > 0 &&
        app.dryRunSelectedBtn.accessibilityHelp.length > 0 && [app.dryRunBtn.keyEquivalent isEqual:@"r"], @"keyboard order and accessibility include both actions");
    [app setBusy:YES];
    SaveWindowImage(app, [root stringByAppendingPathComponent:@"selected-cancel.png"]);
    [app setBusy:NO];
    [app.targetDefaults removePersistentDomainForName:suite];
    [app.window close];
    return subsetRequest;
}

static void TestMeasurementColumns(NSString *root) {
    TestDelegate *app = [TestDelegate new];
    [app buildWindow];
    FileEntry *entry = [FileEntry withPath:[root stringByAppendingPathComponent:@"measurement-fixture.mp3"]];
    entry.status = @"READY";
    entry.lufs = @"-14.00";
    entry.truePeak = @"-1.25";
    entry.gain = @"+3.00";
    app.fileList = [NSMutableArray arrayWithObject:entry];
    [app rebuildPathIndex];
    [app switchToReviewMode];
    Check([app.tableView tableColumnWithIdentifier:@"name"].width == 175,
        @"measurement layout preserves the filename width");
    NSTableColumn *truePeakColumn = [app.tableView tableColumnWithIdentifier:@"truePeak"];
    NSDictionary<NSString *, NSString *> *displayedPeaks = @{@"1.60": @"+1.60", @"0.00": @"+0.00",
        @"-1.25": @"−1.25", @"": @""};
    for (NSString *stored in displayedPeaks) {
        entry.truePeak = stored;
        Check([[app tableView:app.tableView objectValueForTableColumn:truePeakColumn row:0] isEqual:displayedPeaks[stored]] &&
            [entry.truePeak isEqual:stored], @"true peak displays its sign without changing the stored value");
    }
    entry.truePeak = @"-1.25";
    // Check rendered text bounds, including values wider than typical audio results.
    for (NSString *identifier in @[@"lufs", @"truePeak", @"gain"]) {
        NSTableColumn *column = [app.tableView tableColumnWithIdentifier:identifier];
        Check(column.width >= column.headerCell.cellSize.width, @"measurement heading fits its column");
        NSArray<NSString *> *values = [identifier isEqual:@"gain"] ? @[@"+45.00", @"-45.00", @"+0.00"] :
            @[@"-999.99", @"-14.00", @"+0.00"];
        for (NSString *value in values) {
            NSTextFieldCell *cell = [column.dataCell copy];
            cell.stringValue = value;
            Check(column.width >= cell.cellSize.width, @"formatted measurement fits its column");
        }
    }
    for (NSNumber *dark in @[@NO, @YES]) {
        app.window.appearance = [NSAppearance appearanceNamed:dark.boolValue ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
        NSSize minimum = app.window.minSize;
        [app.window setFrame:NSMakeRect(100, 100, minimum.width, minimum.height) display:YES];
        SaveWindowImage(app, [root stringByAppendingPathComponent:dark.boolValue ? @"measurement-minimum-dark.png" : @"measurement-minimum.png"]);
        NSTableColumn *status = [app.tableView tableColumnWithIdentifier:@"status"];
        NSRect visibleStatus = NSIntersectionRect([app.tableView rectOfColumn:4], app.tableView.visibleRect);
        NSTextFieldCell *cell = [status.dataCell copy];
        cell.stringValue = @"Ready";
        Check(NSWidth(visibleStatus) >= MAX(status.headerCell.cellSize.width, cell.cellSize.width) + 2,
            @"Status heading and Ready fit without scrolling at minimum window size");
    }
    [app.window close];
}

static void TestListPresentation(NSString *root) {
    TestDelegate *app = [TestDelegate new];
    [app buildWindow];
    DropOverlayView *overlay = app.reviewModeView.dropOverlay;
    Check(!overlay.hidden && overlay.emptyState && app.filterControl.hidden && app.statusRow.hidden &&
        !app.statusLabel.stringValue.length && app.window.initialFirstResponder == app.tableView,
        @"the empty list is the only instruction and launch focus starts in the list");
    Check(overlay.addButton.target == app && overlay.addButton.action == @selector(addMoreFiles:) &&
        [overlay.addButton.title isEqual:@"Add Files…"] && [app.addMoreBtn.accessibilityLabel isEqual:@"Add Files"],
        @"empty state and toolbar both name Add Files");
    [app commitImportedPaths:@[[root stringByAppendingPathComponent:@"presentation.mp3"]]];
    FileEntry *entry = app.fileList.firstObject;
    entry.status = @"FAILED";
    entry.lufs = @"-14.00";
    entry.gain = @"+3.00";
    entry.reason = @"Audio probe failed.\nSecond line.";
    [app updateFilteredFileList];
    Check(overlay.hidden && !overlay.emptyState && !app.filterControl.hidden && !app.statusRow.hidden,
        @"a populated list shows its controls");
    NSTableColumn *lufs = [app.tableView tableColumnWithIdentifier:@"lufs"];
    NSTableColumn *gain = [app.tableView tableColumnWithIdentifier:@"gain"];
    NSTableColumn *status = [app.tableView tableColumnWithIdentifier:@"status"];
    Check([[app tableView:app.tableView objectValueForTableColumn:lufs row:0] isEqual:@"−14.00"] &&
        [[app tableView:app.tableView objectValueForTableColumn:gain row:0] isEqual:@"+3.00"] &&
        [entry.lufs isEqual:@"-14.00"] && [(NSTextFieldCell *)lufs.dataCell alignment] == NSTextAlignmentRight,
        @"measurements display a true minus sign, right-aligned, without changing stored values");
    NSCell *cell = [status.dataCell copy];
    [app tableView:app.tableView willDisplayCell:cell forTableColumn:status row:0];
    Check([cell.representedObject isEqual:@[@"FAILED", @"Failed", @"Audio probe failed. Second line."]],
        @"status cell shows its label and a one-line reason");

    entry.reason = @"Short.";
    [app updateFilteredFileList];
    [app.window setFrame:[app.window frameRectForContentRect:NSMakeRect(100, 100, 720, 500)] display:YES];
    [app.window layoutIfNeeded];
    CGFloat clip = NSWidth(app.scrollView.contentView.bounds);
    CGFloat columns = app.tableView.intercellSpacing.width * app.tableView.numberOfColumns;
    for (NSTableColumn *column in app.tableView.tableColumns) columns += column.width;
    Check(fabs(columns - clip) < 1, [NSString stringWithFormat:@"Status fills the list: %.1f of %.1f", columns, clip]);
    Check(NSWidth(app.tableView.frame) <= NSWidth(app.scrollView.contentView.bounds) + 1,
        @"short status text does not scroll");
    entry.reason = [@"Long reason " stringByPaddingToLength:400 withString:@"x" startingAtIndex:0];
    [app updateFilteredFileList];
    [app.window layoutIfNeeded];
    CGFloat longWidth = status.width;
    Check(longWidth >= [app statusWidthForEntry:entry] &&
        NSWidth(app.tableView.frame) > NSWidth(app.scrollView.contentView.bounds),
        @"long status text widens Status so the list scrolls horizontally");
    [app.window setFrame:[app.window frameRectForContentRect:NSMakeRect(100, 100, 680, 500)] display:YES];
    [app.window layoutIfNeeded];
    Check(status.width == longWidth, @"a window resize keeps the full status width");
    entry.reason = @"Short.";
    [app updateFilteredFileList];
    [app.window layoutIfNeeded];
    columns = app.tableView.intercellSpacing.width * app.tableView.numberOfColumns;
    for (NSTableColumn *column in app.tableView.tableColumns) columns += column.width;
    Check(fabs(columns - NSWidth(app.scrollView.contentView.bounds)) < 1,
        @"Status returns to filling the list when its text gets shorter");

    NSMenuItem *normalizeAll = [[NSMenuItem alloc] initWithTitle:@"Normalize All" action:@selector(performApply:)
        keyEquivalent:@""];
    NSMenuItem *remove = [[NSMenuItem alloc] initWithTitle:@"Remove" action:@selector(removeSelected:) keyEquivalent:@""];
    Check(![app validateMenuItem:normalizeAll] && ![app validateMenuItem:remove],
        @"menu commands follow disabled buttons and an empty selection");
    entry.status = @"READY";
    app.dryRunDone = YES;
    [app updateFilteredFileList];
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    Check([app validateMenuItem:normalizeAll] && [app validateMenuItem:remove] &&
        [app.selectionLabel.stringValue isEqual:@"1 selected, 1 ready"], @"menu commands follow enabled buttons");
    [app.tableView deselectAll:nil];
    Check(!app.selectionLabel.stringValue.length, @"selection count hides without a selection");

    [app showSettings:nil];
    Check(app.settingsNotificationsCheckbox.state == NSControlStateValueOff && app.settingsWindow,
        @"settings shows the notification choice");
    [app.window endSheet:app.settingsWindow];
    app.settingsWindow = nil;
    [app showHelp:nil];
    Check(app.helpWindow != nil, @"Help opens as a sheet");
    [app.window endSheet:app.helpWindow];
    [app.window close];
}

static void TestCopyPresentation(NSString *root) {
    Check([LUFSpotJoinSentences(@"Done.", @"Next.") isEqual:@"Done. Next."] &&
        [LUFSpotJoinSentences(@"Done", @"Next.") isEqual:@"Done. Next."] &&
        [LUFSpotJoinSentences(nil, @"Next.") isEqual:@"Next."] &&
        [LUFSpotJoinSentences(@"Done?", nil) isEqual:@"Done?"], @"summary joins preserve punctuation and omit empty parts");
    Check([LUFSpotErrorWithDiagnostics(@"File unreadable", @"worker failure: File unreadable\nFile unreadable\nMore detail\nMore detail\n")
        isEqual:@"File unreadable\n\nMore detail"], @"errors omit repeated worker text and retain distinct diagnostics");
    Check([LUFSpotErrorWithDiagnostics(@"File unreadable\nMore detail", @"worker failure: File unreadable\nMore detail\nFile\n")
        isEqual:@"File unreadable\nMore detail\n\nFile"], @"multiline errors deduplicate whole lines without removing partial matches");
    TestDelegate *app = [TestDelegate new];
    [app buildWindow];
    FileEntry *entry = [FileEntry withPath:[root stringByAppendingPathComponent:@"copy-fixture.mp3"]];
    entry.status = @"CAP_NORMAL";
    entry.reason = @"No gain step fits.";
    entry.warnings = entry.reason;
    app.fileList = [NSMutableArray arrayWithObject:entry];
    [app rebuildPathIndex];
    [app switchToReviewMode];
    Check([app.window.title isEqual:@"LUFSpot — 1 file"], @"single-file title preserves the requested em dash");
    NSTableColumn *status = [app.tableView tableColumnWithIdentifier:@"status"];
    NSTableColumn *gain = [app.tableView tableColumnWithIdentifier:@"gain"];
    NSRect cellRect = NSZeroRect;
    NSCell *cell = [NSCell new];
    NSString *tooltip = [app tableView:app.tableView toolTipForCell:cell rect:&cellRect tableColumn:status row:0 mouseLocation:NSZeroPoint];
    Check([tooltip isEqual:@"Boost unavailable\nNo gain step fits."], @"status tooltip deduplicates explanations");
    Check([[app tableView:app.tableView toolTipForCell:cell rect:&cellRect tableColumn:gain row:0 mouseLocation:NSZeroPoint]
        isEqual:entry.reason], @"other columns omit status and duplicate explanation");
    app.dryRunDone = YES;
    [app updateStatusForCount];
    Check([app.statusLabel.stringValue isEqual:@"1 file. 1 unable to boost"], @"whole-list summary omits zero groups and avoids a safety claim");
    UseRequest(app, @"analyze", @[entry.path]);
    [app handleProgressLine:@{@"current": @1, @"total": @2, @"file": @"completed.mp3"}];
    Check([app.statusLabel.stringValue isEqual:@"Analyzed 1 of 2: completed.mp3"], @"analysis progress reports completed work");
    UseRequest(app, @"normalize", @[entry.path]);
    [app handleProgressLine:@{@"current": @1, @"total": @2, @"file": @"completed.mp3"}];
    Check([app.statusLabel.stringValue hasPrefix:@"Processed 1 of 2:"], @"normalization progress reports completed work");
    app.worker.unprocessedPaths = [NSSet setWithObject:entry.path];
    Check([[app unprocessedBatchSummary] hasPrefix:@"1 file was not processed."], @"unprocessed summary uses singular grammar");
    app.worker.statuses[entry.path] = @"FAILED";
    UNNotificationContent *notice = [app analysisCompletionNotificationContent];
    Check([notice.title isEqual:@"Analysis finished with errors"] && [notice.body isEqual:@"1 file: 1 failed"],
        @"analysis notification names failures and uses contextual counts");
    app.applyDone = YES;
    app.lastApplySummary = nil;
    [app updateStatusForCount];
    Check([app.statusLabel.stringValue isEqual:@"Normalization finished."],
        @"completion omits a zero ready count and a redundant done suffix");
    app.lastApplySummary = @"1 normalized";
    [app updateStatusForCount];
    Check([app.statusLabel.stringValue isEqual:@"Normalization finished. 1 normalized"],
        @"completion summary omits a zero ready count");
    [app showSettings:nil];
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    [app.settingsWindow.contentView layoutSubtreeIfNeeded];
    NSRect settingsChoice = [app.settingsWindow.contentView
        convertRect:[app.settingsNotificationsCheckbox alignmentRectForFrame:app.settingsNotificationsCheckbox.frame]
        fromView:app.settingsNotificationsCheckbox.superview];
    Check(NSContainsRect(app.settingsWindow.contentView.bounds, settingsChoice), @"settings choice fits the sheet");
    app.settingsWindow.contentView.wantsLayer = YES;
    [app.settingsWindow.contentView.effectiveAppearance performAsCurrentDrawingAppearance:^{
        app.settingsWindow.contentView.layer.backgroundColor = NSColor.windowBackgroundColor.CGColor;
    }];
    NSBitmapImageRep *image = [app.settingsWindow.contentView bitmapImageRepForCachingDisplayInRect:app.settingsWindow.contentView.bounds];
    [app.settingsWindow.contentView cacheDisplayInRect:app.settingsWindow.contentView.bounds toBitmapImageRep:image];
    Check([[image representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
        writeToFile:[root stringByAppendingPathComponent:@"copy-settings.png"] atomically:YES], @"save settings copy for visual review");
    [app.window endSheet:app.settingsWindow];
    [app.settingsWindow close];
    app.settingsWindow = nil;

    // Old output folders are ordinary folders. Unfinished candidates are never listed.
    NSArray<NSString *> *folders = @[@"LUFSpot Normalized Audio", @"Normalized Audio", @".track.lufspot_tmp"];
    NSString *imports = [root stringByAppendingPathComponent:@"imports"];
    NSMutableArray<NSString *> *files = [NSMutableArray array];
    for (NSString *name in folders) {
        NSString *folder = [imports stringByAppendingPathComponent:name];
        [[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *file = [folder stringByAppendingPathComponent:@"track.mp3"];
        [@"fixture" writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [files addObject:[app canonicalInputPath:file]];
    }
    for (NSArray<NSString *> *dropped in @[@[imports], files]) {
        app.fileList = [NSMutableArray array];
        app.pathSet = [NSMutableSet set];
        app.fileIdentitySet = [NSMutableSet set];
        app.importCompletions = 0;
        [app addFiles:dropped];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2];
        while (!app.importCompletions && deadline.timeIntervalSinceNow > 0)
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        Check([[NSSet setWithArray:[app.fileList valueForKey:@"path"]] isEqual:
            [NSSet setWithArray:[files subarrayWithRange:NSMakeRange(0, 2)]]],
            @"folder and file imports list old output folders and skip unfinished candidates");
    }
    NSString *album = [root stringByAppendingPathComponent:@"Sorted Album"];
    [[NSFileManager defaultManager] createDirectoryAtPath:[album stringByAppendingPathComponent:@"Disc 2"]
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSArray *names = @[@"2 Beta.mp3", @"10 alpha.mp3", @"11 Gamma.mp3", @"Disc 2/1 Delta.mp3", @"Echo.mp3"];
    for (NSString *name in names.reverseObjectEnumerator)
        [NSData.data writeToFile:[album stringByAppendingPathComponent:name] atomically:NO];
    NSUInteger listed = app.fileList.count;
    app.importCompletions = 0;
    [app addFiles:@[album]];
    NSDate *sortDeadline = [NSDate dateWithTimeIntervalSinceNow:2];
    while (!app.importCompletions && sortDeadline.timeIntervalSinceNow > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    NSArray *added = [[app.fileList subarrayWithRange:NSMakeRange(listed, app.fileList.count - listed)] valueForKey:@"path"];
    NSMutableArray *expected = [NSMutableArray array];
    for (NSString *name in names) [expected addObject:[app canonicalInputPath:[album stringByAppendingPathComponent:name]]];
    Check([added isEqual:expected], @"a folder's tracks are listed by name in Finder order");
    [app.window close];
}

static NSDictionary *TestRestore(NSString *root) {
    TestDelegate *app = [TestDelegate new];
    NSString *suite = [root stringByAppendingPathComponent:@"LUFSpotRestoreTests"];
    app.targetDefaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
    [app buildWindow];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSMutableDictionary *cache = [NSMutableDictionary dictionary];
    for (NSString *name in @[@"changed", @"never-changed", @"unanalyzed", @"ready"]) {
        NSString *path = [root stringByAppendingFormat:@"/restore-%@.mp3", name];
        [name writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        path = [app canonicalInputPath:path];
        [paths addObject:path];
        char resolved[PATH_MAX];
        Check(realpath(path.fileSystemRepresentation, resolved) != NULL, @"resolve restore fixture");
        cache[path] = @{@"fingerprint": @{@"canonical_path": [NSString stringWithUTF8String:resolved], @"size": @1, @"mtime_ns": @1,
            @"sha256": @"0000000000000000000000000000000000000000000000000000000000000000"},
            @"analysis": @{@"ok": @YES, @"integrated_lufs": @(-14), @"true_peak_dbtp": @(-3), @"probe_info": @{}}};
    }
    [app commitImportedPaths:paths];
    app.analysisCache = [@{@"version": @1, @"entries": cache} mutableCopy];
    [app performDryRun:nil];
    [app handleFileDone:@{@"row": @{@"input_path": paths[0], @"status": @"READY", @"can_restore": @YES}}];
    [app handleFileDone:@{@"row": @{@"input_path": paths[1], @"status": @"NORMAL", @"can_restore": @NO}}];
    [app handleFileDone:@{@"row": @{@"input_path": paths[3], @"status": @"READY", @"can_restore": @YES}}];
    app.analysisCache[@"entries"] = cache;
    [app handleDryRunResult];
    [app setBusy:NO];

    // The row menu needs a pointer, so the File menu is the keyboard's way in.
    [app buildMenu];
    NSMenuItem *restore = MenuItemWithAction(NSApp.mainMenu.itemArray[1].submenu, @selector(restoreSelected:));
    Check([restore.title isEqual:@"Restore Original"], @"the File menu has Restore Original");
    Check(![app validateMenuItem:restore], @"Restore Original needs a selection");
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:1] byExtendingSelection:NO];
    NSUInteger launches = app.launchCount;
    [app restoreSelected:nil];
    Check(![app validateMenuItem:restore] && app.launchCount == launches,
        @"Restore Original is unavailable for a file with nothing to undo");
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:2] byExtendingSelection:NO];
    Check([app validateMenuItem:restore], @"a file that was not analyzed may be restorable");

    // An invalid target blocks Normalize, but restoring has no target.
    app.targetField.stringValue = @"bad";
    [app updateTargetValidation];
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, 3)] byExtendingSelection:NO];
    Check([app validateMenuItem:restore], @"Restore Original does not depend on the target");
    [app showHelp:nil];
    Check(app.window.attachedSheet && ![app validateMenuItem:restore], @"Restore Original waits while a sheet is open");
    [app.window endSheet:app.window.attachedSheet];
    Check(!app.window.attachedSheet && [app validateMenuItem:restore], @"Restore Original returns when the sheet closes");
    [NSApp sendAction:restore.action to:restore.target ?: app from:restore];
    Check([app.capturedRequest[@"operation"] isEqual:@"restore"] && !app.capturedRequest[@"target_lufs"] &&
        [app.capturedRequest[@"paths"] isEqual:@[paths[0], paths[2]]] && !app.worker.analyzing,
        @"restore requests only restorable selected files and no target");
    Check(![app validateMenuItem:restore] && [app.statusLabel.stringValue isEqual:@"Restoring files…"],
        @"a running restore blocks another one");

    NSDictionary *restoreRequest = app.capturedRequest;

    // Replacing a file gives it a new identity, as the worker's atomic rename does.
    id oldIdentity = app.fileList[0].fileIdentity;
    [@"restored" writeToFile:paths[0] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [app handleFileDone:@{@"row": @{@"input_path": paths[0], @"status": @"RESTORED", @"can_restore": @NO,
        @"original_lufs": @"-14.00", @"original_tp": @"-3.00", @"actual_mp3_gain_db": @"+3.01",
        @"resulting_lufs": @"-10.99", @"resulting_tp": @"0.01"}}];
    [app handleFileDone:@{@"row": @{@"input_path": paths[2], @"status": @"FAILED", @"can_restore": @NO,
        @"warnings": @"The file is locked. Unlock it in Finder, then try again."}}];
    Check([[app completionNotificationContent:@"1 restored, 1 failed"].title isEqual:@"Restore finished with errors"],
        @"the notification names the restore");
    app.lastApplySummary = @"2 files processed, 1 restored, 1 failed";
    [app showResult:app.lastApplySummary];
    [app setBusy:NO];
    FileEntry *restored = app.fileList[0];
    Check([LUFSpotStatusLabel(restored.status) isEqual:@"Restored"] && [restored.lufs isEqual:@"-10.99"] &&
        !restored.analyzed && !app.analysisCache[@"entries"][paths[0]] &&
        [[app readyInputPathsSelectedOnly:NO] isEqual:@[paths[3]]],
        @"a restored row needs analysis again and cannot be normalized from its earlier preview");
    Check([app.statusLabel.stringValue isEqual:
        @"Restore finished. 1 ready remaining. 2 files processed, 1 restored, 1 failed"], @"the summary names the restore");
    Check(![restored.fileIdentity isEqual:oldIdentity] && ![app.fileIdentitySet containsObject:oldIdentity] &&
        [app alreadyHasFile:paths[0]] && app.fileIdentitySet.count == 4,
        @"duplicate detection follows the replaced file");
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    Check(![app validateMenuItem:restore], @"a restored file has nothing more to undo");
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:2] byExtendingSelection:NO];
    Check([app validateMenuItem:restore], @"a failed restore can be retried");

    // A cancelled restore keeps finished rows and forgets what it knew about the rest.
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(2, 2)] byExtendingSelection:NO];
    [app restoreSelected:nil];
    [app handleFileDone:@{@"row": @{@"input_path": paths[2], @"status": @"RESTORED", @"can_restore": @NO}}];
    [app cancelCompleted];
    [app setBusy:NO];
    Check([app.statusLabel.stringValue isEqual:@"Restore cancelled. 1 restored. 0 ready remaining."] &&
        !app.fileList[3].status.length && !app.fileList[3].nothingToRestore &&
        [app.fileList[3].reason isEqual:@"Try restoring this track again."],
        @"cancelling a restore reports finished files and invalidates the rest");
    app.worker.unprocessedPaths = [NSSet setWithObject:paths[3]];
    Check([[app unprocessedBatchSummary] isEqual:@"1 file was not processed. Try restoring again."],
        @"an incomplete restore does not ask for analysis");
    [app.targetDefaults removePersistentDomainForName:suite];
    [app.window close];
    return restoreRequest;
}

// Renders into memory, so these tests make no sound and need no audio output.
@interface SilentPlayer : LUFSpotPlayer
@property (nonatomic, assign) BOOL refusesToStart;
@end
@implementation SilentPlayer
- (AVAudioEngine *)newEngine {
    AVAudioEngine *engine = [AVAudioEngine new];
    Check([engine enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline
        format:self.file.processingFormat maximumFrameCount:4096 error:nil], @"offline audio engine");
    return engine;
}
// Offline rendering never reports audio as played back.
- (AVAudioPlayerNodeCompletionCallbackType)completionType { return AVAudioPlayerNodeCompletionDataRendered; }
- (BOOL)play:(NSError **)error { return !self.refusesToStart && [super play:error]; }
// Renders about this much audio and returns its level in dB. Reports the largest step between samples.
- (double)render:(NSTimeInterval)seconds step:(float *)step {
    AVAudioFormat *format = self.engine.manualRenderingFormat;
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:4096];
    double sum = 0;
    NSUInteger frames = 0;
    float previous = NAN;
    while (frames < seconds * format.sampleRate) {
        Check([self.engine renderOffline:4096 toBuffer:buffer error:nil] == AVAudioEngineManualRenderingStatusSuccess, @"render audio");
        for (AVAudioFrameCount i = 0; i < buffer.frameLength; i++) {
            float sample = buffer.floatChannelData[0][i];
            sum += sample * sample;
            if (step && !isnan(previous)) *step = MAX(*step, fabsf(sample - previous));
            previous = sample;
        }
        frames += buffer.frameLength;
    }
    return 10 * log10(sum / frames);
}
@end

@interface PlaybackDelegate : TestDelegate
@property (nonatomic, copy) NSString *alertTitle;
@property (nonatomic, assign) BOOL refusesToStart;
@end
@implementation PlaybackDelegate
- (LUFSpotPlayer *)newPlayerWithURL:(NSURL *)url error:(NSError **)error {
    SilentPlayer *player = [[SilentPlayer alloc] initWithURL:url error:error];
    player.refusesToStart = self.refusesToStart;
    return player;
}
- (void)alertWithTitle:(NSString *)title message:(NSString *)message style:(NSAlertStyle)style {
    (void)message; (void)style;
    self.alertTitle = title;
}
@end

static NSInteger clickedTestRow = -1;
@interface ClickedTableView : LUFSpotTableView
@end
@implementation ClickedTableView
- (NSInteger)clickedRow { return clickedTestRow; }
@end

static NSMenuItem *PlayItemForRow(TestDelegate *app, NSInteger row) {
    NSRect cell = [app.tableView frameOfCellAtColumn:0 row:row];
    NSPoint point = [app.tableView convertPoint:NSMakePoint(NSMidX(cell), NSMidY(cell)) toView:nil];
    NSMenu *menu = [app tableView:app.tableView menuForEvent:[NSEvent mouseEventWithType:NSEventTypeRightMouseDown
        location:point modifierFlags:0 timestamp:0 windowNumber:app.window.windowNumber context:nil eventNumber:0
        clickCount:1 pressure:1]];
    NSMenuItem *item = menu.itemArray.firstObject;
    Check([app validateMenuItem:item], @"Play is available for a clicked track");
    return item;
}

static NSString *HintText(AppDelegate *app) {
    return ((NSTextField *)app.versionHint.contentViewController.view.subviews.firstObject).stringValue;
}

static NSEvent *KeyPress(NSString *characters, NSTimeInterval time) {
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0
        timestamp:time windowNumber:0 context:nil characters:characters
        charactersIgnoringModifiers:characters isARepeat:NO keyCode:0];
}

static void PressListKey(TestDelegate *app, NSString *characters, NSTimeInterval time) {
    [app.tableView keyDown:KeyPress(characters, time)];
}

static NSString *WriteTone(NSString *root, NSString *name, NSTimeInterval seconds, float amplitude) {
    NSString *path = [root stringByAppendingPathComponent:name];
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100 channels:1];
    AVAudioFile *file = [[AVAudioFile alloc] initForWriting:[NSURL fileURLWithPath:path] settings:@{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @44100, AVNumberOfChannelsKey: @1,
        AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES, AVAudioFileTypeKey: @(kAudioFileWAVEType)} error:nil];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format
        frameCapacity:(AVAudioFrameCount)(seconds * 44100)];
    buffer.frameLength = buffer.frameCapacity;
    for (AVAudioFrameCount i = 0; i < buffer.frameLength; i++)
        buffer.floatChannelData[0][i] = amplitude * (float)sin(2 * M_PI * 100 * i / 44100);
    Check([file writeFromBuffer:buffer error:nil], @"write tone");
    return path;
}

static void TestPlayback(NSString *root) {
    const double exactStep = 20 * log10(2) / 4;
    NSString *directory = [root stringByAppendingPathComponent:@"playback"];
    [NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    PlaybackDelegate *app = [PlaybackDelegate new];
    app.targetDefaults = [[NSUserDefaults alloc] initWithSuiteName:[root stringByAppendingPathComponent:@"LUFSpotPlaybackTests"]];
    [app buildWindow];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    // Importing would refuse WAV files, but the player treats them like MP3s.
    for (NSString *name in @[@"Clover.wav", @"Long Grass.wav", @"Long Tide.wav", @"Ferry.wav"])
        [paths addObject:[app canonicalInputPath:WriteTone(directory, name, 4, 0.01f)]];
    [paths addObject:[directory stringByAppendingPathComponent:@"Missing.mp3"]];
    [app commitImportedPaths:paths];

    // Before analysis there is one version to play.
    NSTimeInterval now = 100;
    PressListKey(app, @" ", now);
    Check(!app.playerEntry && !app.openPlayerBtn.enabled &&
        [app.openPlayerBtn.toolTip isEqual:@"Select a track to play."], @"playing needs a selected track");
    SelectPaths(app, @[paths[0]]);
    [app.window makeFirstResponder:app.openPlayerBtn];
    BOOL focused = app.window.firstResponder == app.openPlayerBtn;
    [app.openPlayerBtn performClick:nil];
    Check(app.playerEntry == app.fileList[0] && app.player.playing, @"the play button plays the selected track");
    Check(!focused || app.window.firstResponder == app.playBtn, @"keyboard focus moves to the button that replaces Play");
    [app closePlayer:nil];
    PressListKey(app, @" ", now += 2);
    Check(app.player.playing && !app.playerRow.hidden && app.statusRow.hidden && app.player.gain == 0 &&
        !app.versionControl.enabled && app.versionControl.selectedSegment == -1 && [app.playerLevelLabel.stringValue isEqual:@"__._ LUFS"] &&
        [app.playerLevelLabel.accessibilityValue isEqual:@"Not measured"],
        @"an unanalyzed track plays as it is");
    PressListKey(app, @"\uF703", now += 2);
    Check(!app.prefersAfter && app.versionHint.shown && [HintText(app) isEqual:@"Analyze this track to hear After."],
        @"trying After explains that the track needs analysis");
    PressListKey(app, @"\x1b", now += 2);
    Check(!app.versionHint.shown && app.playerEntry, @"Escape closes the message before the player");

    // Analyzing keeps the track playing, and moves its progress to the title.
    app.prefersAfter = YES;
    SilentPlayer *player = (SilentPlayer *)app.player;
    [app performDryRun:nil];
    Check(app.player == player && player.playing && [app.window.title isEqual:@"LUFSpot \u2014 Analyzing files\u2026"],
        @"analyzing keeps the track playing");
    Check([app.versionControl.accessibilityHelp isEqual:@"This track is being analyzed."],
        @"starting an analysis updates why After is unavailable");
    PressListKey(app, @"\uF703", now += 2);
    [app setBusy:NO];
    Check(!app.versionHint && [app.versionControl.accessibilityHelp isEqual:@"Analyze this track to hear After."],
        @"an analysis that ends early updates why After is unavailable");
    [app performDryRun:nil];
    UseRequest(app, @"analyze", paths);
    [app handleProgressLine:@{@"current": @1, @"total": @5, @"path": paths[1]}];
    Check([app.window.title isEqual:@"LUFSpot \u2014 Analyzed 1 of 5"], @"the title shows progress while the player is open");
    PressListKey(app, @"\uF703", now += 2);
    Check([HintText(app) isEqual:@"This track is being analyzed."], @"trying After explains that analysis is running");
    PressListKey(app, @"\x1b", now += 2);
    NSArray<NSArray<NSString *> *> *results = @[@[@"READY", @"+6.00"], @[@"NORMAL", @"+0.00"],
        @[@"NORMAL", @"+0.00"], @[@"READY", @"+45.00"], @[@"READY", @"+6.00"]];
    [results enumerateObjectsUsingBlock:^(NSArray<NSString *> *result, NSUInteger i, BOOL *stop) {
        (void)stop;
        [app handleFileDone:@{@"row": @{@"input_path": paths[i], @"status": result[0], @"original_lufs": @"-20.00",
            @"original_tp": @"-9.00", @"actual_mp3_gain_db": result[1], @"can_restore": @(i == 2)}}];
        if (i == 0) Check(app.versionControl.enabled && app.versionControl.selectedSegment == 0 && player.gain == 0,
            @"After becomes available without changing what plays");
    }];
    [app closePlayer:nil];
    Check([app.window.title isEqual:@"LUFSpot \u2014 5 files"] && !app.statusRow.hidden, @"closing the player returns progress to the footer");
    PressListKey(app, @" ", now += 2);
    Check(app.player.playing, @"a track can start during an analysis");
    [app handleDryRunResult];
    app.worker = nil;
    [app setBusy:NO];
    Check(app.player.playing && [app.window.title isEqual:@"LUFSpot \u2014 5 files"], @"the title returns after an analysis");

    // A run that replaces files stops playback, and nothing plays until it ends.
    [app changeFilesAtPaths:@[paths[0]] operation:@"normalize" progress:@"Normalizing files\u2026"];
    Check(!app.playerEntry && app.playerRow.hidden && !app.statusRow.hidden, @"normalizing closes the player");
    Check(!app.openPlayerBtn.enabled, @"the play button is unavailable while files are replaced");
    PressListKey(app, @" ", now += 2);
    [app togglePlayback:nil];
    Check(!app.playerEntry, @"nothing plays while files are replaced");
    app.worker = nil;
    [app setBusy:NO];
    Check(app.openPlayerBtn.enabled, @"the play button returns after a run");

    // Before and After differ by the exact gain, at the same place in the track.
    PressListKey(app, @" ", now += 2);
    player = (SilentPlayer *)app.player;
    Check(player.position == 0 && app.versionControl.selectedSegment == 0 &&
        [app.playerLevelLabel.stringValue isEqual:@"−20.0 LUFS"] &&
        [app.playerLevelLabel.accessibilityValue isEqual:@"−20.0 LUFS"], @"a track starts at the beginning with Before");
    float step = 0;
    double before = [player render:0.5 step:&step];
    NSTimeInterval position = player.position;
    Check(fabs(position - 0.5) < 0.1, @"position follows playback");
    PressListKey(app, @"\uF703", now += 2);
    Check(app.player == player && player.playing && fabs(player.position - position) < 0.001 &&
        app.versionControl.selectedSegment == 1 && [app.playerLevelLabel.stringValue isEqual:@"−14.0 LUFS"],
        @"switching to After keeps the place in the track");
    float switched = 0;
    [player render:0.2 step:&switched];
    Check(switched < step * 2.2, @"switching makes no click");
    Check(fabs([player render:0.5 step:NULL] - before - 4 * exactStep) < 0.05, @"After plays at the exact planned gain");
    app.versionControl.selectedSegment = 0;
    [app versionChanged:app.versionControl];
    [player render:0.2 step:NULL];
    Check(fabs([player render:0.5 step:NULL] - before) < 0.05, @"Before returns to the level of the file");

    // Pause keeps the place. Seeking works during playback and while paused.
    PressListKey(app, @" ", now += 2);
    position = player.position;
    Check(!player.playing && position > 1.5 && app.playerEntry && [app.playBtn.accessibilityLabel isEqual:@"Play"], @"Space pauses");
    app.waveformView.onSeek(1);
    Check(!player.playing && fabs(player.position - 1) < 0.001, @"seeking keeps a paused track paused");
    PressListKey(app, @" ", now += 2);
    app.waveformView.onSeek(3);
    Check(player.playing && fabs(player.position - 3) < 0.001, @"seeking keeps a playing track playing");
    [player render:1.3 step:NULL];
    Check(WaitUntil(2, ^{ return (BOOL)!player.playing; }) && player.position == 0 && app.playerEntry &&
        [app.playBtn.accessibilityLabel isEqual:@"Play"], @"the end of a track returns to its beginning");
    Check(WaitUntil(2, ^{ return (BOOL)(app.waveformView.waveform.peaks[LUFSpotWaveformPeaks - 1] > 0.009f); }) &&
        fabsf(app.waveformView.waveform.peaks[0] - 0.01f) < 0.001f, @"the waveform covers the whole track");

    // Dragging moves the time, and seeking to the end finishes the track.
    app.waveformView.dragging = YES;
    [app.waveformView trackMouse:[NSEvent mouseEventWithType:NSEventTypeLeftMouseDragged
        location:[app.waveformView convertPoint:NSMakePoint(NSMidX(app.waveformView.bounds) + 1, 5) toView:nil]
        modifierFlags:0 timestamp:0 windowNumber:app.window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1]];
    Check(!player.playing && [app.playerTimeLabel.stringValue isEqual:@"0:02"], @"the time follows a drag while paused");
    app.waveformView.dragging = NO;
    PressListKey(app, @" ", now += 2);
    app.waveformView.onSeek(player.duration);
    Check(!player.playing && player.position == 0 && [app.playBtn.accessibilityLabel isEqual:@"Play"],
        @"seeking to the end finishes the track");

    // The engine has already stopped when it reports a change of audio output.
    app.waveformView.onSeek(1);
    PressListKey(app, @" ", now += 2);
    [player render:1 step:NULL];
    position = player.position;
    [player.engine stop];
    [NSNotificationCenter.defaultCenter postNotificationName:AVAudioEngineConfigurationChangeNotification object:player.engine];
    Check(WaitUntil(2, ^{ return (BOOL)!player.playing; }) && position > 1.9 && fabs(player.position - position) < 0.001 &&
        [app.playBtn.accessibilityLabel isEqual:@"Play"], @"a change of audio output pauses without losing the place");

    // Keys that a focused player control leaves unhandled work as they do in the list.
    [app.waveformView keyDown:KeyPress(@" ", now += 2)];
    Check(player.playing, @"Space plays from the waveform");
    [app.closePlayerBtn keyDown:KeyPress(@"\x1b", now += 2)];
    Check(!app.playerEntry, @"Escape closes the player from its own controls");

    // A double-click plays from the beginning, but not when it deselects the track.
    object_setClass(app.tableView, ClickedTableView.class);
    clickedTestRow = 0;
    [app playClickedRow:nil];
    app.waveformView.onSeek(2);
    [app playClickedRow:nil];
    Check(app.player.playing && app.player.position == 0, @"a double-click restarts the track in the player");
    SelectPaths(app, @[paths[3]]);
    app.alertTitle = nil;
    [app playClickedRow:nil];
    Check(!app.playerEntry && !app.alertTitle, @"a double-click that deselects a track does not play it");

    // The row menu plays the clicked track, also within a larger selection.
    SelectPaths(app, @[paths[0], paths[3]]);
    NSMenuItem *item = PlayItemForRow(app, 0);
    [app togglePlayback:item];
    Check(app.playerEntry == app.fileList[0], @"the row menu plays the clicked track");
    Check([app validateMenuItem:item] && [item.title isEqual:@"Pause"], @"the row menu pauses the track that plays");
    item = PlayItemForRow(app, 3);
    Check([item.title isEqual:@"Play"], @"the row menu offers to play another selected track");
    [app togglePlayback:item];
    Check(app.playerEntry == app.fileList[3] && app.player.playing, @"the row menu switches tracks");

    // Filtering can move the track to an earlier row.
    SelectPaths(app, @[paths[3]]);
    app.filterControl.selectedSegment = 1;
    [app filterChanged:nil];
    Check(!app.playerEntry, @"a filter that hides the track stops it");
    app.filterControl.selectedSegment = 0;
    [app filterChanged:nil];
    SelectPaths(app, @[paths[4]]);
    app.player = [app newPlayerWithURL:[NSURL fileURLWithPath:paths[0]] error:nil];
    app.playerEntry = app.fileList[4];
    app.filterControl.selectedSegment = 2;
    [app filterChanged:nil];
    Check(app.playerEntry == app.fileList[4] && app.tableView.selectedRow == 2, @"a filter that moves the track keeps it in the player");
    app.filterControl.selectedSegment = 0;
    [app filterChanged:nil];
    [app closePlayer:nil];

    SelectPaths(app, @[paths[0]]);
    PressListKey(app, @" ", now += 2);
    player = (SilentPlayer *)app.player;

    // The track in the player is always selected.
    [app playAfter:YES];
    [app.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:3] byExtendingSelection:YES];
    Check(app.player == player && player.playing, @"extending the selection keeps the track playing");
    app.filterControl.selectedSegment = 2;
    [app filterChanged:nil];
    Check(app.player == player && player.playing && app.filteredFileList.count == 3, @"a filter that shows the track keeps it playing");
    app.filterControl.selectedSegment = 0;
    [app filterChanged:nil];
    Check(app.player == player && player.playing, @"clearing the filter keeps the track playing");
    PressListKey(app, @"\uF701", now += 2);
    Check(!app.playerEntry && !app.statusRow.hidden, @"selecting another track stops playback");

    // The choice of version carries over. A 45 dB boost exceeds one gain unit's range.
    SelectPaths(app, @[paths[3]]);
    PressListKey(app, @" ", now += 2);
    player = (SilentPlayer *)app.player;
    Check(app.versionControl.selectedSegment == 1 && fabs(player.gain - 30 * exactStep) < 1e-9, @"After carries over to the next track");
    Check(fabs([player render:0.5 step:NULL] - before - 30 * exactStep) < 0.05, @"the largest planned boost is exact");
    [app removeSelected:nil];
    Check(!app.playerEntry && !player.playing, @"removing the track stops playback");

    // A track that can be restored still has no change to hear.
    SelectPaths(app, @[paths[2]]);
    PressListKey(app, @" ", now += 2);
    Check(app.player.gain == 0 && !app.versionControl.enabled && app.versionControl.selectedSegment == -1 &&
        [app.playerLevelLabel.stringValue isEqual:@"−20.0 LUFS"], @"a normal track plays as it is");
    [app.versionControl mouseDown:[NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:NSZeroPoint modifierFlags:0
        timestamp:0 windowNumber:app.window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1]];
    Check(app.versionHint.shown && [HintText(app) isEqual:@"Normalizing won’t change this track."],
        @"clicking the unavailable versions explains why");
    PressListKey(app, @"\x1b", now += 2);
    PressListKey(app, @"\x1b", now += 2);
    Check(!app.playerEntry, @"Escape closes the player");

    // Spaces inside a typed name still select, and Space plays right after typing.
    // AppKit compares the times of typed keys with the clock.
    now = NSProcessInfo.processInfo.systemUptime;
    SelectPaths(app, @[paths[4]]);
    for (NSString *key in @[@"l", @"o", @"n", @"g", @" ", @"t"]) PressListKey(app, key, now += 0.1);
    Check(WaitUntil(2, ^{ return (BOOL)(app.tableView.selectedRow == 2); }) && !app.playerEntry,
        @"a space in a typed name does not play");
    WaitUntil(2, ^{ return NO; });
    PressListKey(app, @"c", now = NSProcessInfo.processInfo.systemUptime);
    Check(WaitUntil(2, ^{ return (BOOL)(app.tableView.selectedRow == 0); }), @"a typed letter selects a track");
    PressListKey(app, @" ", now += 0.1);
    Check(app.playerEntry == app.fileList[0], @"Space after typing a letter plays the track it selected");
    [app closePlayer:nil];
    app.typedPrefix = @"long";
    app.typedTime = now;
    PressListKey(app, @"\uF700", now += 0.1);
    PressListKey(app, @" ", now += 0.1);
    Check(app.playerEntry == app.fileList[0], @"an arrow key ends a typed name");

    // A changed target removes the planned gain but not the track.
    app.targetField.stringValue = @"16";
    [app commitTargetInput];
    Check(app.playerEntry && app.player.gain == 0 && !app.versionControl.enabled, @"a new target leaves one version");

    SelectPaths(app, @[paths[4]]);
    PressListKey(app, @" ", now += 2);
    Check(!app.playerEntry && [app.alertTitle isEqual:@"“Missing.mp3” can’t be played"], @"a missing file reports an error");
    app.refusesToStart = YES;
    SelectPaths(app, @[paths[0]]);
    PressListKey(app, @" ", now += 2);
    Check(!app.playerEntry && !app.statusRow.hidden && [app.alertTitle isEqual:@"Playback couldn’t start"],
        @"a missing audio output reports an error");
    [app.window orderOut:nil];
}

static void TestWindowFrameRecords(void) {
    NSString *valid = @"-1800 100 820 620 -1920 0 1920 1080 ";
    Check(LUFSpotValidWindowFrameRecord(valid), @"valid records allow negative display coordinates");
    Check(LUFSpotValidWindowFrameRecord(@" 120\t180 820 620 0 30 1440 870\n"),
        @"valid records allow surrounding whitespace");
    for (id invalid in @[@42, @[], @{}, @"", @"120 180 820 620", @"120 180 820 620 0 30 1440 870 junk",
            @"120-180 820 620 0 30 1440 870", @"120 180 820px 620 0 30 1440 870",
            @"2147483647 180 820 620 0 30 1440 870"]) {
        Check(!LUFSpotValidWindowFrameRecord(invalid), @"malformed or out-of-range records are rejected");
    }
    Check(!LUFSpotValidWindowFrameRecord(nil), @"missing records are rejected");
    NSArray<NSString *> *base = @[@"120", @"180", @"820", @"620", @"0", @"30", @"1440", @"870"];
    for (NSUInteger index = 0; index < base.count; index++) {
        for (NSString *invalid in @[@"nan", @"inf", @"-inf", @"1e999", @"1e300", @"-1e300"]) {
            NSMutableArray<NSString *> *fields = [base mutableCopy];
            fields[index] = invalid;
            Check(!LUFSpotValidWindowFrameRecord([fields componentsJoinedByString:@" "]),
                @"nonfinite and out-of-range values in every field are rejected");
        }
        if (index % 4 >= 2) {
            for (NSString *invalid in @[@"0", @"-1"]) {
                NSMutableArray<NSString *> *fields = [base mutableCopy];
                fields[index] = invalid;
                Check(!LUFSpotValidWindowFrameRecord([fields componentsJoinedByString:@" "]),
                    @"window and display dimensions must be positive");
            }
        }
    }
}

static void TestWindowFrameGeometry(void) {
    NSRect primary = NSMakeRect(0, 30, 1440, 870);
    NSRect secondary = NSMakeRect(-1920, 0, 1920, 1080);
    NSArray *screens = @[[NSValue valueWithRect:primary], [NSValue valueWithRect:secondary]];
    NSSize minimum = NSMakeSize(560, 380);
    NSRect ordinary = NSMakeRect(120, 180, 820, 620);
    Check(NSEqualRects(LUFSpotConstrainWindowFrame(ordinary, minimum, screens), ordinary),
        @"a valid saved frame retains its exact size and position");
    NSRect onSecondary = NSMakeRect(-1800, 100, 820, 620);
    Check(NSEqualRects(LUFSpotConstrainWindowFrame(onSecondary, minimum, screens), onSecondary),
        @"a connected display with negative coordinates retains the saved frame");
    NSRect spanning = NSMakeRect(-200, 100, 820, 620);
    Check(NSEqualRects(LUFSpotConstrainWindowFrame(spanning, minimum, screens), spanning),
        @"a saved frame spanning adjacent displays retains its exact size and position");
    NSRect recovered = LUFSpotConstrainWindowFrame(onSecondary, minimum, @[screens[0]]);
    Check(NSContainsRect(primary, recovered) && NSEqualSizes(recovered.size, onSecondary.size),
        @"a disconnected display moves the frame onto the main display without resizing");
    recovered = LUFSpotConstrainWindowFrame(NSMakeRect(90000, -90000, 6000, 5000), minimum, screens);
    Check(NSContainsRect(primary, recovered), @"an oversized offscreen frame fits the main visible display");
    recovered = LUFSpotConstrainWindowFrame(NSMakeRect(100, 100, 10, 10), minimum, screens);
    Check(NSEqualSizes(recovered.size, minimum), @"an undersized saved frame respects the window minimum");
    NSRect tiny = NSMakeRect(0, 0, 400, 300);
    recovered = LUFSpotConstrainWindowFrame(ordinary, minimum, @[[NSValue valueWithRect:tiny]]);
    Check(NSMaxY(recovered) == NSMaxY(tiny) && NSMinX(recovered) == NSMinX(tiny),
        @"a display smaller than the minimum still exposes the title bar");
    Check(NSIsEmptyRect(LUFSpotConstrainWindowFrame(NSMakeRect(NAN, 0, 820, 620), minimum, screens)),
        @"nonfinite frames are rejected");
    Check(NSEqualRects(LUFSpotConstrainWindowFrame(ordinary, minimum, @[]), ordinary),
        @"missing display information does not invent a screen rectangle");
}

static int WindowFrameProcess(NSString *phase, NSString *name, NSString *root) {
    if ([phase isEqual:@"clean"]) {
        [NSWindow removeFrameUsingName:name];
        [NSUserDefaults.standardUserDefaults synchronize];
        return 0;
    }
    NSString *key = [@"NSWindow Frame " stringByAppendingString:name];
    if ([phase isEqual:@"first"]) [NSWindow removeFrameUsingName:name];
    if ([phase isEqual:@"corrupt"])
        [NSUserDefaults.standardUserDefaults setObject:@"nan nan nan nan nan nan nan nan" forKey:key];
    if ([phase isEqual:@"wrong-type"])
        [NSUserDefaults.standardUserDefaults setObject:@42 forKey:key];
    if ([phase isEqual:@"truncated"])
        [NSUserDefaults.standardUserDefaults setObject:@"120 180 820 620" forKey:key];
    if ([phase isEqual:@"nonfinite-screen"])
        [NSUserDefaults.standardUserDefaults setObject:@"120 180 820 620 nan 0 1440 900" forKey:key];
    if ([phase isEqual:@"overflow"])
        [NSUserDefaults.standardUserDefaults setObject:@"1e300 180 820 620 0 0 1440 900" forKey:key];
    if ([phase isEqual:@"offscreen"])
        [NSUserDefaults.standardUserDefaults setObject:@"90000 90000 6000 5000 0 0 1920 1080 " forKey:key];
    FrameDelegate *app = [FrameDelegate new];
    app.frameName = name;
    [app buildWindow];
    NSRect visible = app.window.screen.visibleFrame;
    BOOL hasDisplay = !NSIsEmptyRect(visible);
    if ([phase isEqual:@"save"]) {
        NSRect desired = NSMakeRect(NSMinX(visible) + 70, NSMinY(visible) + 90, 820, 620);
        desired = LUFSpotConstrainWindowFrame(desired, app.window.minSize,
            hasDisplay ? @[[NSValue valueWithRect:visible]] : @[]);
        [app.window setFrame:desired display:YES];
    }
    [app.window.contentView layoutSubtreeIfNeeded];
    NSRect frame = app.window.frame;
    if (hasDisplay) Check(NSContainsRect(visible, frame), @"restored window fits a connected visible display");
    Check(NSWidth(frame) >= app.window.minSize.width && NSHeight(frame) >= app.window.minSize.height,
        @"restored native window respects its minimum size after layout");
    SaveWindowImage(app, [root stringByAppendingPathComponent:[phase stringByAppendingString:@"-window.png"]]);
    [app.window close];
    Check([NSUserDefaults.standardUserDefaults stringForKey:key].length > 0, @"AppKit automatically persists the frame");
    if (hasDisplay) Check(LUFSpotValidWindowFrameRecord([NSUserDefaults.standardUserDefaults objectForKey:key]),
        @"AppKit replaces invalid records with valid saved geometry");
    [app.window setFrameAutosaveName:@""];
    [NSUserDefaults.standardUserDefaults synchronize];
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"x": @(NSMinX(frame)), @"y": @(NSMinY(frame)),
        @"width": @(NSWidth(frame)), @"height": @(NSHeight(frame)), @"display": @(hasDisplay)} options:0 error:nil];
    fwrite(data.bytes, 1, data.length, stdout);
    return 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 5 && strcmp(argv[1], "--window-frame") == 0) {
            [NSApplication sharedApplication];
            return WindowFrameProcess([NSString stringWithUTF8String:argv[2]],
                [NSString stringWithUTF8String:argv[3]], [NSString stringWithUTF8String:argv[4]]);
        }
        if (argc != 2) return 2;
        [NSApplication sharedApplication];
        // Exercise actual subprocess pipe pressure, deadlines and output bounds.
        NSTask *burst = [NSTask new];
        burst.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
        burst.arguments = @[@"-c", @"i=0; while [ $i -lt 8000 ]; do printf 'stdout0123456789\\n'; printf 'stderr0123456789\\n' >&2; i=$((i+1)); done"];
        NSData *burstOutput = LUFSpotRunProbe(burst, nil, 10.0, 512 * 1024);
        Check(burstOutput.length == 8000 * 17, @"probe drains stdout and stderr under pipe pressure");
        Check(LUFSpotProbeSucceeded(burst, burstOutput), @"completed zero-exit probe succeeds");
        for (NSNumber *exitCode in @[@0, @1]) {
            for (NSString *type in @[@"result", @"fatal_error"]) {
                NSMutableDictionary *event = [LUFSpotDependencyRequest() mutableCopy];
                event[@"type"] = type;
                if ([type isEqual:@"fatal_error"]) event[@"error"] = @"ffmpeg was not found";
                else event[@"ok"] = @YES;
                NSData *json = [NSJSONSerialization dataWithJSONObject:event options:0 error:nil];
                NSString *jsonText = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
                NSTask *worker = [NSTask new];
                worker.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
                worker.arguments = @[@"-c", [NSString stringWithFormat:@"printf '%%s\\n' '%@'; exit %@", jsonText, exitCode]];
                NSData *output = LUFSpotRunProbe(worker, nil, 2.0, 4096);
                Check(output.length > 0, @"probe retains JSON for both zero and nonzero exits");
                Check(LUFSpotProbeSucceeded(worker, output) == (exitCode.intValue == 0),
                      @"interpreter selection still rejects a nonzero exit");
                NSString *failure = LUFSpotDependencyFailure(worker, output);
                if ([type isEqual:@"fatal_error"]) {
                    Check([failure isEqual:@"ffmpeg was not found"], @"dependency failure preserves the worker diagnostic");
                } else {
                    Check((failure == nil) == (exitCode.intValue == 0),
                          @"success JSON cannot override a failed process exit");
                }
                NSData *duplicate = [[NSString stringWithFormat:@"%@\n%@\n", jsonText, jsonText] dataUsingEncoding:NSUTF8StringEncoding];
                Check(LUFSpotDependencyFailure(worker, duplicate) != nil,
                      @"multiple terminal events cannot report success");
            }
        }
        NSTask *signalled = [NSTask new];
        signalled.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
        signalled.arguments = @[@"-c", @"kill -TERM $$"];
        NSData *signalOutput = LUFSpotRunProbe(signalled, nil, 2.0, 4096);
        Check(signalOutput != nil && !LUFSpotProbeSucceeded(signalled, signalOutput),
              @"completed signal termination is not a successful interpreter probe");
        NSTask *missing = [NSTask new];
        missing.executableURL = [NSURL fileURLWithPath:@"/this-lufspot-probe-does-not-exist"];
        NSData *missingOutput = LUFSpotRunProbe(missing, nil, 2.0, 4096);
        Check(missingOutput == nil && !LUFSpotProbeSucceeded(missing, missingOutput), @"launch failure is not success");
        Check(LUFSpotDependencyFailure(missing, missingOutput) != nil, @"launch failure has a dependency error");
        NSTask *hung = [NSTask new];
        hung.executableURL = [NSURL fileURLWithPath:@"/bin/sleep"];
        hung.arguments = @[@"30"];
        NSTimeInterval probeStarted = NSProcessInfo.processInfo.systemUptime;
        Check(LUFSpotRunProbe(hung, nil, 0.1, 1024) == nil, @"hung probe fails");
        Check(NSProcessInfo.processInfo.systemUptime - probeStarted < 2.0, @"probe has bounded deadline");
        Check(!hung.running, @"timed-out child has terminated before probe returns");
        int childStatus = 0;
        errno = 0;
        Check(waitpid(hung.processIdentifier, &childStatus, WNOHANG) == -1 && errno == ECHILD,
              @"NSTask reaped the timed-out child");
        NSTask *noisy = [NSTask new];
        noisy.executableURL = [NSURL fileURLWithPath:@"/usr/bin/yes"];
        Check(LUFSpotRunProbe(noisy, nil, 2.0, 1024) == nil, @"oversized probe fails closed");
        Check(!noisy.running, @"oversized-output child has terminated before probe returns");
        errno = 0;
        Check(waitpid(noisy.processIdentifier, &childStatus, WNOHANG) == -1 && errno == ECHILD,
              @"NSTask reaped the oversized-output child");
        DelayedLaunchDelegate *delayed = [DelayedLaunchDelegate new];
        delayed.lookupStarted = dispatch_semaphore_create(0);
        delayed.releaseLookup = dispatch_semaphore_create(0);
        [delayed launchWorkerWithRequest:LUFSpotDependencyRequest()];
        Check(dispatch_semaphore_wait(delayed.lookupStarted, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0,
              @"Python discovery runs off the main thread");
        Check(delayed.operationInProgress, @"discovery reserves the operation");
        [delayed cancelTask:nil];
        dispatch_semaphore_signal(delayed.releaseLookup);
        NSDate *cancelDeadline = [NSDate dateWithTimeIntervalSinceNow:0.3];
        while (cancelDeadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        Check(!delayed.operationInProgress && delayed.resolvedLaunches == 0,
              @"cancelled discovery cannot launch a late worker");
        DelayedLaunchDelegate *quitting = [DelayedLaunchDelegate new];
        quitting.lookupStarted = dispatch_semaphore_create(0);
        quitting.releaseLookup = dispatch_semaphore_create(0);
        [quitting launchWorkerWithRequest:LUFSpotDependencyRequest()];
        Check(dispatch_semaphore_wait(quitting.lookupStarted, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0,
              @"quit test reaches Python discovery");
        Check([quitting applicationShouldTerminate:NSApp] == NSTerminateNow,
              @"quit does not wait for interpreter discovery");
        dispatch_semaphore_signal(quitting.releaseLookup);
        NSDate *quitDeadline = [NSDate dateWithTimeIntervalSinceNow:0.3];
        while (quitDeadline.timeIntervalSinceNow > 0)
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        Check(quitting.resolvedLaunches == 0, @"quit invalidates interpreter discovery before a late launch");
        NSString *root = [NSString stringWithUTF8String:argv[1]];
        Check([delayed respondsToSelector:@selector(showHelp:)], @"the Help menu has an implemented action");
        TestAlignmentGeometry();
        TestDockProgress(root);
        TestWindowFrameRecords();
        TestWindowFrameGeometry();
        TestStreams(root);
        TestOmittedRequests(root);
        TestProcessingRows(root);
        TestTargets(root);
        TestListChanges(root);
        TestMeasurementColumns(root);
        TestCopyPresentation(root);
        TestListPresentation(root);
        TestPlayback(root);
        NSDictionary *restoreRequest = TestRestore(root);
        NSDictionary *analysisRequest = TestAnalysisSelected(root);
        NSDictionary *selectedRequest = TestSelected(root);
        TestDelegate *app = [TestDelegate new];
        TestNotificationObject *response = [TestNotificationObject new];
        response.notification = [TestNotificationObject new];
        [response.notification setRequest:[TestNotificationObject new]];
        [[response.notification request] setContent:[TestNotificationObject new]];
        [[[response.notification request] content] setUserInfo:@{}];
        response.actionIdentifier = @"ignored";
        __block BOOL completedOnMain = NO;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            [app userNotificationCenter:(id)response didReceiveNotificationResponse:(id)response withCompletionHandler:^{
                completedOnMain = NSThread.isMainThread;
            }];
        });
        NSDate *notificationDeadline = [NSDate dateWithTimeIntervalSinceNow:2];
        while (!completedOnMain && notificationDeadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        Check(completedOnMain, @"notification handling dispatches to main queue");
        app.fileList = [NSMutableArray array];
        app.pathSet = [NSMutableSet set];
        app.fileIdentitySet = [NSMutableSet set];
        app.statusLabel = [NSTextField labelWithString:@""];
        app.applyBtn = [NSButton new];
        app.dryRunBtn = [NSButton new];
        app.reviewModeView = [[ReviewModeView alloc] initWithFrame:NSZeroRect];
        app.tableView = [[TestTable alloc] initWithFrame:NSMakeRect(0, 0, 800, 400)];
        app.tableView.dataSource = app;
        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:@"status"];
        column.title = @"Status";
        [app.tableView addTableColumn:column];
        __weak TestDelegate *owner = app;
        ((TestTable *)app.tableView).rowMenu = ^NSMenu *(NSEvent *event) {
            return [owner tableView:owner.tableView menuForEvent:event];
        };
        NSString *path = [app canonicalInputPath:[root stringByAppendingPathComponent:@"Library/Artist/Album/track.mp3"]];
        NSString *library = [app canonicalInputPath:[root stringByAppendingPathComponent:@"Library"]];
        [app addFiles:@[library, path.stringByDeletingLastPathComponent, path]];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
        while (!app.fileList.count && deadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        Check(app.fileList.count == 1, @"overlapping imports collected one input");
        [app performDryRun:nil];
        Check([app.capturedRequest[@"protocol_version"] isEqual:@5], @"request version");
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

        [app setBusy:YES];
        NSUInteger oldCount = app.fileList.count;
        [app addFiles:@[[root stringByAppendingPathComponent:@"rejected.mp3"]]];
        Check(app.fileList.count == oldCount, @"busy import rejected");
        NSMenuItem *addItem = [[NSMenuItem alloc] initWithTitle:@"Add" action:@selector(addMoreFiles:) keyEquivalent:@""];
        Check(![app validateMenuItem:addItem], @"busy File menu disabled");
        Check(!app.reviewModeView.acceptsImports, @"busy drag disabled");
        NSString *late = [root stringByAppendingPathComponent:@"late.mp3"];
        [app commitImportedPaths:@[late]];
        Check(app.fileList.count == oldCount && app.deferredImports.count == 1, @"late import deferred");
        [app setBusy:NO];
        [app drainDeferredImports];
        Check(app.fileList.count == oldCount + 1 && app.deferredImports.count == 0, @"late import applied after finalization");

        [app setBusy:YES];
        Check(![app validateMenuItem:addItem], @"request preparation disables imports without an NSTask");
        [app commitImportedPaths:@[[root stringByAppendingPathComponent:@"prepared.mp3"]]];
        Check(app.deferredImports.count == 1, @"preparation interval defers imports");
        [app setBusy:NO];
        [app drainDeferredImports];
        [app setBusy:YES];
        launches = app.launchCount;
        [app performApply:nil];
        Check(app.launchCount == launches, @"request preparation blocks duplicate Normalize");
        [app setBusy:NO];
        UseRequest(app, @"normalize", @[path]);
        [app handleFileDone:@{@"row": @{@"input_path": path, @"status": @"NORMALIZED",
            @"actual_mp3_gain_db": @"-3.00",
            @"original_lufs": @"-11.00", @"original_tp": @"-0.50",
            @"resulting_lufs": @"-14.01", @"resulting_tp": @"-3.51"}}];
        Check([app.fileList[0].gain isEqual:@"-3.00"] && [app.fileList[0].lufs isEqual:@"-14.01"], @"actual result replaces stale preview");
        [app handleFileDone:@{@"row": @{@"input_path": path, @"status": @"FAILED",
            @"original_lufs": @"-11.00", @"original_tp": @"-0.50",
            @"resulting_lufs": @"-14.01", @"resulting_tp": @"-3.51"}}];
        Check([app.fileList[0].lufs isEqual:@"-11.00"] && [app.fileList[0].truePeak isEqual:@"-0.50"] &&
            !app.fileList[0].resultingLufs.length, @"failed candidates do not replace source measurements");
        NSEvent *event = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:NSMakePoint(1, 1)
            modifierFlags:0 timestamp:0 windowNumber:0 context:nil eventNumber:0 clickCount:1 pressure:1];
        NSMenu *menu = [app.tableView menuForEvent:event];
        Check(MenuItemWithAction(menu, @selector(revealInFinder:)) &&
            [MenuItemWithAction(menu, @selector(restoreSelected:)).title isEqual:@"Restore Original"] &&
            MenuItemWithAction(menu, @selector(performDryRunSelected:)) &&
            MenuItemWithAction(menu, @selector(performApplySelected:)) &&
            MenuItemWithAction(menu, @selector(removeSelected:)),
            @"real table menu exposes its selection commands");
        Check(app.tableView.selectedRow == 0, @"context menu selects the clicked row its commands act on");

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
            [app handleFileStart:entry.path];
            [app handleFileDone:@{@"row": @{@"input_path": entry.path, @"status": @"NORMALIZED",
                @"reason": @"attenuate -3.0 dB to approach -14 LUFS"}}];
        }
        double elapsed = CFAbsoluteTimeGetCurrent() - started;
        Check(app.widthMeasurements == 5000, @"status measurements scale linearly");
        app.filterMode = 2;
        [app updateFilteredFileList];
        Check(app.filteredFileList.count == 0, @"Ready filter rebuilt");
        NSData *data = [NSJSONSerialization dataWithJSONObject:@{
            @"target_policy": @{@"default": @(LUFSpotDefaultTargetLUFS),
                @"minimum": @(LUFSpotMinTargetLUFS), @"maximum": @(LUFSpotMaxTargetLUFS),
                @"decimal_places": @(LUFSpotTargetDecimalPlaces)},
            @"analysis_selected_request": analysisRequest, @"selected_request": selectedRequest, @"restore_request": restoreRequest, @"request": firstRequest, @"dependency_request": LUFSpotDependencyRequest(), @"large_table_seconds": @(elapsed), @"status_measurements": @(app.widthMeasurements)
        } options:0 error:nil];
        fwrite(data.bytes, 1, data.length, stdout);
        fputc('\n', stdout);
    }
    return 0;
}
