#pragma once

#include <math.h>
#include <stdbool.h>

// Each axis runs from 0 (expanded) to 1 (compact). Keeping the three
// coordinates lets a direction change start at the last displayed geometry.
typedef struct {
    double tabs, squeeze, drop;
} SGRDockPose;

static const double kSGRDockFullDuration = 0.46;

static inline double SGRDockRamp(double begin, double end, double t) {
    double u = fmax(0, fmin(1, (t - begin) / (end - begin)));
    return u * u * (3 - 2 * u);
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
    return pose.tabs + 4 * t * (1 - t) * (0.235 * cover - 0.026);
}

// Analytic damped spring. Evaluate by elapsed time, including on missed frames.
// Apply the delay only at rest. A reversal should not freeze a moving surface.
static inline double SGRDockAxis(double x, double velocity, double goal, double time,
                                 double delay, double omega, double damping) {
    double t = fmax(0, time - (fabs(velocity) < 0.01 ? delay : 0));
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
    double row = SGRDockAxis(from.tabs, velocity.tabs * rate, goal, time, 0, compact ? 20.5 : 18.5, 0.82);
    double width = SGRDockAxis(from.squeeze, velocity.squeeze * rate, goal, time,
                               compact ? 0 : 0.064, compact ? 18 : 18.5, 0.86);
    double height = SGRDockAxis(from.drop, velocity.drop * rate, goal, time,
                                compact ? 0.064 : 0, compact ? 17.5 : 22, 0.86);
    return (SGRDockPose){
        goal + (fmax(-0.027, fmin(1.027, row)) - goal) * tail,
        goal + (fmax(-0.02, fmin(1.02, width)) - goal) * tail,
        goal + (fmax(-0.02, fmin(1.02, height)) - goal) * tail
    };
}
