#import <Foundation/Foundation.h>
#import "AutoMix.h"

typedef struct {
    BOOL valid;
    BOOL hasNextBPM;
    BOOL harmonic;
    BOOL tempoMatch;
    double bpmA;
    double bpmB;
    double matchedBpmB;
    double crossfadeSeconds;
    NSInteger bars;
    NSInteger camelotA;
    NSInteger camelotB;
    char camelotModeA;
    char camelotModeB;
    // Per-pair DJ Transition DSP profile applied smoothly during the overlap window.
    float bassCutDB;     // negative dB at 90 Hz (clears competing kicks)
    float mudCutDB;      // negative dB at 230 Hz (clears low-mid mud)
    float airLiftDB;     // positive dB at 7.5 kHz (glue/clarity)
    float reverbWet;     // 0..0.30 band-limited vocal/synth transition wash
    float gainBoostDB;   // positive dB equal-power midpoint compensation
} SGAutoMixBeatPlan;

// Installs the lock-free audio processor on SGAudioPipeline (DJ transition DSP + live BPM/outro energy).
void SGAutoMixBeatInstallAudioStage(void);

// Updates the beat engine & DJ DSP with the latest player state; prefetches BPM/key for current + upcoming tracks.
void SGAutoMixBeatUpdate(id state, id player, SGAutoMixStyleMode style, BOOL active, void (^onPlanChanged)(void));

// Computes a musical bar-aligned transition plan & DJ DSP profile for the current -> next track.
SGAutoMixBeatPlan SGAutoMixBeatPlanForState(id state, NSInteger userBlendSeconds, SGAutoMixStyleMode style);

// Stops DJ transition DSP and live monitoring cleanly.
void SGAutoMixBeatReset(void);

// Current track BPM (from ReccoBeats, Deezer, or live beat detector; 0 if unknown).
double SGAutoMixBeatCurrentBPM(id state);

// Human-readable summary lines for Transition details.
NSArray<NSString *> *SGAutoMixBeatDetailLines(id state, NSInteger userBlendSeconds, SGAutoMixStyleMode style);
