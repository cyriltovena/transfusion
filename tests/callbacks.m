#import <AppKit/AppKit.h>
#import <stdbool.h>

extern bool fixture_check(uint64_t slot, bool live);
extern uint8_t fixture_poll(uint64_t slot);
extern bool fixture_cancel(uint64_t slot);

extern bool fixture_owner(uint64_t slot);
extern bool fixture_step(uint64_t slot, uint64_t quit, uint8_t phase);

// Each selector returns to the real AppKit event loop. Only the opaque
// one-word handle survives across calls, even when the host copies its ivar.
@interface CallbackFixture : NSObject {
    uint64_t active;
    uint64_t stale;
    uint64_t quit;
    uint8_t phase;
    BOOL live;
    BOOL passed;
}
@end

@implementation CallbackFixture
- (void)finish:(BOOL)ok {
    passed = ok;
    [NSApp stop:nil];
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint
        modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
}
- (void)checkForUpdates {
    if (!fixture_check((uintptr_t)&active, false)) return [self finish:NO];
    stale = active;
    [self performSelector:@selector(backToMonitor) withObject:nil afterDelay:0];
}
- (void)backToMonitor {
    if (!fixture_cancel((uintptr_t)&active) || fixture_poll((uintptr_t)&stale) != 2)
        return [self finish:NO];
    live = getenv("TF_LIVE") != NULL;
    if (!fixture_check((uintptr_t)&active, live)) return [self finish:NO];
    [self performSelector:@selector(pollUpdates) withObject:nil afterDelay:0];
}
- (void)pollUpdates {
    if (fixture_cancel((uintptr_t)&stale) || fixture_poll((uintptr_t)&stale) != 2)
        return [self finish:NO];
    uint8_t result = fixture_poll((uintptr_t)&active);
    if (result == 1) {
        [self performSelector:@selector(pollUpdates) withObject:nil afterDelay:0.02];
        return;
    }
    if (result != (live ? 4 : 3)) return [self finish:NO];
    [self performSelector:@selector(readAgain) withObject:nil afterDelay:0];
}
- (void)readAgain {
    if (fixture_poll((uintptr_t)&active) != (live ? 4 : 3) || !fixture_owner((uintptr_t)&active))
        return [self finish:NO];
    [self performSelector:@selector(stepUpdater) withObject:nil afterDelay:0];
}
- (void)stepUpdater {
    uint64_t copy = active;
    if (!fixture_step((uintptr_t)&copy, (uintptr_t)&quit, phase)) return [self finish:NO];
    if (++phase == 10) return [self finish:YES];
    [self performSelector:@selector(stepUpdater) withObject:nil afterDelay:0];
}
- (void)timeout { [self finish:NO]; }
- (BOOL)run {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    [self performSelector:@selector(checkForUpdates) withObject:nil afterDelay:0];
    [self performSelector:@selector(timeout) withObject:nil afterDelay:35];
    [NSApp run];
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    return passed;
}
@end

bool fixture_run(void) {
    @autoreleasepool { return [[CallbackFixture new] run]; }
}
