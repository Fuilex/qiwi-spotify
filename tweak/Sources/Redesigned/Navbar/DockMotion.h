#pragma once

#include <math.h>
#include <stdbool.h>

// Each axis runs from 0 (expanded) to 1 (compact). Keeping the three
// coordinates lets a direction change start at the last displayed geometry.
typedef struct {
    double tabs, squeeze, drop;
} SGRDockPose;

static inline double SGRDockEase(double t) {
    t = fmax(0.0, fmin(1.0, t));
    double u = 1.0 - t;
    return 1.0 - u * u * u * u * (1.0 + 4.0 * t);
}

static inline double SGRDockDuration(SGRDockPose from, bool compact) {
    double goal = compact ? 1.0 : 0.0;
    double distance = fmax(fabs(goal - from.tabs),
                           fmax(fabs(goal - from.squeeze), fabs(goal - from.drop)));
    return 0.270 * sqrt(distance);
}

static inline SGRDockPose SGRDockSample(SGRDockPose from, bool compact, double t) {
    // At 60 fps the row contracts in ~11 frames. The card narrows immediately
    // but waits four frames to descend. On the way up it widens last.
    double tabs = SGRDockEase(t / (compact ? 0.67 : 0.77));
    double squeeze = SGRDockEase(compact ? t / 0.87 : (t - 0.28) / 0.72);
    double drop = SGRDockEase(compact ? (t - 0.24) / 0.76 : (t - 0.04) / 0.74);
    double goal = compact ? 1.0 : 0.0;
    return (SGRDockPose){
        from.tabs + (goal - from.tabs) * tabs,
        from.squeeze + (goal - from.squeeze) * squeeze,
        from.drop + (goal - from.drop) * drop
    };
}
