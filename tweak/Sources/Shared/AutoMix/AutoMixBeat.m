#import "AutoMixBeat.h"
#import "AutoMix.h"
#import "Core/SGLog.h"
#import "Shared/Audio/SGAudioPipeline.h"
#import "Shared/Player/PlayerState.h"
#import "Shared/Player/SpeedPitch.h"
#import <AudioToolbox/AudioToolbox.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <stdatomic.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#pragma mark - track feature model & cache

@interface SGAutoMixFeatures : NSObject
@property (nonatomic) double bpm;
@property (nonatomic) NSInteger key;      // Spotify pitch class 0..11, -1 unknown
@property (nonatomic) NSInteger mode;     // 0 minor, 1 major, -1 unknown
@property (nonatomic) double energy;
@property (nonatomic) double speechiness;
@property (nonatomic, copy) NSString *source;
@end

@implementation SGAutoMixFeatures
@end

static NSMutableDictionary<NSString *, SGAutoMixFeatures *> *sg_cache;
static NSMutableSet<NSString *> *sg_inFlight;
static NSMutableSet<NSString *> *sg_deezerTried;
static NSURLSession *sg_session;

static id safeGet(id obj, NSString *name) {
    if (!obj) return nil;
    SEL sel = NSSelectorFromString(name);
    return [obj respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(obj, sel) : nil;
}

static NSString *spotifyTrackID(NSString *uri) {
    if (![uri isKindOfClass:NSString.class] || ![uri hasPrefix:@"spotify:track:"]) return nil;
    NSString *rest = [uri substringFromIndex:14];
    NSRange colon = [rest rangeOfString:@":"];
    if (colon.location != NSNotFound) rest = [rest substringToIndex:colon.location];
    return rest.length >= 10 ? rest : nil;
}

static void camelotFor(NSInteger pitchClass, NSInteger mode, NSInteger *outNum, char *outLetter) {
    if (outNum) *outNum = 0;
    if (outLetter) *outLetter = 0;
    if (pitchClass < 0 || pitchClass > 11 || (mode != 0 && mode != 1)) return;
    static const NSInteger kMajor[12] = {8, 3, 10, 5, 12, 7, 2, 9, 4, 11, 6, 1};
    static const NSInteger kMinor[12] = {5, 12, 7, 2, 9, 4, 11, 6, 1, 8, 3, 10};
    if (outNum) *outNum = (mode == 1) ? kMajor[pitchClass] : kMinor[pitchClass];
    if (outLetter) *outLetter = (mode == 1) ? 'B' : 'A';
}

static BOOL camelotCompatible(NSInteger numA, char modeA, NSInteger numB, char modeB) {
    if (numA <= 0 || numB <= 0 || !modeA || !modeB) return NO;
    if (numA == numB) return YES;
    if (modeA == modeB) {
        NSInteger diff = labs(numA - numB);
        return diff == 1 || diff == 11;
    }
    return NO;
}

static NSURLSession *beatSession(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 5.0;
        cfg.timeoutIntervalForResource = 8.0;
        sg_session = [NSURLSession sessionWithConfiguration:cfg];
        sg_cache = [NSMutableDictionary dictionary];
        sg_inFlight = [NSMutableSet set];
        sg_deezerTried = [NSMutableSet set];
    });
    return sg_session;
}

static double jsonDouble(NSDictionary *dict, NSString *key, double fallback) {
    id val = dict[key];
    if ([val isKindOfClass:NSNumber.class]) {
        double d = [val doubleValue];
        return isfinite(d) ? d : fallback;
    }
    return fallback;
}

#pragma mark - shared lock-free atomics (main thread <-> render thread)

static atomic_bool sg_dspEnabled;         // YES while Smart AutoMix / Club DJ is playing
static atomic_bool sg_needLiveBPM;        // YES only when API has no BPM for current track
static atomic_uint sg_trackEpoch;
static atomic_uint_fast64_t sg_sampleRateBits, sg_layoutBits;
static atomic_uint_fast64_t sg_anchorMediaBits, sg_anchorPosBits;
static atomic_uint_fast64_t sg_fadeStartBits, sg_fadeEndBits;
static atomic_uint_fast64_t sg_liveBpmBits;
static atomic_uint_fast64_t sg_bodyRmsBits, sg_outroQuietSecBits;
static atomic_uint sg_bassCutBits, sg_mudCutBits, sg_airLiftBits, sg_reverbWetBits, sg_gainBoostBits;

static void storeDoubleAtomic(atomic_uint_fast64_t *slot, double v) {
    uint64_t bits = 0;
    memcpy(&bits, &v, sizeof bits);
    atomic_store_explicit(slot, bits, memory_order_relaxed);
}

static double loadDoubleAtomic(atomic_uint_fast64_t *slot) {
    uint64_t bits = atomic_load_explicit(slot, memory_order_relaxed);
    double v = 0;
    memcpy(&v, &bits, sizeof v);
    return v;
}

static void storeFloatAtomic(atomic_uint *slot, float v) {
    uint32_t bits = 0;
    memcpy(&bits, &v, sizeof bits);
    atomic_store_explicit(slot, bits, memory_order_relaxed);
}

static float loadFloatAtomic(atomic_uint *slot) {
    uint32_t bits = atomic_load_explicit(slot, memory_order_relaxed);
    float v = 0;
    memcpy(&v, &bits, sizeof v);
    return v;
}

#pragma mark - render-thread DJ Transition DSP (Zero-allocation, clickless, in-place)

typedef struct {
    float b0, b1, b2, a1, a2;
    float z1L, z2L, z1R, z2R;
} SGBiquad;

static inline void biquadReset(SGBiquad *q) {
    q->b0 = 1.0f; q->b1 = 0; q->b2 = 0; q->a1 = 0; q->a2 = 0;
    q->z1L = 0; q->z2L = 0; q->z1R = 0; q->z2R = 0;
}

static void biquadSetPeaking(SGBiquad *q, double sr, double freq, double Q, double gainDB) {
    if (fabs(gainDB) < 0.05) { q->b0 = 1; q->b1 = 0; q->b2 = 0; q->a1 = 0; q->a2 = 0; return; }
    double A = pow(10.0, gainDB / 40.0);
    double w0 = 2.0 * M_PI * freq / sr;
    double cs = cos(w0), sn = sin(w0);
    double alpha = sn / (2.0 * Q);
    double b0 = 1.0 + alpha * A;
    double b1 = -2.0 * cs;
    double b2 = 1.0 - alpha * A;
    double a0 = 1.0 + alpha / A;
    double a1 = -2.0 * cs;
    double a2 = 1.0 - alpha / A;
    q->b0 = (float)(b0 / a0); q->b1 = (float)(b1 / a0); q->b2 = (float)(b2 / a0);
    q->a1 = (float)(a1 / a0); q->a2 = (float)(a2 / a0);
}

