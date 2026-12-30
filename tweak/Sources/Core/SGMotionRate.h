#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

// Only request the screen's peak while a transition is running. iOS still
// manages the available refresh rate, e.g. under Low Power Mode.
static inline CAFrameRateRange SGMotionRate(UIWindow *window) {
    UIScreen *screen = window.screen ?: UIScreen.mainScreen;
    NSInteger maximum = screen.maximumFramesPerSecond;
    float peak = maximum > 0 ? MIN(120, maximum) : 60;
    float floor = peak >= 120 ? 80 : peak;
    return CAFrameRateRangeMake(floor, peak, peak);
}
