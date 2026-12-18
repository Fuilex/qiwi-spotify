#pragma once

#include <math.h>
#include <stdbool.h>

// Each axis runs from 0 (expanded) to 1 (compact). Keeping the three
// coordinates lets a direction change start at the last displayed geometry.
typedef struct {
    double tabs, squeeze, drop;
} SGRDockPose;

static const double kSGRDockFullDuration = 0.46;

// Bound a delayed first tick and missed refreshes without stretching
// ordinary 60/80/120 Hz timelines. Settle after app suspension.
static inline double SGRDockFrameStep(double gap, double refresh) {
    if (gap >= 0.25) return gap;
    double frame = fmax(1.0 / 120, fmin(1.0 / 60, refresh));
    return fmin(gap, 1.35 * frame);
}

static inline double SGRDockRamp(double begin, double end, double t) {
    double u = fmax(0, fmin(1, (t - begin) / (end - begin)));
    return u * u * (3 - 2 * u);
}

// Search travels with the full row spring. The glass waist closes later
// and must never accelerate the glyph or its label.
typedef struct {
    double radius, leftWidth, rightWidth;
} SGRDockOutline;

static inline SGRDockOutline SGRDockOutlineAt(double width, double height, double compactHeight,
                                               double tabs, double searchInset) {
    double t = fmax(0, fmin(1, tabs));
    t /= 0.58 + 0.42 * t;
    double join = 0.18;
    double h = fmin(width * 0.5, height + (compactHeight - height) * t - 5.0 * t * (1 - t));
    double right = fmax(h, fmin(0.44 * width, 2 * searchInset));
    right = fmin(width - h, right);
    double q = fmax(0, (t - join) / (1 - join));
    double gap = (width - right - h) * q * sqrt(q) * (1.0 + 0.58 * (1 - q));
    return (SGRDockOutline){h * 0.5, width - right - gap, right};
}

// Begin overlapping before contact so that the shared glass never
// pauses at tangency. Ease all the way to a single full-width capsule.
static inline double SGRDockPaneWidth(SGRDockOutline o, double width, double tabs) {
    double gap = fmax(0, width - o.rightWidth - o.leftWidth);
    double span = fmax(1, width - o.rightWidth - 2 * o.radius);
    double q = fmin(1, gap / span);
    // Cross the merge distance at a steady speed. Start the overlap
    // while the approach still has velocity, then ease into the far edge.
    double approach = gap * (0.46 + 0.54 * q);
    double t = fmax(0, tabs);
    double overlap = 1 - SGRDockRamp(0, 0.76, t / (0.15 + t));
    return width - approach - o.rightWidth * (1 - overlap);
}

// Only the glass stretches. At contact Search is still nearly as tall
// as its resting circle. Ease the shoulder out as the surfaces unite.
// Use position rather than elapsed time so a reversal retraces the join.
static inline double SGRDockSearchStretch(double tabs) {
    return SGRDockRamp(0.01, 0.22, tabs) * (1 - SGRDockRamp(0.22, 0.60, tabs));
}

static inline double SGRDockDuration(SGRDockPose from, bool compact) {
    double goal = compact ? 1.0 : 0.0;
    double distance = fmax(fabs(goal - from.tabs),
                           fmax(fabs(goal - from.squeeze), fabs(goal - from.drop)));
    return kSGRDockFullDuration * sqrt(fmin(1, distance));
}

// Keep the selected glyph under the left shoulder until the artwork clears it.
// The same geometry works in both directions, including a mid-flight reversal.
static inline double SGRDockFocus(SGRDockPose pose) {
    double t = fmax(0, fmin(1, pose.tabs));
    double cover = SGRDockRamp(0, 1, pose.drop);
    return pose.tabs + 4 * t * (1 - t) * (0.128 * cover - 0.052);
}

// Analytic damped spring. Evaluate by elapsed time, including on missed frames.
// Apply the delay only at rest. A reversal should not freeze a moving surface.
static inline double SGRDockAxis(double x, double velocity, double goal, double time,
                                 double delay, double omega, double damping) {
    double t = fmax(0, time);
    // Ease into the width change while the mini player lifts. Start moving
    // immediately, with no stationary interval or sudden switch at 64 ms.
    if (delay > 0 && goal == 0 && fabs(velocity) < 0.01)
        t -= delay * (1 - exp(-t / delay));
    else if (fabs(velocity) < 0.01)
        t = fmax(0, t - delay);
    double decay = omega * damping;
    double freq = omega * sqrt(1 - damping * damping);
    double delta = x - goal;
    return goal + exp(-decay * t) * (delta * cos(freq * t) +
           (velocity + decay * delta) * sin(freq * t) / freq);
}

static inline SGRDockPose SGRDockSample(SGRDockPose from, SGRDockPose velocity, bool compact, double t) {
    double goal = compact ? 1 : 0;
    if (t <= 0) return from;
    if (t >= 1) return (SGRDockPose){goal, goal, goal};
    double time = t * kSGRDockFullDuration;
    double rate = SGRDockDuration(from, compact) / kSGRDockFullDuration;
    // Narrow before descending, lift before widening. The row rebounds
    // independently of the card. Ease the final subpixel tail to exact rest.
    double tail = 1 - SGRDockRamp(0.78, 1, t);
    // Give the lower pane a gentler launch. Ramp the clock only from
    // rest so reversing a swipe still inherits its actual velocity.
    double rowTime = time;
    if (!compact && fabs(velocity.tabs) < 0.01) {
        // A single continuous ramp avoids a second speed bump at the
        // point where the glass shoulders join.
        rowTime = time * (1 - 0.32 * exp(-time / 0.23));
    }
    double row = SGRDockAxis(from.tabs, velocity.tabs * rate, goal, rowTime, 0,
                             compact ? 20.5 : 14.6, compact ? 0.82 : 0.87);
    double width = SGRDockAxis(from.squeeze, velocity.squeeze * rate, goal, time,
                               compact ? 0 : 0.070, compact ? 18 : 17.4, 0.86);
    double height = SGRDockAxis(from.drop, velocity.drop * rate, goal, time,
                                compact ? 0.064 : 0, compact ? 17.5 : 20.6, 0.86);
    return (SGRDockPose){
        goal + (fmax(-0.027, fmin(1.027, row)) - goal) * tail,
        goal + (fmax(-0.02, fmin(1.02, width)) - goal) * tail,
        goal + (fmax(-0.02, fmin(1.02, height)) - goal) * tail
    };
}