static void biquadSetLowShelf(SGBiquad *q, double sr, double freq, double slope, double gainDB) {
    if (fabs(gainDB) < 0.05) { q->b0 = 1; q->b1 = 0; q->b2 = 0; q->a1 = 0; q->a2 = 0; return; }
    double A = pow(10.0, gainDB / 40.0);
    double w0 = 2.0 * M_PI * freq / sr;
    double cs = cos(w0), sn = sin(w0);
    double alpha = sn / 2.0 * sqrt((A + 1.0 / A) * (1.0 / slope - 1.0) + 2.0);
    double twoSqrtAAlpha = 2.0 * sqrt(A) * alpha;
    double b0 = A * ((A + 1.0) - (A - 1.0) * cs + twoSqrtAAlpha);
    double b1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * cs);
    double b2 = A * ((A + 1.0) - (A - 1.0) * cs - twoSqrtAAlpha);
    double a0 = (A + 1.0) + (A - 1.0) * cs + twoSqrtAAlpha;
    double a1 = -2.0 * ((A - 1.0) + (A + 1.0) * cs);
    double a2 = (A + 1.0) + (A - 1.0) * cs - twoSqrtAAlpha;
    q->b0 = (float)(b0 / a0); q->b1 = (float)(b1 / a0); q->b2 = (float)(b2 / a0);
    q->a1 = (float)(a1 / a0); q->a2 = (float)(a2 / a0);
}

static void biquadSetHighShelf(SGBiquad *q, double sr, double freq, double slope, double gainDB) {
    if (fabs(gainDB) < 0.05) { q->b0 = 1; q->b1 = 0; q->b2 = 0; q->a1 = 0; q->a2 = 0; return; }
    double A = pow(10.0, gainDB / 40.0);
    double w0 = 2.0 * M_PI * freq / sr;
    double cs = cos(w0), sn = sin(w0);
    double alpha = sn / 2.0 * sqrt((A + 1.0 / A) * (1.0 / slope - 1.0) + 2.0);
    double twoSqrtAAlpha = 2.0 * sqrt(A) * alpha;
    double b0 = A * ((A + 1.0) + (A - 1.0) * cs + twoSqrtAAlpha);
    double b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cs);
    double b2 = A * ((A + 1.0) + (A - 1.0) * cs - twoSqrtAAlpha);
    double a0 = (A + 1.0) - (A - 1.0) * cs + twoSqrtAAlpha;
    double a1 = 2.0 * ((A - 1.0) - (A + 1.0) * cs);
    double a2 = (A + 1.0) - (A - 1.0) * cs - twoSqrtAAlpha;
    q->b0 = (float)(b0 / a0); q->b1 = (float)(b1 / a0); q->b2 = (float)(b2 / a0);
    q->a1 = (float)(a1 / a0); q->a2 = (float)(a2 / a0);
}

static inline void biquadProcess(SGBiquad *q, float *l, float *r) {
    float xL = *l, xR = *r;
    float yL = q->b0 * xL + q->z1L;
    q->z1L = q->b1 * xL - q->a1 * yL + q->z2L;
    q->z2L = q->b2 * xL - q->a2 * yL;
    float yR = q->b0 * xR + q->z1R;
    q->z1R = q->b1 * xR - q->a1 * yR + q->z2R;
    q->z2R = q->b2 * xR - q->a2 * yR;
    // Flush denormals.
    if (fabsf(q->z1L) < 1e-20f) q->z1L = 0;
    if (fabsf(q->z2L) < 1e-20f) q->z2L = 0;
    if (fabsf(q->z1R) < 1e-20f) q->z1R = 0;
    if (fabsf(q->z2R) < 1e-20f) q->z2R = 0;
    *l = yL; *r = yR;
}

static inline float softLimit(float x) {
    float a = fabsf(x);
    if (a <= 0.90f) return x;
    float y = 0.90f + 0.10f * tanhf((a - 0.90f) / 0.10f);
    return x >= 0 ? y : -y;
}

// Render-thread-only DSP & analyzer state (static BSS, zero heap allocations).
enum { kCombCount = 4, kCombMaxLen = 2400, kIOIRing = 16, kScratchFrames = 4096 };
static uint32_t rt_epoch;
static double rt_lastSR;
static SGBiquad rt_bassShelf, rt_mudBell, rt_airShelf;
static float rt_combL[kCombCount][kCombMaxLen];
static float rt_combR[kCombCount][kCombMaxLen];
static float rt_dampL[kCombCount], rt_dampR[kCombCount];
static uint32_t rt_combLenL[kCombCount], rt_combLenR[kCombCount];
static uint32_t rt_combPosL[kCombCount], rt_combPosR[kCombCount];
static float rt_revHpL, rt_revHpR, rt_revLpL, rt_revLpR;
static float rt_wetSmooth = 0.0f, rt_revWetSmooth = 0.0f, rt_gainSmooth = 1.0f;
static float rt_scratchL[kScratchFrames], rt_scratchR[kScratchFrames];

// Live BPM & outro-silence tracker (render thread only).
static float rt_kickLp1, rt_kickLp2;
static double rt_hopEnergy;
static uint32_t rt_hopSamples;
static double rt_avgKickEnergy;
static double rt_lastOnsetPos;
static double rt_iois[kIOIRing];
static uint32_t rt_ioiHead, rt_ioiCount;
static double rt_bodyRms;
static double rt_outroQuietSec;

static void rtInitCombs(double sr) {
    static const uint32_t kBaseL[kCombCount] = {1487, 1747, 1987, 2269};
    static const uint32_t kBaseR[kCombCount] = {1523, 1789, 2029, 2311};
    double scale = sr / 48000.0;
    for (int c = 0; c < kCombCount; c++) {
        uint32_t lL = (uint32_t)(kBaseL[c] * scale);
        uint32_t lR = (uint32_t)(kBaseR[c] * scale);
        rt_combLenL[c] = lL < 64 ? 64 : (lL >= kCombMaxLen ? kCombMaxLen - 1 : lL);
        rt_combLenR[c] = lR < 64 ? 64 : (lR >= kCombMaxLen ? kCombMaxLen - 1 : lR);
        rt_combPosL[c] = 0;
        rt_combPosR[c] = 0;
        rt_dampL[c] = 0;
        rt_dampR[c] = 0;
    }
    memset(rt_combL, 0, sizeof rt_combL);
    memset(rt_combR, 0, sizeof rt_combR);
    rt_revHpL = 0; rt_revHpR = 0; rt_revLpL = 0; rt_revLpR = 0;
    biquadReset(&rt_bassShelf);
    biquadReset(&rt_mudBell);
    biquadReset(&rt_airShelf);
    rt_lastSR = sr;
}

