#include "metal_impl.h"
@implementation HKTestLink
- (void)addToRunLoop:(NSRunLoop *)loop forMode:(NSRunLoopMode)mode {
    self.timer = [NSTimer timerWithTimeInterval:1.0 / 60 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [loop addTimer:self.timer forMode:mode];
}
- (void)tick {
    self.timestamp = CACurrentMediaTime();
    self.targetTimestamp = self.timestamp + 1.0 / 60;
    ((void (*)(id, SEL, id))[self.target methodForSelector:self.selector])(self.target, self.selector, self);
}
- (void)invalidate {
    [self.timer invalidate];
    self.target = nil;
}
@end
