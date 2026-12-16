#pragma once

#include <math.h>
#include <stdbool.h>

// Each axis runs from 0 (expanded) to 1 (compact). Keeping the three
// coordinates lets a direction change start at the last displayed geometry.
typedef struct {
    double tabs, squeeze, drop;
} SGRDockPose;

static inline double SGRDockRamp(double begin, double end, double t) {
    double u = fmax(0, fmin(1, (t - begin) / (end - begin)));
    return u * u * (3 - 2 * u);
}

static inline double SGRDockDuration(SGRDockPose from, bool compact) {
    double goal = compact ? 1.0 : 0.0;
    double distance = fmax(fabs(goal - from.tabs),
                           fmax(fabs(goal - from.squeeze), fabs(goal - from.drop)));
    return 0.36 * sqrt(fmin(1, distance));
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
    double time = t * 0.36;
    double rate = SGRDockDuration(from, compact) / 0.36;
    // Narrow before descending, lift before widening. The row rebounds
    // independently of the card. Ease the final subpixel tail to exact rest.
    double tail = 1 - SGRDockRamp(0.78, 1, t);
    double row = SGRDockAxis(from.tabs, velocity.tabs * rate, goal, time, 0, compact ? 29 : 25, 0.785);
    double width = SGRDockAxis(from.squeeze, velocity.squeeze * rate, goal, time,
                               compact ? 0 : 0.070, compact ? 24 : 27, 0.85);
    double height = SGRDockAxis(from.drop, velocity.drop * rate, goal, time,
                                compact ? 0.062 : 0, compact ? 28 : 30, 0.82);
    return (SGRDockPose){
        goal + (fmax(-0.027, fmin(1.027, row)) - goal) * tail,
        goal + (fmax(-0.02, fmin(1.02, width)) - goal) * tail,
        goal + (fmax(-0.02, fmin(1.02, height)) - goal) * tail
    };
}
