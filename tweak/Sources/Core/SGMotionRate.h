#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>

// Only request the screen's peak while a transition is running. iOS still
// manages the available refresh rate, e.g. under Low Power Mode.
static inline CAFrameRateRange SGMotionRate(UIWindow *window) {
    UIScreen *screen = window.screen ?: UIScreen.mainScreen;
    NSInteger maximum = screen.maximumFramesPerSecond;
    float peak = maximum > 0 ? MIN(120, maximum) : 60;
    float floor = peak >= 120 ? 80 : peak;
    return CAFrameRateRangeMake(floor, peak, peak);
}

static inline void SGApply120Hz(CAAnimation *anim, UIWindow *window) {
    if (!anim) return;
    anim.preferredFrameRateRange = SGMotionRate(window);
}

// Apple UIScrollView 0.55 logarithmic rubber-banding for overscroll past bounds.
static inline CGFloat SGRubberBand(CGFloat offset, CGFloat dimension) {
    if (dimension <= 0.0) return 0.0;
    const CGFloat c = 0.55;
    CGFloat absOffset = fabs(offset);
    CGFloat result = (c * absOffset * dimension) / (dimension + c * absOffset);
    return offset < 0.0 ? -result : result;
}

// Interruptible Apple Music spring animator backed by UIViewPropertyAnimator + UISpringTimingParameters.
static inline UIViewPropertyAnimator *SGSpringAnimator(NSTimeInterval duration,
                                                       CGFloat bounce,
                                                       CGVector initialVelocity,
                                                       void (^animations)(void),
                                                       void (^completion)(UIViewAnimatingPosition)) {
    UISpringTimingParameters *timing = nil;
    if (@available(iOS 17.0, *)) {
        timing = [[UISpringTimingParameters alloc] initWithDuration:duration
                                                             bounce:bounce
                                                    initialVelocity:initialVelocity];
    } else {
        CGFloat damping = MAX(0.25, MIN(1.0, 1.0 - bounce));
        timing = [[UISpringTimingParameters alloc] initWithDampingRatio:damping
                                                        initialVelocity:initialVelocity];
    }
    UIViewPropertyAnimator *animator = [[UIViewPropertyAnimator alloc] initWithDuration:duration
                                                                     timingParameters:timing];
    animator.userInteractionEnabled = YES;
    animator.interruptible = YES;
    if (animations) [animator addAnimations:animations];
    if (completion) [animator addCompletion:completion];
    return animator;
}
