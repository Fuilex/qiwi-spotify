#pragma once

#include <math.h>
#include <stdbool.h>

// Each axis runs from 0 (expanded) to 1 (compact). Keeping the three
// coordinates lets a direction change start at the last displayed geometry.
typedef struct {
    double tabs, squeeze, drop;
} SGRDockPose;

static const double kSGRDockFullDuration = 0.43;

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

// The two circles sit slightly inside the expanded ends. Keep at least
// 182 pt for metadata on narrow screens before spending space on margins.
static inline double SGRDockInset(double width, double side) {
    return fmax(0, fmin(8, (width - 2 * side - 182 - 16) / 3.5));
}

typedef struct {
    double radius, leftWidth, rightWidth;
} SGRDockOutline;

// One horizontal spring drives the advancing edge and both glyphs. Let the
// height catch up through contact, so there is no resize at the glass seam.
static inline SGRDockOutline SGRDockOutlineAt(double width, double height, double compactHeight,
                                               double tabs, double searchInset) {
    double t = fmax(0, fmin(1, tabs));
    double grow = (1 - t) / (1 + 1.45 * t);
    double h = compactHeight + (height - compactHeight) * SGRDockRamp(0, 1, grow);
    double left = compactHeight + (width - compactHeight) * (1 - t);
    // Keep the outside edge fixed. A non-trailing Search tab must not
    // stretch the right pane across the entire dock.
    double reach = fmin(2 * searchInset, compactHeight + (width * 0.44 - compactHeight) * (1 - t));
    double right = fmax(h, fmin(width - h, reach));
    return (SGRDockOutline){h * 0.5, fmax(h, left), right};
}

static inline double SGRDockDuration(SGRDockPose from, bool compact) {
    double goal = compact ? 1.0 : 0.0;
    double distance = fmax(fabs(goal - from.tabs),
                           fmax(fabs(goal - from.squeeze), fabs(goal - from.drop)));
    return kSGRDockFullDuration * sqrt(fmin(1, distance));
}

// The left glyph tracks the row. The card above it has independent axes.
static inline double SGRDockFocus(SGRDockPose pose) {
    return fmax(0, fmin(1, pose.tabs));
}

// Analytic damped spring. Evaluate by elapsed time, including on missed frames.
// Apply the delay only at rest. A reversal should not freeze a moving surface.
static inline double SGRDockAxis(double x, double velocity, double goal, double time,
                                 double delay, double omega, double damping) {
    double t = fmax(0, time);
    if (fabs(velocity) < 0.01 && fabs(x - goal) > 0.999)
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
    // Fit to iOS 26 Apple Music dock morphs: lively glass pinch/expand with
    // natural spring settling breath instead of premature tail clamping.
    double tail = 1 - SGRDockRamp(0.84, 1, t);
    double row = SGRDockAxis(from.tabs, velocity.tabs * rate, goal, time, 0,
                            compact ? 22.0 : 25.0, compact ? 0.775 : 0.805);
    double width = SGRDockAxis(from.squeeze, velocity.squeeze * rate, goal, time,
                              compact ? 0 : 0.010, compact ? 17.6 : 17.2, 0.70);
    double height = SGRDockAxis(from.drop, velocity.drop * rate, goal, time,
                               compact ? 0.020 : 0.008, compact ? 17.4 : 22.6,
                               compact ? 0.79 : 0.715);
    return (SGRDockPose){
        goal + (fmax(-0.036, fmin(1.036, row)) - goal) * tail,
        goal + (fmax(-0.052, fmin(1.052, width)) - goal) * tail,
        goal + (fmax(-0.044, fmin(1.044, height)) - goal) * tail
    };
}
