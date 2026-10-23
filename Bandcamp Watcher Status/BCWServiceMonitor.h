//
//  BCWServiceMonitor.h
//  Bandcamp Watcher Status
//
//  Service status monitoring via launchctl
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, BCWServiceState) {
    BCWServiceStateUnknown = 0,
    BCWServiceStateNotRegistered,
    BCWServiceStateEnabledNotRunning,
    BCWServiceStateRunning,
    BCWServiceStateDisabled,
    BCWServiceStateError
};

/// Outcome of a single `launchctl` invocation.
typedef NS_ENUM(NSInteger, BCWLaunchctlOutcome) {
    /// The process exited with status 0.
    BCWLaunchctlOutcomeSucceeded = 0,
    /// The process exited with a non-zero status.
    BCWLaunchctlOutcomeNonZeroExit,
    /// The process did not exit within the timeout and was killed.
    BCWLaunchctlOutcomeTimedOut,
    /// The process could not be launched at all.
    BCWLaunchctlOutcomeLaunchFailed,
};

typedef void (^BCWServiceStateCompletion)(BCWServiceState state);
typedef void (^BCWServiceControlCompletion)(BOOL ok, NSString * _Nullable diagnostic);
typedef void (^BCWServiceDiagnosticCompletion)(NSString *diagnostic);

@interface BCWServiceMonitor : NSObject

@property (readonly, nonatomic) BCWServiceState currentState;
@property (readonly, nonatomic, copy) NSString *serviceLabel;
@property (readonly, nullable, atomic, copy) NSString *lastControlError;

- (instancetype)initWithServiceLabel:(nullable NSString *)label;

// All methods run launchctl on a background queue with a hard timeout and
// invoke their completion on the main queue. They never block the caller, so
// a wedged launchctl can hang a worker thread at worst — never the UI.
- (void)checkStateWithCompletion:(BCWServiceStateCompletion)completion;
- (void)startServiceWithCompletion:(BCWServiceControlCompletion)completion;
- (void)stopServiceWithCompletion:(BCWServiceControlCompletion)completion;
- (void)restartServiceWithCompletion:(BCWServiceControlCompletion)completion;

// Raw launchd diagnostic for failures that occur after kickstart succeeds.
- (void)serviceDiagnosticWithCompletion:(BCWServiceDiagnosticCompletion)completion;

@end

NS_ASSUME_NONNULL_END