static void rtResetTrack(uint32_t epoch) {
    rt_epoch = epoch;
    rt_kickLp1 = 0; rt_kickLp2 = 0;
    rt_hopEnergy = 0; rt_hopSamples = 0;
    rt_avgKickEnergy = 0;
    rt_lastOnsetPos = -10.0;
    rt_ioiHead = 0; rt_ioiCount = 0;
    rt_bodyRms = 0;
    rt_outroQuietSec = 0;
    storeDoubleAtomic(&sg_liveBpmBits, 0);
    storeDoubleAtomic(&sg_bodyRmsBits, 0);
    storeDoubleAtomic(&sg_outroQuietSecBits, 0);
}

static inline float readSample(const void *data, UInt32 index, UInt32 bytes, BOOL isFloat, UInt32 fraction) {
    if (bytes == 4) {
        if (isFloat) return ((const float *)data)[index];
        int32_t v = ((const int32_t *)data)[index];
        return fraction ? (float)((double)v / (double)(1u << fraction)) : (float)(v / 2147483648.0);
    }
    return ((const int16_t *)data)[index] / 32768.0f;
}

static inline void writeSample(void *data, UInt32 index, float value, UInt32 bytes, BOOL isFloat, UInt32 fraction) {
    if (bytes == 4 && isFloat) {
        ((float *)data)[index] = value;
        return;
    }
    if (bytes == 4) {
        double scale = fraction ? (double)(1u << fraction) : 2147483648.0;
        ((int32_t *)data)[index] = (int32_t)llrint(fmax(-2147483648.0, fmin(value * scale, 2147483647.0)));
    } else {
        ((int16_t *)data)[index] = (int16_t)lrintf(fmaxf(-32768.0f, fminf(value * 32768.0f, 32767.0f)));
    }
}

static double estimateLiveBPM(void) {
    if (rt_ioiCount < 4) return 0;
    double bpms[kIOIRing];
    uint32_t n = rt_ioiCount < kIOIRing ? rt_ioiCount : kIOIRing;
    uint32_t valid = 0;
    for (uint32_t i = 0; i < n; i++) {
        double dt = rt_iois[i];
        if (dt < 0.25 || dt > 1.25) continue;
        double bpm = 60.0 / dt;
        while (bpm < 75.0) bpm *= 2.0;
        while (bpm > 155.0) bpm *= 0.5;
        bpms[valid++] = bpm;
    }
    if (valid < 4) return 0;
    for (uint32_t i = 1; i < valid; i++) {
        double key = bpms[i];
        int j = (int)i - 1;
        while (j >= 0 && bpms[j] > key) { bpms[j + 1] = bpms[j]; j--; }
        bpms[j + 1] = key;
    }
    double median = bpms[valid / 2];
    double q1 = bpms[valid / 4], q3 = bpms[(valid * 3) / 4];
    return (q3 - q1 <= 14.0) ? median : 0;
}

