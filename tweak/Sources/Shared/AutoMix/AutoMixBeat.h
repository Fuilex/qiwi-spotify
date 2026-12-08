#import <Foundation/Foundation.h>

typedef struct {
    BOOL valid;
    BOOL hasNextBPM;
    BOOL harmonic;
    BOOL tempoMatch;
    BOOL phaseLocked;
    double bpmA;
    double bpmB;
    double matchedBpmB;
    double crossfadeSeconds;
    NSInteger bars;
    float glidePeakRate;
    NSInteger camelotA;
    NSInteger camelotB;
    char camelotModeA;
    char camelotModeB;
} SGAutoMixBeatPlan;

// Installs the lock-free audio tap on SGAudioPipeline for live kick/beat-phase and BPM tracking.
void SGAutoMixBeatInstallAudioStage(void);

// Updates the beat engine with the latest player state; prefetches BPM/key for current + upcoming tracks
// and runs the tempo-glide driver only while Smart blend is active and playing.
void SGAutoMixBeatUpdate(id state, BOOL activeSmartBlend, void (^onPlanChanged)(void));

// Computes a musical bar-aligned, beat-phase-snapped transition plan for the current -> next track.
SGAutoMixBeatPlan SGAutoMixBeatPlanForState(id state, NSInteger userBlendSeconds);

// Resets any temporary AutoMix tempo glide back to 1.0x and pauses live listening.
void SGAutoMixBeatReset(void);

// Human-readable summary lines for Transition details (BPMs, Camelot keys, glide, beat-phase lock).
NSArray<NSString *> *SGAutoMixBeatDetailLines(id state, NSInteger userBlendSeconds);
