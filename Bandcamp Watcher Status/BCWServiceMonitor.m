//
//  BCWServiceMonitor.m
//  Bandcamp Watcher Status
//
//  Service status monitoring via launchctl
//

#import "BCWServiceMonitor.h"

#import <signal.h>

static NSString * const kLaunchdLabel = @"launched.bandcamp_watcher";
static NSString * const kLaunchctlPath = @"/bin/launchctl";

// launchctl can wedge when the launchd session is in a bad state. Never let a
// single invocation block longer than this; it gets killed and reported.
static const NSTimeInterval kLaunchctlTimeoutSeconds = 5.0;
// How long to wait for the pipe drains after the process exits (or is killed).
static const NSTimeInterval kPipeDrainTimeoutSeconds = 2.0;

typedef void (^BCWLaunchctlResult)(BCWLaunchctlOutcome outcome,
                                   NSData * _Nullable output,
                                   NSData * _Nullable errorOutput,
                                   NSString * _Nullable errorMessage);

@interface BCWServiceMonitor ()
@property (readwrite, nonatomic) BCWServiceState currentState;
@property (readwrite, nullable, atomic, copy) NSString *lastControlError;
@property (nonatomic, strong) dispatch_queue_t launchctlQueue;
@end

@implementation BCWServiceMonitor

- (instancetype)initWithServiceLabel:(NSString *)label {
    self = [super init];
    if (self) {
        _serviceLabel = label ?: kLaunchdLabel;
        _currentState = BCWServiceStateUnknown;
        _launchctlQueue = dispatch_queue_create("bluesplat.bandcamp-watcher.launchctl",
                                                DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (instancetype)init {
    return [self initWithServiceLabel:kLaunchdLabel];
}

- (NSString *)serviceTarget {
    uid_t uid = getuid();
    return [NSString stringWithFormat:@"gui/%d/%@", uid, self.serviceLabel];
}

#pragma mark - launchctl plumbing

/// Runs /bin/launchctl on a background serial queue and invokes the completion
/// on the main queue. Pipes are drained on separate threads so a chatty child
/// can never deadlock on a full pipe buffer, and a wedged launchctl is killed
/// after kLaunchctlTimeoutSeconds and reported via ok=NO.
- (void)runLaunchctlWithArguments:(NSArray<NSString *> *)arguments
                       completion:(BCWLaunchctlResult)completion {
    dispatch_async(self.launchctlQueue, ^{
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:kLaunchctlPath];
        task.arguments = arguments;

        NSPipe *outputPipe = [NSPipe pipe];
        NSPipe *errorPipe = [NSPipe pipe];
        task.standardOutput = outputPipe;
        task.standardError = errorPipe;

        self.lastControlError = nil;

        NSError *launchError = nil;
        if (![task launchAndReturnError:&launchError]) {
            NSString *diagnostic = launchError.localizedDescription
                ?: @"Unable to launch /bin/launchctl.";
            self.lastControlError = diagnostic;
            NSLog(@"launchctl %@ could not be launched: %@",
                  [arguments componentsJoinedByString:@" "], diagnostic);
            [self deliverResult:completion outcome:BCWLaunchctlOutcomeLaunchFailed
                         output:nil errorOutput:nil errorMessage:diagnostic];
            return;
        }

        NSLock *dataLock = [[NSLock alloc] init];
        __block NSData *outputData = [NSData data];
        __block NSData *errorData = [NSData data];
        dispatch_semaphore_t drained = dispatch_semaphore_create(0);

        void (^drainOutput)(void) = ^{
            NSData *data = [[outputPipe fileHandleForReading] readDataToEndOfFile];
            [dataLock lock];
            outputData = data;
            [dataLock unlock];
            dispatch_semaphore_signal(drained);
        };
        void (^drainError)(void) = ^{
            NSData *data = [[errorPipe fileHandleForReading] readDataToEndOfFile];
            [dataLock lock];
            errorData = data;
            [dataLock unlock];
            dispatch_semaphore_signal(drained);
        };
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), drainOutput);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), drainError);

        dispatch_semaphore_t exited = dispatch_semaphore_create(0);
        task.terminationHandler = ^(__unused NSTask *t) {
            dispatch_semaphore_signal(exited);
        };

        long waitResult = dispatch_semaphore_wait(exited,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kLaunchctlTimeoutSeconds * NSEC_PER_SEC)));
        BOOL timedOut = (waitResult != 0);
        if (timedOut) {
            kill(task.processIdentifier, SIGKILL);
        }

        // The exit (or the kill above) closes the pipes, so both drains finish
        // shortly; wait for both with a bounded timeout.
        for (int i = 0; i < 2; i++) {
            dispatch_semaphore_wait(drained,
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPipeDrainTimeoutSeconds * NSEC_PER_SEC)));
        }

        [dataLock lock];
        NSData *output = outputData;
        NSData *errorOutput = errorData;
        [dataLock unlock];

        if (timedOut) {
            NSString *diagnostic = [NSString stringWithFormat:
                @"launchctl %@ timed out after %.0fs and was killed.",
                [arguments componentsJoinedByString:@" "], kLaunchctlTimeoutSeconds];
            self.lastControlError = diagnostic;
            NSLog(@"%@", diagnostic);
            [self deliverResult:completion outcome:BCWLaunchctlOutcomeTimedOut
                         output:output errorOutput:errorOutput errorMessage:diagnostic];
            return;
        }

        if (task.terminationStatus == 0) {
            [self deliverResult:completion outcome:BCWLaunchctlOutcomeSucceeded
                         output:output errorOutput:errorOutput errorMessage:nil];
            return;
        }

        NSString *diagnostic = [self trimmedStringFromData:errorOutput];
        if (diagnostic.length == 0) {
            diagnostic = [self trimmedStringFromData:output];
        }
        if (diagnostic.length == 0) {
            diagnostic = [NSString stringWithFormat:@"launchctl exited with status %d.",
                          task.terminationStatus];
        }
        self.lastControlError = diagnostic;
        NSLog(@"launchctl %@ failed (status %d): %@",
              [arguments componentsJoinedByString:@" "], task.terminationStatus, diagnostic);
        [self deliverResult:completion outcome:BCWLaunchctlOutcomeNonZeroExit
                     output:output errorOutput:errorOutput errorMessage:diagnostic];
    });
}