static void processStereoChunk(float *left, float *right, UInt32 count, double sr,
                               double posStart, double fadeStart, double fadeEnd,
                               BOOL needBPM, BOOL needDSP) {
    // 1. Track RMS & live BPM / outro silence analysis.
    double sumSq = 0;
    float kickAlpha = (float)(2.0 * M_PI * 140.0 / (sr + 2.0 * M_PI * 140.0));
    uint32_t hopTarget = (uint32_t)(sr * 0.010);
    if (hopTarget < 64) hopTarget = 64;

    for (UInt32 i = 0; i < count; i++) {
        float m = 0.5f * (left[i] + right[i]);
        sumSq += (double)m * (double)m;
        if (needBPM) {
            rt_kickLp1 += kickAlpha * (m - rt_kickLp1);
            rt_kickLp2 += kickAlpha * (rt_kickLp1 - rt_kickLp2);
            rt_hopEnergy += (double)rt_kickLp2 * (double)rt_kickLp2;
            rt_hopSamples++;
            if (rt_hopSamples >= hopTarget) {
                double e = rt_hopEnergy / (double)rt_hopSamples;
                rt_hopEnergy = 0; rt_hopSamples = 0;
                double prevAvg = rt_avgKickEnergy;
                rt_avgKickEnergy = (prevAvg <= 0) ? e : (0.94 * prevAvg + 0.06 * e);
                if (posStart >= 0 && prevAvg > 0.00015 && e > prevAvg * 1.85 && e > 0.0008) {
                    double onsetPos = posStart + (double)i / sr;
                    if (onsetPos < rt_lastOnsetPos - 0.1) rt_lastOnsetPos = -10.0;
                    double dt = onsetPos - rt_lastOnsetPos;
                    if (dt >= 0.27) {
                        if (rt_lastOnsetPos >= 0 && dt <= 1.25) {
                            rt_iois[rt_ioiHead % kIOIRing] = dt;
                            rt_ioiHead++;
                            if (rt_ioiCount < kIOIRing) rt_ioiCount++;
                            double live = estimateLiveBPM();
                            if (live > 0) storeDoubleAtomic(&sg_liveBpmBits, live);
                        }
                        rt_lastOnsetPos = onsetPos;
                    }
                }
            }
        }
    }

    double bufRMS = sqrt(sumSq / (double)MAX(1u, count));
    double bufSec = (double)count / sr;
    if (posStart > 12.0 && fadeStart > 28.0 && posStart < fadeStart - 14.0) {
        rt_bodyRms = (rt_bodyRms <= 0) ? bufRMS : (0.97 * rt_bodyRms + 0.03 * bufRMS);
        storeDoubleAtomic(&sg_bodyRmsBits, rt_bodyRms);
        rt_outroQuietSec = 0;
        storeDoubleAtomic(&sg_outroQuietSecBits, 0);
    } else if (posStart > 25.0 && fadeStart > 25.0 && posStart >= fadeStart - 14.0 && posStart < fadeStart - 1.2) {
        if (rt_bodyRms > 0.015 && bufRMS < rt_bodyRms * 0.09) {
            rt_outroQuietSec += bufSec;
        } else {
            rt_outroQuietSec = fmax(0.0, rt_outroQuietSec - bufSec * 2.0);
        }
        storeDoubleAtomic(&sg_outroQuietSecBits, rt_outroQuietSec);
    } else {
        rt_outroQuietSec = 0;
        storeDoubleAtomic(&sg_outroQuietSecBits, 0);
    }

    // 2. Compute smooth DJ transition envelopes for this buffer.
    float targetWet = 0.0f;
    float targetRevWet = 0.0f;
    float targetGain = 1.0f;
    double bassDB = 0.0, mudDB = 0.0, airDB = 0.0;

    if (needDSP && posStart >= 0 && fadeEnd > fadeStart + 0.5) {
        double p = (posStart - fadeStart) / (fadeEnd - fadeStart);
        if (p >= -0.05 && p <= 1.15) {
            double pc = fmax(0.0, fmin(1.0, p));
            // Smooth equal-power bell peaking at midpoint (0.5).
            double s = sin(M_PI * pc);
            double bell = s * s;
            // Asymmetric DJ bass-handoff: builds into overlap, releases crisply at 0.55..0.88 so Track B drops in clean.
            double bassEnv = 0.0;
            if (pc < 0.52) {
                double u = sin(M_PI * 0.5 * (pc / 0.52));
                bassEnv = u * u;
            } else if (pc < 0.88) {
                double u = cos(M_PI * 0.5 * ((pc - 0.52) / 0.36));
                bassEnv = u * u;
            }
            // Silk transition reverb bloom: gentle rise and smooth tail into Track B.
            double revEnv = (p <= 1.0) ? bell : fmax(0.0, 1.0 - (p - 1.0) / 0.15) * 0.15;

            float maxBass = loadFloatAtomic(&sg_bassCutBits);
            float maxMud = loadFloatAtomic(&sg_mudCutBits);
            float maxAir = loadFloatAtomic(&sg_airLiftBits);
            float maxRev = loadFloatAtomic(&sg_reverbWetBits);
            float maxGain = loadFloatAtomic(&sg_gainBoostBits);

            targetWet = (float)fmax(bell, bassEnv);
            targetRevWet = (float)(revEnv * maxRev);
            targetGain = (float)pow(10.0, (bell * maxGain) / 20.0);
            bassDB = bassEnv * maxBass;
            mudDB = bell * maxMud;
            airDB = bell * maxAir;
        }
    }

    // Bit-exact dry bypass when completely outside the transition window and reverb tail has faded.
    if (targetWet < 0.0005f && targetRevWet < 0.0005f && rt_wetSmooth < 0.0005f && rt_revWetSmooth < 0.0005f) {
        rt_wetSmooth = 0.0f;
        rt_revWetSmooth = 0.0f;
        rt_gainSmooth = 1.0f;
        return;
    }

    biquadSetLowShelf(&rt_bassShelf, sr, 90.0, 0.85, bassDB);
    biquadSetPeaking(&rt_mudBell, sr, 230.0, 1.0, mudDB);
    biquadSetHighShelf(&rt_airShelf, sr, 7500.0, 0.8, airDB);

    float smoothCoeff = (float)(1.0 - exp(-1.0 / (0.030 * sr)));
    float revHpAlpha = (float)(2.0 * M_PI * 320.0 / (sr + 2.0 * M_PI * 320.0));
    float revLpAlpha = (float)(2.0 * M_PI * 5500.0 / (sr + 2.0 * M_PI * 5500.0));
    const float combFB = 0.72f;
    const float combDamp = 0.35f;

    for (UInt32 i = 0; i < count; i++) {
        rt_wetSmooth += smoothCoeff * (targetWet - rt_wetSmooth);
        rt_revWetSmooth += smoothCoeff * (targetRevWet - rt_revWetSmooth);
        rt_gainSmooth += smoothCoeff * (targetGain - rt_gainSmooth);

        float dryL = left[i], dryR = right[i];
        float eqL = dryL, eqR = dryR;
        biquadProcess(&rt_bassShelf, &eqL, &eqR);
        biquadProcess(&rt_mudBell, &eqL, &eqR);
        biquadProcess(&rt_airShelf, &eqL, &eqR);

        // Band-limited (320 Hz..5.5 kHz) input into 4-comb stereo silk wash so bass stays tight.
        rt_revHpL += revHpAlpha * (dryL - rt_revHpL);
        rt_revHpR += revHpAlpha * (dryR - rt_revHpR);
        float hpL = dryL - rt_revHpL;
        float hpR = dryR - rt_revHpR;
        rt_revLpL += revLpAlpha * (hpL - rt_revLpL);
        rt_revLpR += revLpAlpha * (hpR - rt_revLpR);
        float revInL = rt_revLpL * 0.25f;
        float revInR = rt_revLpR * 0.25f;

        float revOutL = 0.0f, revOutR = 0.0f;
        for (int c = 0; c < kCombCount; c++) {
            uint32_t pL = rt_combPosL[c];
            float yL = rt_combL[c][pL];
            rt_dampL[c] = yL * (1.0f - combDamp) + rt_dampL[c] * combDamp;
            if (fabsf(rt_dampL[c]) < 1e-20f) rt_dampL[c] = 0;
            rt_combL[c][pL] = revInL + rt_dampL[c] * combFB;
            if (++pL >= rt_combLenL[c]) pL = 0;
            rt_combPosL[c] = pL;
            revOutL += yL;

            uint32_t pR = rt_combPosR[c];
            float yR = rt_combR[c][pR];
            rt_dampR[c] = yR * (1.0f - combDamp) + rt_dampR[c] * combDamp;
            if (fabsf(rt_dampR[c]) < 1e-20f) rt_dampR[c] = 0;
            rt_combR[c][pR] = revInR + rt_dampR[c] * combFB;
            if (++pR >= rt_combLenR[c]) pR = 0;
            rt_combPosR[c] = pR;
            revOutR += yR;
        }

        // Cross-blend stereo reverb slightly for cohesive glue.
        float wetRevL = 0.72f * revOutL + 0.28f * revOutR;
        float wetRevR = 0.72f * revOutR + 0.28f * revOutL;

        float outL = (dryL + rt_wetSmooth * (eqL - dryL)) * rt_gainSmooth + rt_revWetSmooth * wetRevL;
        float outR = (dryR + rt_wetSmooth * (eqR - dryR)) * rt_gainSmooth + rt_revWetSmooth * wetRevR;
        left[i] = softLimit(outL);
        right[i] = softLimit(outR);
    }
}

static void prepareAudio(AudioUnit unit) {
    AudioStreamBasicDescription fmt = {0};
    UInt32 size = sizeof fmt;
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &fmt, &size) != noErr) return;
    if (fmt.mSampleRate <= 0 || fmt.mChannelsPerFrame < 1 || fmt.mChannelsPerFrame > 2) return;
    UInt32 bytes = fmt.mBitsPerChannel / 8;
    if (bytes != 2 && bytes != 4) return;
    storeDoubleAtomic(&sg_sampleRateBits, fmt.mSampleRate);
    uint64_t layout = ((uint64_t)fmt.mFormatFlags)
        | ((uint64_t)fmt.mChannelsPerFrame << 32)
        | ((uint64_t)bytes << 40);
    atomic_store_explicit(&sg_layoutBits, layout, memory_order_release);
}

