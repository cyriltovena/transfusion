#import <Foundation/Foundation.h>

// Wire values match status() in updater.blood. All public calls and state
// transitions run on the main thread. Each worker returns to its own session.
typedef NS_ENUM(uint64_t, TFState) {
    TFIdle, TFChecking, TFCurrent, TFAvailable, TFInstalling, TFRestartRequired,
    TFRestarting, TFResponse, TFCancelled, TFConfiguration = 10, TFNetwork, TFRateLimit,
    TFHttp, TFBadResponse, TFProvider, TFUpgrade, TFSignature, TFRelaunch, TFUnsupported,
    TFInspect, TFRecheck
};

// Interface between an installer-capable host and its signed direct-app plug-in.
@protocol TFUpdateDriver <NSObject>
@property(copy) void (^report)(TFState, uint64_t);
@property(readonly) BOOL sessionInProgress;
@property(readonly) BOOL readyToRestart;
- (BOOL)prepare;
- (BOOL)startVersion:(NSString *)version;
- (void)approve;
@end
