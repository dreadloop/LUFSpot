// Run AppDelegate behavior without launching the user's app or sweeping its outputs.
#define main LUFSpotApplicationMain
// Including an implementation makes Clang apply header-only nullability warnings.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#include "../app/main.m"
#pragma clang diagnostic pop
#undef main
#include <sys/wait.h>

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
- (void)launchWorkerWithRequest:(NSDictionary *)request isDryRun:(BOOL)isDryRun python:(NSString *)py {
    (void)request; (void)isDryRun; (void)py;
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

// Only UI presentation and executable discovery are substituted. Streaming,
// pipe draining, termination, cancellation and Normalize use AppDelegate itself.
@interface StreamDelegate : AppDelegate
@property (nonatomic, copy) NSString *script;
@property (nonatomic, copy) NSString *presentedError;
@property (nonatomic, copy) NSString *presentedResult;
@property (nonatomic, assign) BOOL didCancel;
@end
@implementation StreamDelegate
- (NSString *)findPython { return @"/bin/sh"; }
- (NSString *)workerScript { return self.script; }
- (void)alertWithTitle:(NSString *)title message:(NSString *)message {
    (void)title;
    self.presentedError = message;
}
- (void)showResult:(NSString *)message {
    self.presentedResult = message;
    [super showResult:message];
}
- (void)cancelCompleted {
    self.didCancel = YES;
    [super cancelCompleted];
}
@end

@interface FinalizationDelegate : AppDelegate
@property (nonatomic, assign) NSUInteger finalizations;
@end
@implementation FinalizationDelegate
- (void)taskDidTerminate:(NSTask *)task {
    (void)task;
    self.finalizations++;
}
@end

static NSData *EventData(NSDictionary *fields) {
    NSMutableDictionary *event = [@{@"protocol_version": @3, @"operation": @"normalize"} mutableCopy];
    [event addEntriesFromDictionary:fields];
    NSMutableData *data = [[NSJSONSerialization dataWithJSONObject:event options:0 error:nil] mutableCopy];
    [data appendData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
    return data;
}

static StreamDelegate *StreamApp(void) {
    StreamDelegate *app = [StreamDelegate new];
    app.activeOperation = @"normalize";
    app.taskOutputBuffer = [NSMutableData data];
    app.fileList = [NSMutableArray array];
    app.statusLabel = [NSTextField labelWithString:@""];
    app.openOutputBtn = [NSButton new];
    app.showNotifications = NO;
    return app;
}

static void WaitForWorker(StreamDelegate *app) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (app.operationInProgress && deadline.timeIntervalSinceNow > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    Check(!app.operationInProgress && !app.activeTask, @"stream worker finalized before deadline");
    Check(app.processTerminated && app.stdoutEOF && app.stderrEOF, @"finalization waits for process and both pipe EOFs");
}

static void TestStreams(NSString *root) {
    for (NSUInteger state = 0; state < 8; state++) {
        FinalizationDelegate *gate = [FinalizationDelegate new];
        gate.terminatedTask = [NSTask new];
        gate.processTerminated = (state & 1) != 0;
        gate.stdoutEOF = (state & 2) != 0;
        gate.stderrEOF = (state & 4) != 0;
        [gate finalizeTaskIfReady];
        Check(gate.finalizations == (state == 7 ? 1U : 0U), @"each finalization prerequisite is required");
        [gate finalizeTaskIfReady];
        Check(gate.finalizations <= 1, @"finalization runs exactly once");
    }
    NSDictionary *result = @{@"type": @"result", @"summary": @"Report unavailable",
        @"output_path": root, @"report_path": NSNull.null};
    NSData *data = EventData(result);
    StreamDelegate *parser = StreamApp();
    [parser.taskOutputBuffer appendData:[data subdataWithRange:NSMakeRange(0, data.length - 1)]];
    [parser processBufferedOutput];
    Check(!parser.terminalEventReceived, @"partial event waits for newline");
    [parser.taskOutputBuffer appendData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
    [parser processBufferedOutput];
    Check(parser.terminalEventReceived && !parser.workerProtocolError, @"complete event accepted");
    Check(parser.applyReportPath == nil && [parser.applyOutputPath isEqual:root], @"nullable report becomes nil without losing output");
    Check([NSPropertyListSerialization propertyList:[parser completionNotificationContent:@"done"].userInfo
        isValidForFormat:NSPropertyListBinaryFormat_v1_0], @"null report notification is a valid property list");
    for (NSDictionary *extra in @[@{@"type": @"result"}, @{@"type": @"progress"}, @{@"type": @"fatal_error"}]) {
        StreamDelegate *duplicate = StreamApp();
        [duplicate.taskOutputBuffer appendData:data];
        [duplicate.taskOutputBuffer appendData:EventData(extra)];
        [duplicate processBufferedOutput];
        Check(duplicate.workerProtocolError.length > 0, @"events after terminal are rejected");
    }
    for (id badType in @[NSNull.null, @7, @{}]) {
        StreamDelegate *bad = StreamApp();
        [bad.taskOutputBuffer appendData:EventData(@{@"type": badType})];
        [bad processBufferedOutput];
        Check(bad.workerProtocolError.length > 0, @"non-string type fails without throwing");
    }
    for (NSDictionary *fields in @[
        @{@"type": @"result", @"protocol_version": @2},
        @{@"type": @"result", @"operation": @"analyze"},
        @{@"type": @"file_done", @"row": @{@"input_path": @"relative.mp3"}}
    ]) {
        StreamDelegate *bad = StreamApp();
        [bad.taskOutputBuffer appendData:EventData(fields)];
        [bad processBufferedOutput];
        Check(bad.workerProtocolError.length > 0, @"invalid protocol envelope or file mapping rejected");
    }
    StreamDelegate *malformed = StreamApp();
    [malformed.taskOutputBuffer appendData:[@"{bad json}\n" dataUsingEncoding:NSUTF8StringEncoding]];
    [malformed processBufferedOutput];
    Check(malformed.workerProtocolError.length > 0, @"malformed JSON rejected");
    StreamDelegate *nullable = StreamApp();
    [nullable.taskOutputBuffer appendData:EventData(@{@"type": @"result", @"summary": NSNull.null,
        @"output_path": NSNull.null, @"report_path": @7})];
    [nullable processBufferedOutput];
    Check(!nullable.applySummary && !nullable.applyOutputPath && !nullable.applyReportPath,
        @"non-string result values never reach string properties");
    StreamDelegate *invalid = StreamApp();
    const unsigned char invalidBytes[] = {0xff, '\n'};
    [invalid.taskOutputBuffer appendBytes:invalidBytes length:sizeof(invalidBytes)];
    [invalid processBufferedOutput];
    Check([invalid.workerProtocolError containsString:@"UTF-8"], @"invalid UTF-8 fails closed");

    NSString *script = [root stringByAppendingPathComponent:@"stream-worker.sh"];
    for (NSString *type in @[@"result", @"fatal_error"]) {
        for (NSNumber *exitCode in @[@0, @1, @2, @3]) {
            NSDictionary *fields = [type isEqual:@"result"] ? result : @{@"type": type, @"error": @"fixture failure"};
            NSString *event = [[NSString alloc] initWithData:EventData(fields) encoding:NSUTF8StringEncoding];
            NSString *body = [NSString stringWithFormat:@"cat >/dev/null\ncat <<'EVENT'\n%@EVENT\nprintf 'diagnostic' >&2\nexit %@\n", event, exitCode];
            Check([body writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil], @"write worker fixture");
            StreamDelegate *app = StreamApp();
            app.script = script;
            [app setBusy:YES];
            [app launchWorkerWithRequest:@{@"operation": @"normalize"} isDryRun:NO python:@"/bin/sh"];
            WaitForWorker(app);
            BOOL success = [type isEqual:@"result"] && (exitCode.intValue == 0 || exitCode.intValue == 2);
            Check((app.presentedResult != nil) == success, @"result and exit status must agree");
            Check((app.presentedError != nil) == !success, @"failure is surfaced");
            if ([type isEqual:@"fatal_error"])
                Check([app.presentedError containsString:@"fixture failure"], @"fatal diagnostic retained");
            if (success) Check(![app.presentedResult containsString:@"<null>"], @"report failure summary has no NSNull");
        }
    }
    for (NSString *body in @[@"cat >/dev/null\n", @"cat >/dev/null\nprintf '{'\n"]) {
        [body writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
        StreamDelegate *app = StreamApp();
        app.script = script;
        [app setBusy:YES];
        [app launchWorkerWithRequest:@{@"operation": @"normalize"} isDryRun:NO python:@"/bin/sh"];
        WaitForWorker(app);
        Check(app.presentedError.length > 0 && !app.presentedResult, @"missing or incomplete terminal cannot succeed");
    }
    // A failure after publication must retain access without a terminal root.
    for (NSString *ending in @[@"exit 1\n", @"kill -KILL $$\n"]) {
        for (NSNumber *published in @[@NO, @YES]) {
            StreamDelegate *partial = StreamApp();
            partial.script = script;
            partial.openOutputBtn.hidden = YES;
            NSString *input = [root stringByAppendingPathComponent:@"source.mp3"];
            NSString *output = [root stringByAppendingPathComponent:@"Album/published.mp3"];
            [partial.fileList addObject:[FileEntry withPath:input]];
            [partial rebuildPathIndex];
            NSDictionary *row = @{@"input_path": input, @"output_path": output,
                @"status": published.boolValue ? @"NORMALIZED" : @"FAILED"};
            NSString *done = [[NSString alloc] initWithData:EventData(@{@"type": @"file_done", @"row": row}) encoding:NSUTF8StringEncoding];
            NSString *fatal = [ending hasPrefix:@"exit"] ? [[NSString alloc] initWithData:
                EventData(@{@"type": @"fatal_error", @"error": @"report directory unavailable"}) encoding:NSUTF8StringEncoding] : @"";
            [[NSString stringWithFormat:@"cat >/dev/null\ncat <<'EVENT'\n%@%@EVENT\n%@", done, fatal, ending]
                writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
            [partial setBusy:YES];
            [partial launchWorkerWithRequest:@{@"operation": @"normalize"} isDryRun:NO python:@"/bin/sh"];
            WaitForWorker(partial);
            Check(partial.presentedError.length > 0 && !partial.presentedResult, @"partial failure remains an error");
            Check(partial.openOutputBtn.hidden == !published.boolValue, @"only published outputs expose their folder after failure");
            Check(published.boolValue ? [partial.outputRoot isEqual:output.stringByDeletingLastPathComponent] : partial.outputRoot == nil,
                @"failure recovery uses only successful output mappings");
        }
    }
    for (id outputPath in @[NSNull.null, @7, root]) {
        StreamDelegate *preview = StreamApp();
        [preview handleDryRunResultFromDict:@{@"output_path": outputPath}];
        Check([outputPath isKindOfClass:NSString.class] ? [preview.outputRoot isEqual:outputPath] : preview.outputRoot == nil,
            @"Analyze accepts only string output roots");
    }
    NSString *event = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    [[NSString stringWithFormat:@"cat >/dev/null\ncat <<'EVENT'\n%@EVENT\n", event]
        writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
    StreamDelegate *apply = StreamApp();
    apply.script = script;
    apply.defaultOutputDirectory = root;
    [apply.fileList addObject:[FileEntry withPath:[root stringByAppendingPathComponent:@"source.mp3"]]];
    [apply performApply:nil];
    Check(apply.outputRoot == nil, @"Normalize does not guess the output root");
    WaitForWorker(apply);
    Check(apply.applyDone && [apply.outputRoot isEqual:root], @"Normalize happy path uses returned output root");

    [@"cat >/dev/null\nexec sleep 30\n" writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
    StreamDelegate *cancel = StreamApp();
    cancel.script = script;
    [cancel setBusy:YES];
    [cancel launchWorkerWithRequest:@{@"operation": @"normalize"} isDryRun:NO python:@"/bin/sh"];
    NSTask *task = cancel.activeTask;
    [cancel cancelTask:nil];
    WaitForWorker(cancel);
    Check(cancel.didCancel && !cancel.presentedResult && !cancel.presentedError && !task.running,
        @"running worker cancellation is finalized without success or error");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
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
        [delayed launchWorkerWithRequest:LUFSpotDependencyRequest() isDryRun:YES];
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
        NSString *root = [NSString stringWithUTF8String:argv[1]];
        TestStreams(root);
        TestDelegate *app = [TestDelegate new];
        app.applyOutputPath = [root stringByAppendingPathComponent:@"folder\nOutput: misleading"];
        app.applyReportPath = [root stringByAppendingPathComponent:@"report\nReport: misleading.csv"];
        UNNotificationContent *notice = [app completionNotificationContent:@"Output: wrong\nReport: wrong"];
        Check([notice.userInfo[@"outputPath"] isEqual:app.applyOutputPath], @"notification retains structured output path");
        Check([notice.userInfo[@"reportPath"] isEqual:app.applyReportPath], @"notification retains structured report path");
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
        [app setBusy:YES];
        launches = app.launchCount;
        [app performApply:nil];
        Check(app.launchCount == launches, @"request preparation blocks duplicate Normalize");
        [app setBusy:NO];
        app.activeTaskIsDryRun = NO;
        NSString *output = [root stringByAppendingPathComponent:@"published.mp3"];
        app.outputRoot = nil;
        [app handleFileDone:@{@"row": @{@"input_path": path, @"status": @"NORMALIZED",
            @"output_path": output, @"actual_mp3_gain_db": @"-3.00",
            @"original_lufs": @"-11.00", @"original_tp": @"-0.50",
            @"resulting_lufs": @"-14.01", @"resulting_tp": @"-3.51"}}];
        Check([app.fileList[0].gain isEqual:@"-3.00"] && [app.fileList[0].lufs isEqual:@"-14.01"], @"actual result replaces stale preview");
        [app cancelCompleted];
        Check(!app.openOutputBtn.hidden && [app.outputRoot isEqual:root] && [app.fileList[0].outputPath isEqual:output], @"cancel preserves output access");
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