static OSStatus renderAudio(void *refCon, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *timestamp,
                            UInt32 bus, UInt32 frames, AudioBufferList *data) {
    BOOL dspOn = atomic_load_explicit(&sg_dspEnabled, memory_order_relaxed);
    BOOL needBPM = atomic_load_explicit(&sg_needLiveBPM, memory_order_relaxed);
    if (!dspOn && !needBPM && rt_wetSmooth < 0.0005f && rt_revWetSmooth < 0.0005f) return noErr;
    if (!flags || !(*flags & kAudioUnitRenderAction_PostRender) || !data || !frames || bus != 0) return noErr;
    BOOL silent = (*flags & kAudioUnitRenderAction_OutputIsSilence) != 0;
    if (silent && rt_wetSmooth < 0.0005f && rt_revWetSmooth < 0.0005f) return noErr;

    double sr = loadDoubleAtomic(&sg_sampleRateBits);
    uint64_t layout = atomic_load_explicit(&sg_layoutBits, memory_order_acquire);
    UInt32 formatFlags = (UInt32)(layout & 0xFFFFFFFFu);
    UInt32 channels = (UInt32)((layout >> 32) & 0xFFu);
    UInt32 bytes = (UInt32)((layout >> 40) & 0xFFu);
    if (sr < 8000 || channels < 1 || channels > 2 || (bytes != 2 && bytes != 4)) return noErr;

    if (fabs(sr - rt_lastSR) > 1.0) rtInitCombs(sr);
    uint32_t epoch = atomic_load_explicit(&sg_trackEpoch, memory_order_relaxed);
    if (epoch != rt_epoch) rtResetTrack(epoch);

    BOOL isFloat = (formatFlags & kAudioFormatFlagIsFloat) != 0;
    BOOL split = (formatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 fraction = (formatFlags & kLinearPCMFormatFlagsSampleFractionMask) >> kLinearPCMFormatFlagsSampleFractionShift;
    if (split ? data->mNumberBuffers < channels : data->mNumberBuffers < 1) return noErr;
    UInt32 minBytes = frames * bytes * (split ? 1 : channels);
    for (UInt32 b = 0; b < (split ? channels : 1); b++) {
        if (!data->mBuffers[b].mData || data->mBuffers[b].mDataByteSize < minBytes) return noErr;
    }

    double anchorMedia = loadDoubleAtomic(&sg_anchorMediaBits);
    double anchorPos = loadDoubleAtomic(&sg_anchorPosBits);
    double posStart = (anchorMedia > 0) ? (anchorPos + (CACurrentMediaTime() - anchorMedia) - (double)frames / sr) : -1.0;
    double fadeStart = loadDoubleAtomic(&sg_fadeStartBits);
    double fadeEnd = loadDoubleAtomic(&sg_fadeEndBits);

    if (split && isFloat && bytes == 4 && channels == 2 && !silent) {
        float *left = (float *)data->mBuffers[0].mData;
        float *right = (float *)data->mBuffers[1].mData;
        processStereoChunk(left, right, frames, sr, posStart, fadeStart, fadeEnd, needBPM, dspOn);
    } else {
        for (UInt32 done = 0; done < frames;) {
            UInt32 count = MIN(frames - done, (UInt32)kScratchFrames);
            const void *first = data->mBuffers[0].mData;
            const void *second = (split && channels > 1) ? data->mBuffers[1].mData : first;
            UInt32 stride = split ? 1 : channels;
            UInt32 secondOff = (!split && channels > 1) ? 1 : 0;
            for (UInt32 i = 0; i < count; i++) {
                UInt32 at = (done + i) * stride;
                rt_scratchL[i] = silent ? 0.0f : readSample(first, at, bytes, isFloat, fraction);
                rt_scratchR[i] = silent ? 0.0f : readSample(second, at + secondOff, bytes, isFloat, fraction);
            }
            processStereoChunk(rt_scratchL, rt_scratchR, count, sr,
                               posStart >= 0 ? (posStart + (double)done / sr) : -1.0,
                               fadeStart, fadeEnd, needBPM, dspOn);
            void *firstOut = data->mBuffers[0].mData;
            void *secondOut = (split && channels > 1) ? data->mBuffers[1].mData : firstOut;
            for (UInt32 i = 0; i < count; i++) {
                UInt32 at = (done + i) * stride;
                if (channels == 1) {
                    writeSample(firstOut, at, 0.5f * (rt_scratchL[i] + rt_scratchR[i]), bytes, isFloat, fraction);
                } else {
                    writeSample(firstOut, at, rt_scratchL[i], bytes, isFloat, fraction);
                    writeSample(secondOut, at + secondOff, rt_scratchR[i], bytes, isFloat, fraction);
                }
            }
            done += count;
        }
    }
    return noErr;
}

void SGAutoMixBeatInstallAudioStage(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static const SGAudioProcessor processor = {prepareAudio, renderAudio};
        SGAudioPipelineRegister(SGAudioStageAutoMix, &processor);
    });
}

#pragma mark - remote BPM fetch (ReccoBeats primary + Deezer fallback)

static void fetchDeezerFallback(NSString *trackID, NSString *title, NSString *artist, void (^onDone)(void)) {
    if (!trackID.length || !title.length) return;
    if ([sg_deezerTried containsObject:trackID] || sg_cache[trackID]) return;
    [sg_deezerTried addObject:trackID];

    NSString *query = artist.length ? [NSString stringWithFormat:@"%@ %@", artist, title] : title;
    static NSCharacterSet *queryValueAllowed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *set = [NSCharacterSet.URLQueryAllowedCharacterSet mutableCopy];
        [set removeCharactersInString:@"&=+#"];
        queryValueAllowed = [set copy];
    });
    NSString *encoded = [query stringByAddingPercentEncodingWithAllowedCharacters:queryValueAllowed];
    if (!encoded.length) return;
    NSURL *searchURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://api.deezer.com/search/track?q=%@&limit=1", encoded]];
    if (!searchURL) return;

    [[beatSession() dataTaskWithURL:searchURL completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || !data.length) return;
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSArray *items = [json isKindOfClass:NSDictionary.class] ? json[@"data"] : nil;
        NSDictionary *first = ([items isKindOfClass:NSArray.class] && items.count) ? items.firstObject : nil;
        NSNumber *dzID = [first isKindOfClass:NSDictionary.class] ? first[@"id"] : nil;
        if (![dzID isKindOfClass:NSNumber.class]) return;

        NSURL *trackURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://api.deezer.com/track/%@", dzID]];
        if (!trackURL) return;
        [[beatSession() dataTaskWithURL:trackURL completionHandler:^(NSData *tData, NSURLResponse *tResp, NSError *tErr) {
            if (tErr || !tData.length) return;
            NSDictionary *tJson = [NSJSONSerialization JSONObjectWithData:tData options:0 error:nil];
            double bpm = [tJson isKindOfClass:NSDictionary.class] ? jsonDouble(tJson, @"bpm", 0) : 0;
            if (bpm < 45.0 || bpm > 220.0) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (sg_cache[trackID]) return;
                SGAutoMixFeatures *f = [SGAutoMixFeatures new];
                f.bpm = bpm;
                f.key = -1;
                f.mode = -1;
                f.energy = 0.6;
                f.speechiness = 0.0;
                f.source = @"Deezer";
                sg_cache[trackID] = f;
                SGLog(@"automix beat: Deezer BPM %.1f for %@", bpm, trackID);
                if (onDone) onDone();
            });
        }] resume];
    }] resume];
}