- (void)deliverResult:(BCWLaunchctlResult)completion
              outcome:(BCWLaunchctlOutcome)outcome
               output:(nullable NSData *)output
           errorOutput:(nullable NSData *)errorOutput
          errorMessage:(nullable NSString *)errorMessage {
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(outcome, output, errorOutput, errorMessage);
    });
}

- (NSString *)trimmedStringFromData:(nullable NSData *)data {
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

#pragma mark - State

/// Maps the outcome of `launchctl print` to a service state. Pure and
/// synchronous so it can be unit tested without spawning any processes.
///
/// A non-successful outcome only means "not registered" when launchctl
/// explicitly says the service cannot be found. Any other failure (timeout,
/// launch failure, opaque non-zero exit) means the state is unknown — not
/// that the service is missing.
- (BCWServiceState)stateFromPrintOutcome:(BCWLaunchctlOutcome)outcome
                                 output:(nullable NSData *)output
                             errorOutput:(nullable NSData *)errorOutput {
    NSString *stdoutText = [self trimmedStringFromData:output] ?: @"";
    NSString *stderrText = [self trimmedStringFromData:errorOutput] ?: @"";
    NSString *lower = [[stdoutText stringByAppendingFormat:@"\n%@", stderrText]
                       lowercaseString];

    if ([lower containsString:@"not found"] || [lower containsString:@"could not find"]) {
        // `launchctl print` reports unknown services as e.g.
        // 'Could not find service "launched.bandcamp_watcher" in domain gui/501.'
        return BCWServiceStateNotRegistered;
    }

    if (outcome == BCWLaunchctlOutcomeSucceeded) {
        if ([lower containsString:@"state = running"] || [lower containsString:@"pid = "]) {
            return BCWServiceStateRunning;
        }
        if ([lower containsString:[self.serviceLabel lowercaseString]]) {
            return BCWServiceStateEnabledNotRunning;
        }
        return BCWServiceStateUnknown;
    }

    if (outcome == BCWLaunchctlOutcomeNonZeroExit) {
        // Non-zero exit without the "not found" message is ambiguous (it may
        // be a transient launchctl problem), so do not claim the service is
        // missing.
        return BCWServiceStateUnknown;
    }

    // The check itself failed (timeout or launch failure): report an error
    // rather than guessing at the service state.
    return BCWServiceStateError;
}

- (void)checkStateWithCompletion:(BCWServiceStateCompletion)completion {
    [self runLaunchctlWithArguments:@[@"print", [self serviceTarget]]
         completion:^(BCWLaunchctlOutcome outcome, NSData * _Nullable output,
                      NSData * _Nullable errorOutput, NSString * _Nullable errorMessage) {
        (void)errorMessage;
        BCWServiceState state = [self stateFromPrintOutcome:outcome
                                                     output:output
                                                errorOutput:errorOutput];
        self.currentState = state;
        completion(state);
    }];
}

#pragma mark - Controls

- (void)startServiceWithCompletion:(BCWServiceControlCompletion)completion {
    [self runControlCommand:@[@"kickstart", [self serviceTarget]] completion:completion];
}

- (void)stopServiceWithCompletion:(BCWServiceControlCompletion)completion {
    [self runControlCommand:@[@"stop", [self serviceTarget]] completion:completion];
}

- (void)restartServiceWithCompletion:(BCWServiceControlCompletion)completion {
    [self runControlCommand:@[@"kickstart", @"-k", [self serviceTarget]] completion:completion];
}

- (void)runControlCommand:(NSArray<NSString *> *)arguments
               completion:(BCWServiceControlCompletion)completion {
    [self runLaunchctlWithArguments:arguments
                         completion:^(BCWLaunchctlOutcome outcome,
                                      NSData * _Nullable output,
                                      NSData * _Nullable errorOutput,
                                      NSString * _Nullable errorMessage) {
        (void)output;
        (void)errorOutput;
        // Use the diagnostic carried by the result itself: by the time this
        // block runs on the main queue, `lastControlError` may have been
        // clobbered by a concurrent refresh.
        BOOL ok = (outcome == BCWLaunchctlOutcomeSucceeded);
        NSString *diagnostic = ok ? nil
            : (errorMessage.length > 0
                ? errorMessage
                : @"launchctl did not provide an error message.");
        // Refresh the cached state so the UI reflects the new state promptly.
        [self checkStateWithCompletion:^(BCWServiceState state) {
            (void)state;
            completion(ok, diagnostic);
        }];
    }];
}

#pragma mark - Diagnostics

- (void)serviceDiagnosticWithCompletion:(BCWServiceDiagnosticCompletion)completion {
    [self runLaunchctlWithArguments:@[@"print", [self serviceTarget]]
         completion:^(BCWLaunchctlOutcome outcome, NSData * _Nullable output,
                      NSData * _Nullable errorOutput, NSString * _Nullable errorMessage) {
        (void)errorMessage;
        NSMutableString *buffer = [NSMutableString string];
        NSString *stdoutText = [self trimmedStringFromData:output];
        NSString *stderrText = [self trimmedStringFromData:errorOutput];
        if (stdoutText.length > 0) {
            [buffer appendString:stdoutText];
        }
        if (stderrText.length > 0) {
            if (buffer.length > 0) {
                [buffer appendString:@"\n"];
            }
            [buffer appendString:stderrText];
        }
        NSString *text = buffer;
        if (text.length == 0) {
            text = [NSString stringWithFormat:@"launchctl print produced no output (exited %s).",
                    (outcome == BCWLaunchctlOutcomeSucceeded) ? "successfully" : "with an error"];
        }
        completion(text);
    }];
}

@end