static void prefetchTracks(id state, void (^onDone)(void)) {
    beatSession();
    NSMutableArray<id> *tracks = [NSMutableArray array];
    id current = safeGet(state, @"track");
    if (current) [tracks addObject:current];
    id future = safeGet(state, @"future");
    if ([future isKindOfClass:NSArray.class]) {
        NSUInteger limit = MIN((NSUInteger)4, [future count]);
        for (NSUInteger i = 0; i < limit; i++) [tracks addObject:future[i]];
    }

    NSMutableArray<NSString *> *neededIDs = [NSMutableArray array];
    NSMutableDictionary<NSString *, id> *trackByID = [NSMutableDictionary dictionary];
    for (id track in tracks) {
        NSString *tid = spotifyTrackID(SGURIString(safeGet(track, @"URI")));
        if (!tid.length) continue;
        trackByID[tid] = track;
        if (sg_cache[tid] || [sg_inFlight containsObject:tid]) continue;
        [neededIDs addObject:tid];
        [sg_inFlight addObject:tid];
    }
    if (!neededIDs.count) return;

    NSString *urlString = [NSString stringWithFormat:@"https://api.reccobeats.com/v1/audio-features?ids=%@",
                           [neededIDs componentsJoinedByString:@","]];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        for (NSString *tid in neededIDs) [sg_inFlight removeObject:tid];
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];

    [[beatSession() dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSMutableDictionary<NSString *, SGAutoMixFeatures *> *parsed = [NSMutableDictionary dictionary];
        if (!err && data.length) {
            id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSArray *content = [root isKindOfClass:NSDictionary.class] ? root[@"content"] : nil;
            if ([content isKindOfClass:NSArray.class]) {
                for (id item in content) {
                    if (![item isKindOfClass:NSDictionary.class]) continue;
                    NSString *href = item[@"href"];
                    NSString *tid = nil;
                    if ([href isKindOfClass:NSString.class]) {
                        NSRange r = [href rangeOfString:@"/track/"];
                        if (r.location != NSNotFound) {
                            tid = [href substringFromIndex:NSMaxRange(r)];
                            NSRange q = [tid rangeOfString:@"?"];
                            if (q.location != NSNotFound) tid = [tid substringToIndex:q.location];
                        }
                    }
                    double tempo = jsonDouble(item, @"tempo", 0);
                    if (!tid.length || tempo < 45.0 || tempo > 220.0) continue;
                    SGAutoMixFeatures *f = [SGAutoMixFeatures new];
                    f.bpm = tempo;
                    f.key = (NSInteger)llround(jsonDouble(item, @"key", -1));
                    f.mode = (NSInteger)llround(jsonDouble(item, @"mode", -1));
                    f.energy = jsonDouble(item, @"energy", 0.6);
                    f.speechiness = jsonDouble(item, @"speechiness", 0.0);
                    f.source = @"ReccoBeats";
                    parsed[tid] = f;
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            BOOL anyAdded = NO;
            for (NSString *tid in neededIDs) {
                [sg_inFlight removeObject:tid];
                SGAutoMixFeatures *f = parsed[tid];
                if (f) {
                    sg_cache[tid] = f;
                    anyAdded = YES;
                }
            }
            NSString *curID = spotifyTrackID(SGURIString(safeGet(current, @"URI")));
            id nextObj = ([future isKindOfClass:NSArray.class] && [future count]) ? [future firstObject] : nil;
            NSString *nextID = spotifyTrackID(SGURIString(safeGet(nextObj, @"URI")));
            for (NSString *priorityID in @[curID ?: @"", nextID ?: @""]) {
                if (!priorityID.length || sg_cache[priorityID]) continue;
                id tr = trackByID[priorityID];
                NSString *title = safeGet(tr, @"trackTitle");
                NSString *artist = safeGet(tr, @"artistTitle");
                if (![title isKindOfClass:NSString.class]) title = nil;
                if (![artist isKindOfClass:NSString.class]) artist = nil;
                fetchDeezerFallback(priorityID, title, artist, onDone);
            }
            if (anyAdded) {
                SGLog(@"automix beat: cached %lu ReccoBeats tracks", (unsigned long)parsed.count);
                if (onDone) onDone();
            }
        });
    }] resume];
}

#pragma mark - musical plan & DJ DSP profile computation

static double closestMusicalBPM(double bpmA, double bpmB) {
    if (bpmA <= 0 || bpmB <= 0) return bpmB;
    double candidates[3] = {bpmB, bpmB * 2.0, bpmB * 0.5};
    double best = bpmB;
    double bestDiff = fabs(bpmB - bpmA) / bpmA;
    for (int i = 1; i < 3; i++) {
        double d = fabs(candidates[i] - bpmA) / bpmA;
        if (d < bestDiff) { bestDiff = d; best = candidates[i]; }
    }
    return best;
}

static double currentPositionSeconds(id state) {
    if (!state) return -1;
    SEL pausedSel = NSSelectorFromString(@"isPaused");
    BOOL paused = [state respondsToSelector:pausedSel] && ((BOOL (*)(id, SEL))objc_msgSend)(state, pausedSel);
    SEL posSel = NSSelectorFromString(paused ? @"positionAsOfTimestamp" : @"position");
    if (![state respondsToSelector:posSel]) return -1;
    double pos = ((double (*)(id, SEL))objc_msgSend)(state, posSel);
    return isfinite(pos) && pos >= 0 ? pos : -1;
}

static double stateDurationSeconds(id state) {
    SEL durSel = NSSelectorFromString(@"duration");
    if (!state || ![state respondsToSelector:durSel]) return 0;
    double d = ((double (*)(id, SEL))objc_msgSend)(state, durSel);
    return isfinite(d) && d > 0 ? d : 0;
}

double SGAutoMixBeatCurrentBPM(id state) {
    beatSession();
    id trackA = safeGet(state, @"track");
    NSString *idA = spotifyTrackID(SGURIString(safeGet(trackA, @"URI")));
    SGAutoMixFeatures *featA = idA ? sg_cache[idA] : nil;
    if (featA && featA.bpm > 40.0) return featA.bpm;
    double live = loadDoubleAtomic(&sg_liveBpmBits);
    return live > 40.0 ? live : 0.0;
}

SGAutoMixBeatPlan SGAutoMixBeatPlanForState(id state, NSInteger userBlendSeconds, SGAutoMixStyleMode style) {
    SGAutoMixBeatPlan plan = {0};
    BOOL club = (style == SGAutoMixStyleClub);
    plan.crossfadeSeconds = MAX(1, MIN(12, userBlendSeconds));
    // Default DJ DSP profile even while BPM is still resolving.
    plan.bassCutDB = club ? -4.8f : -2.8f;
    plan.mudCutDB = club ? -3.6f : -3.0f;
    plan.airLiftDB = club ? 1.5f : 1.1f;
    plan.reverbWet = club ? 0.20f : 0.13f;
    plan.gainBoostDB = club ? 2.0f : 1.6f;

    if (!state || style == SGAutoMixStyleCrossfade) return plan;

    beatSession();
    id trackA = safeGet(state, @"track");
    id future = safeGet(state, @"future");
    id trackB = ([future isKindOfClass:NSArray.class] && [future count]) ? [future firstObject] : nil;

    NSString *idA = spotifyTrackID(SGURIString(safeGet(trackA, @"URI")));
    NSString *idB = spotifyTrackID(SGURIString(safeGet(trackB, @"URI")));
    SGAutoMixFeatures *featA = idA ? sg_cache[idA] : nil;
    SGAutoMixFeatures *featB = idB ? sg_cache[idB] : nil;

    double bpmA = featA.bpm;
    if (bpmA <= 0) bpmA = loadDoubleAtomic(&sg_liveBpmBits);
    double bpmB = featB.bpm;

    if (bpmA <= 40.0 || bpmA >= 230.0) return plan;

    plan.valid = YES;
    plan.bpmA = bpmA;
    plan.bpmB = bpmB;
    plan.hasNextBPM = bpmB > 40.0 && bpmB < 230.0;

    if (featA) camelotFor(featA.key, featA.mode, &plan.camelotA, &plan.camelotModeA);
    if (featB) camelotFor(featB.key, featB.mode, &plan.camelotB, &plan.camelotModeB);
    plan.harmonic = camelotCompatible(plan.camelotA, plan.camelotModeA, plan.camelotB, plan.camelotModeB);

    double diff = 0;
    if (plan.hasNextBPM) {
        plan.matchedBpmB = closestMusicalBPM(bpmA, bpmB);
        diff = fabs(plan.matchedBpmB - bpmA) / bpmA;
        plan.tempoMatch = (diff <= 0.12);
    } else {
        plan.matchedBpmB = bpmA;
    }

    double speechA = featA ? featA.speechiness : 0.0;
    double speechB = featB ? featB.speechiness : 0.0;
    BOOL spokenHeavy = (speechA >= 0.45 || speechB >= 0.45);

    double beatSec = 60.0 / bpmA;
    double barSec = beatSec * 4.0;
    double targetSec = (double)MAX(1, MIN(12, userBlendSeconds));

    if (club) {
        // Club DJ favors longer 4-to-8-bar sweeps with pronounced bass-swap and wash.
        targetSec = MAX(targetSec, spokenHeavy ? 4.0 : (diff > 0.16 ? 5.0 : 8.0));
        plan.bassCutDB = -5.0f;
        plan.mudCutDB = -3.8f;
        plan.airLiftDB = 1.5f;
        plan.reverbWet = (diff > 0.14 || spokenHeavy) ? 0.24f : 0.19f;
        plan.gainBoostDB = 2.0f;
    } else if (spokenHeavy) {
        targetSec = MIN(targetSec, 4.0);
        plan.bassCutDB = -3.8f;
        plan.mudCutDB = -3.6f;
        plan.reverbWet = 0.20f;
        plan.gainBoostDB = 1.5f;
    } else if (plan.hasNextBPM && diff > 0.16) {
        // Clashing tempos: crisp reverb-out bridge so competing kicks don't clash.
        targetSec = MIN(targetSec, 4.0);
        plan.bassCutDB = -4.2f;
        plan.mudCutDB = -3.6f;
        plan.reverbWet = 0.22f;
        plan.gainBoostDB = 1.6f;
    } else if (plan.hasNextBPM && diff > 0.08) {
        targetSec = MIN(targetSec, 6.5);
        plan.bassCutDB = -3.4f;
        plan.mudCutDB = -3.4f;
        plan.reverbWet = 0.16f;
        plan.gainBoostDB = 1.7f;
    } else {
        // Beat-matched (or harmonic) pair: lush bar-aligned blend with clean bass clarity.
        if (plan.harmonic && targetSec >= 5.0) targetSec = MAX(targetSec, MIN(11.0, 4.0 * barSec));
        plan.bassCutDB = -2.2f;
        plan.mudCutDB = -2.8f;
        plan.airLiftDB = 1.1f;
        plan.reverbWet = 0.11f;
        plan.gainBoostDB = 1.6f;
    }

    static const NSInteger kBarChoices[4] = {1, 2, 4, 8};
    NSInteger bestBars = 2;
    double bestSec = targetSec;
    double bestErr = 1e9;
    for (int i = 0; i < 4; i++) {
        double sec = kBarChoices[i] * barSec;
        if (sec < 1.5 || sec > 12.0) continue;
        double err = fabs(sec - targetSec);
        if (err < bestErr) {
            bestErr = err;
            bestBars = kBarChoices[i];
            bestSec = sec;
        }
    }
    plan.bars = bestBars;
    plan.crossfadeSeconds = fmax(2.0, fmin(12.0, round(bestSec)));
    return plan;
}

#pragma mark - clock sync & silent-outro trimmer (4 Hz lightweight monitor)

static dispatch_source_t sg_syncTimer;
static __weak id sg_syncPlayer;
static NSString *sg_driverTrackURI;
static NSString *sg_trimmedTrackURI;
static SGAutoMixStyleMode sg_activeStyle;
static void (^sg_onPlanChanged)(void);

static void pushDSPParams(id state, SGAutoMixBeatPlan plan, BOOL active) {
    if (!active || !state || sg_activeStyle == SGAutoMixStyleCrossfade) {
        atomic_store_explicit(&sg_dspEnabled, false, memory_order_relaxed);
        storeDoubleAtomic(&sg_fadeStartBits, 0);
        storeDoubleAtomic(&sg_fadeEndBits, 0);
        return;
    }
    double dur = stateDurationSeconds(state);
    double len = plan.crossfadeSeconds;
    if (dur <= len + 2.0) {
        atomic_store_explicit(&sg_dspEnabled, false, memory_order_relaxed);
        return;
    }
    storeDoubleAtomic(&sg_fadeStartBits, dur - len);
    storeDoubleAtomic(&sg_fadeEndBits, dur);
    storeFloatAtomic(&sg_bassCutBits, plan.bassCutDB);
    storeFloatAtomic(&sg_mudCutBits, plan.mudCutDB);
    storeFloatAtomic(&sg_airLiftBits, plan.airLiftDB);
    storeFloatAtomic(&sg_reverbWetBits, plan.reverbWet);
    storeFloatAtomic(&sg_gainBoostBits, plan.gainBoostDB);
    atomic_store_explicit(&sg_dspEnabled, true, memory_order_relaxed);
}

static void syncTick(void) {
    id state = SGPlayerState();
    if (!state) {
        atomic_store_explicit(&sg_dspEnabled, false, memory_order_relaxed);
        return;
    }
    SEL pausedSel = NSSelectorFromString(@"isPaused");
    BOOL paused = [state respondsToSelector:pausedSel] && ((BOOL (*)(id, SEL))objc_msgSend)(state, pausedSel);
    double pos = currentPositionSeconds(state);
    double dur = stateDurationSeconds(state);
    if (paused || pos < 0 || dur <= 10.0) {
        atomic_store_explicit(&sg_dspEnabled, false, memory_order_relaxed);
        return;
    }

    storeDoubleAtomic(&sg_anchorMediaBits, CACurrentMediaTime());
    storeDoubleAtomic(&sg_anchorPosBits, pos);

    SGAutoMixBeatPlan plan = SGAutoMixBeatPlanForState(state, SGAutoMixBlendSeconds(), sg_activeStyle);
    pushDSPParams(state, plan, YES);

    // Silent-outro trimmer: if Track A has faded into dead silence before Spotify's crossfade window,
    // seek cleanly into fadeStart while Track A is already silent so Track B blends in immediately.
    id future = safeGet(state, @"future");
    BOOL hasNext = [future isKindOfClass:NSArray.class] && [future count] > 0;
    NSString *curURI = SGURIString(safeGet(safeGet(state, @"track"), @"URI")) ?: @"";
    double fadeStart = dur - plan.crossfadeSeconds;
    double quietSec = loadDoubleAtomic(&sg_outroQuietSecBits);
    double bodyRms = loadDoubleAtomic(&sg_bodyRmsBits);
    double neededQuiet = (sg_activeStyle == SGAutoMixStyleClub) ? 1.0 : 1.4;

    if (hasNext && curURI.length && ![curURI isEqualToString:sg_trimmedTrackURI]
        && bodyRms > 0.015 && quietSec >= neededQuiet
        && pos > 25.0 && pos < fadeStart - 1.5 && pos >= fadeStart - 14.0) {
        id player = sg_syncPlayer;
        SEL seekSel = NSSelectorFromString(@"seekTo:");
        if (player && [player respondsToSelector:seekSel]) {
            sg_trimmedTrackURI = [curURI copy];
            double target = fmax(pos + 0.5, fadeStart - 0.15);
            SGLog(@"automix: trimming silent outro (%.1f s quiet) -> %.1f s", quietSec, target);
            ((id (*)(id, SEL, double))objc_msgSend)(player, seekSel, target);
        }
    }
}

static void startSyncTimerIfNeeded(void) {
    if (sg_syncTimer) return;
    sg_syncTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(sg_syncTimer, dispatch_time(DISPATCH_TIME_NOW, 0),
                              (uint64_t)(0.25 * NSEC_PER_SEC), (uint64_t)(0.05 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(sg_syncTimer, ^{ syncTick(); });
    dispatch_resume(sg_syncTimer);
}

static void stopSyncTimer(void) {
    if (sg_syncTimer) {
        dispatch_source_cancel(sg_syncTimer);
        sg_syncTimer = nil;
    }
}

void SGAutoMixBeatReset(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ SGAutoMixBeatReset(); });
        return;
    }
    stopSyncTimer();
    atomic_store_explicit(&sg_dspEnabled, false, memory_order_relaxed);
    atomic_store_explicit(&sg_needLiveBPM, false, memory_order_relaxed);
    storeDoubleAtomic(&sg_fadeStartBits, 0);
    storeDoubleAtomic(&sg_fadeEndBits, 0);
    SGPlayerSetAutoMixRate(1.0f);
    sg_driverTrackURI = nil;
    sg_trimmedTrackURI = nil;
}

void SGAutoMixBeatUpdate(id state, id player, SGAutoMixStyleMode style, BOOL active, void (^onPlanChanged)(void)) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ SGAutoMixBeatUpdate(state, player, style, active, onPlanChanged); });
        return;
    }
    sg_onPlanChanged = [onPlanChanged copy];
    sg_activeStyle = style;
    if (player) sg_syncPlayer = player;
    SGPlayerSetAutoMixRate(1.0f);

    if (!active || !state || style == SGAutoMixStyleCrossfade) {
        SGAutoMixBeatReset();
        return;
    }

    NSString *uriA = SGURIString(safeGet(safeGet(state, @"track"), @"URI")) ?: @"";
    if (![uriA isEqualToString:sg_driverTrackURI]) {
        sg_driverTrackURI = [uriA copy];
        sg_trimmedTrackURI = nil;
        atomic_fetch_add_explicit(&sg_trackEpoch, 1, memory_order_relaxed);
    }

    beatSession();
    NSString *idA = spotifyTrackID(uriA);
    SGAutoMixFeatures *featA = idA ? sg_cache[idA] : nil;
    atomic_store_explicit(&sg_needLiveBPM, featA == nil, memory_order_relaxed);

    double pos = currentPositionSeconds(state);
    if (pos >= 0) {
        storeDoubleAtomic(&sg_anchorMediaBits, CACurrentMediaTime());
        storeDoubleAtomic(&sg_anchorPosBits, pos);
    }

    SGAutoMixBeatPlan plan = SGAutoMixBeatPlanForState(state, SGAutoMixBlendSeconds(), style);
    pushDSPParams(state, plan, YES);
    startSyncTimerIfNeeded();

    prefetchTracks(state, ^{
        NSString *curID = spotifyTrackID(sg_driverTrackURI);
        SGAutoMixFeatures *updatedA = curID ? sg_cache[curID] : nil;
        if (updatedA) atomic_store_explicit(&sg_needLiveBPM, false, memory_order_relaxed);
        void (^cb)(void) = sg_onPlanChanged;
        if (cb) dispatch_async(dispatch_get_main_queue(), cb);
    });
}

NSArray<NSString *> *SGAutoMixBeatDetailLines(id state, NSInteger userBlendSeconds, SGAutoMixStyleMode style) {
    SGAutoMixBeatPlan plan = SGAutoMixBeatPlanForState(state, userBlendSeconds, style);
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    if (!plan.valid) {
        [lines addObject:@"Beat engine: analyzing BPM (ReccoBeats / live audio)..."];
    } else {
        if (plan.hasNextBPM) {
            [lines addObject:[NSString stringWithFormat:@"Tempo: %.1f BPM → %.1f BPM%@",
                              plan.bpmA, plan.bpmB, plan.tempoMatch ? @" (matched)" : @""]];
        } else {
            [lines addObject:[NSString stringWithFormat:@"Tempo: %.1f BPM (next track BPM pending)", plan.bpmA]];
        }
        if (plan.camelotA > 0 && plan.camelotB > 0) {
            [lines addObject:[NSString stringWithFormat:@"Harmonic key: %ld%c → %ld%c%@",
                              (long)plan.camelotA, plan.camelotModeA, (long)plan.camelotB, plan.camelotModeB,
                              plan.harmonic ? @" (harmonic match)" : @""]];
        }
        [lines addObject:[NSString stringWithFormat:@"Phrase blend: %.0f s (%ld %@)",
                          plan.crossfadeSeconds, (long)plan.bars, plan.bars == 1 ? @"bar" : @"bars"]];
    }
    [lines addObject:[NSString stringWithFormat:@"DJ DSP: bass %.1f dB · mud %.1f dB · wash %.0f%% · lift +%.1f dB",
                      plan.bassCutDB, plan.mudCutDB, plan.reverbWet * 100.0f, plan.gainBoostDB]];
    return lines;
}
