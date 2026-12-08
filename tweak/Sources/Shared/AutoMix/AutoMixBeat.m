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
    // Standard Camelot Wheel mapping for Spotify pitch classes (0=C .. 11=B).
    static const NSInteger kMajor[12] = {8, 3, 10, 5, 12, 7, 2, 9, 4, 11, 6, 1};
    static const NSInteger kMinor[12] = {5, 12, 7, 2, 9, 4, 11, 6, 1, 8, 3, 10};
    if (outNum) *outNum = (mode == 1) ? kMajor[pitchClass] : kMinor[pitchClass];
    if (outLetter) *outLetter = (mode == 1) ? 'B' : 'A';
}

static BOOL camelotCompatible(NSInteger numA, char modeA, NSInteger numB, char modeB) {
    if (numA <= 0 || numB <= 0 || !modeA || !modeB) return NO;
    if (numA == numB) return YES; // same key or relative major/minor (e.g. 8A <-> 8B)
    if (modeA == modeB) {
        NSInteger diff = labs(numA - numB);
        return diff == 1 || diff == 11; // adjacent fifth on Camelot wheel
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

#pragma mark - lock-free audio beat-phase & live-BPM analyzer

static atomic_bool sg_listenActive;
static atomic_uint sg_trackEpoch;
static atomic_uint_fast64_t sg_sampleRateBits, sg_layoutBits;
static atomic_uint_fast64_t sg_knownBpmBits;
static atomic_uint_fast64_t sg_anchorMediaBits, sg_anchorPosBits;
static atomic_uint_fast64_t sg_phaseSecBits, sg_liveBpmBits;
static atomic_uint sg_phaseCount;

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

// Render-thread-only DSP state (touched exclusively on the audio render thread).
enum { kIOIRing = 16 };
static uint32_t rt_epoch;
static float rt_lp1, rt_lp2;
static double rt_hopEnergy;
static uint32_t rt_hopSamples;
static double rt_avgEnergy;
static double rt_lastOnsetPos;
static double rt_phaseCos, rt_phaseSin;
static uint32_t rt_phaseCount;
static double rt_iois[kIOIRing];
static uint32_t rt_ioiHead, rt_ioiCount;

static void rtReset(uint32_t epoch) {
    rt_epoch = epoch;
    rt_lp1 = 0;
    rt_lp2 = 0;
    rt_hopEnergy = 0;
    rt_hopSamples = 0;
    rt_avgEnergy = 0;
    rt_lastOnsetPos = -10.0;
    rt_phaseCos = 0;
    rt_phaseSin = 0;
    rt_phaseCount = 0;
    rt_ioiHead = 0;
    rt_ioiCount = 0;
    storeDoubleAtomic(&sg_phaseSecBits, 0);
    storeDoubleAtomic(&sg_liveBpmBits, 0);
    atomic_store_explicit(&sg_phaseCount, 0, memory_order_relaxed);
}

static inline float readFrameMono(const AudioBufferList *data, UInt32 idx, UInt32 bytes, BOOL isFloat,
                                  BOOL split, UInt32 channels, UInt32 fraction) {
    float sum = 0;
    for (UInt32 c = 0; c < channels; c++) {
        const void *buf = split ? data->mBuffers[c].mData : data->mBuffers[0].mData;
        UInt32 sampleIndex = split ? idx : (idx * channels + c);
        float s = 0;
        if (bytes == 4) {
            if (isFloat) s = ((const float *)buf)[sampleIndex];
            else {
                int32_t v = ((const int32_t *)buf)[sampleIndex];
                s = fraction ? (float)((double)v / (double)(1u << fraction)) : (float)(v / 2147483648.0);
            }
        } else {
            s = ((const int16_t *)buf)[sampleIndex] / 32768.0f;
        }
        sum += s;
    }
    return channels > 1 ? sum * (1.0f / (float)channels) : sum;
}

static double estimateLiveBPM(void) {
    if (rt_ioiCount < 4) return 0;
    // Fold IOIs into [75..155] BPM and take the median (robust to missed or double beats).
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
    // Insertion sort (max 16 elements).
    for (uint32_t i = 1; i < valid; i++) {
        double key = bpms[i];
        int j = (int)i - 1;
        while (j >= 0 && bpms[j] > key) { bpms[j + 1] = bpms[j]; j--; }
        bpms[j + 1] = key;
    }
    double median = bpms[valid / 2];
    // Require reasonable consistency around median (IQR <= 12 BPM).
    double q1 = bpms[valid / 4], q3 = bpms[(valid * 3) / 4];
    return (q3 - q1 <= 14.0) ? median : 0;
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
    if (!atomic_load_explicit(&sg_listenActive, memory_order_relaxed)) return noErr;
    if (!flags || !(*flags & kAudioUnitRenderAction_PostRender) || (*flags & kAudioUnitRenderAction_OutputIsSilence)) return noErr;
    if (!data || !frames || bus != 0) return noErr;

    uint32_t epoch = atomic_load_explicit(&sg_trackEpoch, memory_order_relaxed);
    if (epoch != rt_epoch) rtReset(epoch);

    double sampleRate = loadDoubleAtomic(&sg_sampleRateBits);
    uint64_t layout = atomic_load_explicit(&sg_layoutBits, memory_order_acquire);
    UInt32 formatFlags = (UInt32)(layout & 0xFFFFFFFFu);
    UInt32 channels = (UInt32)((layout >> 32) & 0xFFu);
    UInt32 bytes = (UInt32)((layout >> 40) & 0xFFu);
    if (sampleRate < 8000 || channels < 1 || channels > 2 || (bytes != 2 && bytes != 4)) return noErr;

    BOOL isFloat = (formatFlags & kAudioFormatFlagIsFloat) != 0;
    BOOL split = (formatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 fraction = (formatFlags & kLinearPCMFormatFlagsSampleFractionMask) >> kLinearPCMFormatFlagsSampleFractionShift;
    if (split ? data->mNumberBuffers < channels : data->mNumberBuffers < 1) return noErr;
    UInt32 minBytes = frames * bytes * (split ? 1 : channels);
    for (UInt32 b = 0; b < (split ? channels : 1); b++) {
        if (!data->mBuffers[b].mData || data->mBuffers[b].mDataByteSize < minBytes) return noErr;
    }

    // 2-pole low-pass around ~140 Hz for kick drum transient energy.
    float alpha = (float)(2.0 * M_PI * 140.0 / (sampleRate + 2.0 * M_PI * 140.0));
    uint32_t hopTarget = (uint32_t)(sampleRate * 0.010); // 10 ms hop
    if (hopTarget < 64) hopTarget = 64;

    double anchorMedia = loadDoubleAtomic(&sg_anchorMediaBits);
    double anchorPos = loadDoubleAtomic(&sg_anchorPosBits);
    double nowMedia = CACurrentMediaTime();
    double bufferEndPos = (anchorMedia > 0) ? (anchorPos + (nowMedia - anchorMedia)) : -1.0;
    double knownBpm = loadDoubleAtomic(&sg_knownBpmBits);

    for (UInt32 i = 0; i < frames; i++) {
        float x = readFrameMono(data, i, bytes, isFloat, split, channels, fraction);
        rt_lp1 += alpha * (x - rt_lp1);
        rt_lp2 += alpha * (rt_lp1 - rt_lp2);
        rt_hopEnergy += (double)rt_lp2 * (double)rt_lp2;
        rt_hopSamples++;

        if (rt_hopSamples >= hopTarget) {
            double e = rt_hopEnergy / (double)rt_hopSamples;
            rt_hopEnergy = 0;
            rt_hopSamples = 0;

            double prevAvg = rt_avgEnergy;
            rt_avgEnergy = (prevAvg <= 0) ? e : (0.94 * prevAvg + 0.06 * e);

            if (bufferEndPos >= 0 && prevAvg > 0.00015 && e > prevAvg * 1.85 && e > 0.0008) {
                double sampleOffsetSec = ((double)frames - (double)i) / sampleRate;
                double onsetPos = bufferEndPos - sampleOffsetSec;
                if (onsetPos < rt_lastOnsetPos - 0.1) rt_lastOnsetPos = -10.0;
                double dt = onsetPos - rt_lastOnsetPos;
                if (dt >= 0.27) {
                    if (rt_lastOnsetPos >= 0 && dt <= 1.25) {
                        rt_iois[rt_ioiHead % kIOIRing] = dt;
                        rt_ioiHead++;
                        if (rt_ioiCount < kIOIRing) rt_ioiCount++;
                        double liveBpm = estimateLiveBPM();
                        if (liveBpm > 0) storeDoubleAtomic(&sg_liveBpmBits, liveBpm);
                    }
                    rt_lastOnsetPos = onsetPos;

                    double activeBpm = (knownBpm > 40.0) ? knownBpm : loadDoubleAtomic(&sg_liveBpmBits);
                    if (activeBpm > 40.0 && onsetPos >= 0) {
                        double beatSec = 60.0 / activeBpm;
                        double angle = (2.0 * M_PI * fmod(onsetPos, beatSec)) / beatSec;
                        // Exponentially decay older phase observations so tempo drift stays locked.
                        rt_phaseCos = rt_phaseCos * 0.90 + cos(angle);
                        rt_phaseSin = rt_phaseSin * 0.90 + sin(angle);
                        if (rt_phaseCount < 1000) rt_phaseCount++;
                        double mag = hypot(rt_phaseCos, rt_phaseSin);
                        if (rt_phaseCount >= 4 && mag > 1.6) {
                            double meanAngle = atan2(rt_phaseSin, rt_phaseCos);
                            if (meanAngle < 0) meanAngle += 2.0 * M_PI;
                            double phaseSec = (meanAngle / (2.0 * M_PI)) * beatSec;
                            storeDoubleAtomic(&sg_phaseSecBits, phaseSec);
                            atomic_store_explicit(&sg_phaseCount, rt_phaseCount, memory_order_relaxed);
                        }
                    }
                }
            }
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
            // Fallback to Deezer only for current & immediate next track if ReccoBeats missed them.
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

#pragma mark - musical plan computation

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

SGAutoMixBeatPlan SGAutoMixBeatPlanForState(id state, NSInteger userBlendSeconds) {
    SGAutoMixBeatPlan plan = {0};
    plan.glidePeakRate = 1.0f;
    plan.crossfadeSeconds = MAX(1, MIN(12, userBlendSeconds));
    if (!state) return plan;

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

    if (spokenHeavy) {
        targetSec = MIN(targetSec, 3.2);
    } else if (plan.hasNextBPM && diff > 0.16) {
        targetSec = MIN(targetSec, 3.6);
    } else if (plan.hasNextBPM && diff > 0.08) {
        targetSec = MIN(targetSec, 6.5);
    } else if (plan.harmonic && targetSec >= 5.0) {
        // Harmonically compatible beats support a lush 4-bar blend.
        targetSec = MAX(targetSec, MIN(11.0, 4.0 * barSec));
    }

    // Snap crossfade duration to exact musical bar multiples (1, 2, 4, or 8 bars).
    static const NSInteger kBarChoices[4] = {1, 2, 4, 8};
    NSInteger bestBars = 2;
    double bestSec = targetSec;
    double bestErr = 1e9;
    for (int i = 0; i < 4; i++) {
        double sec = kBarChoices[i] * barSec;
        if (sec < 1.2 || sec > 12.0) continue;
        double err = fabs(sec - targetSec);
        if (err < bestErr) {
            bestErr = err;
            bestBars = kBarChoices[i];
            bestSec = sec;
        }
    }
    plan.bars = bestBars;

    // Beat-phase snap: nudge fadeStart (= duration - crossfade) by <= half a beat to land on Track A's live beat.
    double duration = stateDurationSeconds(state);
    uint32_t phaseCount = atomic_load_explicit(&sg_phaseCount, memory_order_relaxed);
    double phaseSec = loadDoubleAtomic(&sg_phaseSecBits);
    if (phaseCount >= 6 && duration > bestSec + 2.0 && beatSec > 0.25) {
        double rawStart = duration - bestSec;
        double rem = fmod(rawStart - phaseSec, beatSec);
        if (rem < 0) rem += beatSec;
        if (rem > beatSec * 0.5) rem -= beatSec;
        double snapped = bestSec + rem;
        if (snapped >= 1.2 && snapped <= 12.0 && snapped <= duration * 0.45) {
            bestSec = snapped;
            plan.phaseLocked = YES;
        }
    }
    plan.crossfadeSeconds = fmax(1.0, fmin(12.0, bestSec));

    // Pitch-preserving tempo glide bridge when both tracks have compatible tempos (1.5%..12% gap).
    if (plan.hasNextBPM && !spokenHeavy && diff >= 0.015 && diff <= 0.12) {
        double ratio = plan.matchedBpmB / bpmA;
        double mid = sqrt(ratio);
        plan.glidePeakRate = (float)fmax(0.94, fmin(1.06, mid));
    }
    return plan;
}

#pragma mark - tempo-glide driver & live state sync

static dispatch_source_t sg_driverTimer;
static NSString *sg_driverTrackURI;
static NSString *sg_driverNextURI;
static BOOL sg_phaseNotified;
static void (^sg_onPlanChanged)(void);

static void stopDriver(void) {
    if (sg_driverTimer) {
        dispatch_source_cancel(sg_driverTimer);
        sg_driverTimer = nil;
    }
    atomic_store_explicit(&sg_listenActive, false, memory_order_relaxed);
    SGPlayerSetAutoMixRate(1.0f);
}

static void driverTick(void) {
    id state = SGPlayerState();
    if (!state) { SGPlayerSetAutoMixRate(1.0f); return; }

    SEL pausedSel = NSSelectorFromString(@"isPaused");
    BOOL paused = [state respondsToSelector:pausedSel] && ((BOOL (*)(id, SEL))objc_msgSend)(state, pausedSel);
    double pos = currentPositionSeconds(state);
    double dur = stateDurationSeconds(state);
    if (paused || pos < 0 || dur <= 10.0) {
        atomic_store_explicit(&sg_listenActive, false, memory_order_relaxed);
        SGPlayerSetAutoMixRate(1.0f);
        return;
    }

    // Keep the render thread's track-position clock anchored cleanly.
    storeDoubleAtomic(&sg_anchorMediaBits, CACurrentMediaTime());
    storeDoubleAtomic(&sg_anchorPosBits, pos);
    atomic_store_explicit(&sg_listenActive, true, memory_order_relaxed);

    // Notify runtime once live beat phase locks (or live BPM appears when API missed).
    uint32_t pCount = atomic_load_explicit(&sg_phaseCount, memory_order_relaxed);
    if (!sg_phaseNotified && pCount >= 6) {
        sg_phaseNotified = YES;
        void (^cb)(void) = sg_onPlanChanged;
        if (cb) dispatch_async(dispatch_get_main_queue(), cb);
    }

    // Tempo glide: only when user has not changed manual Speed/Pitch.
    if (SGPlayerSpeed() != 1.0 || SGPlayerPitch() != 0.0f) {
        SGPlayerSetAutoMixRate(1.0f);
        return;
    }

    SGAutoMixBeatPlan plan = SGAutoMixBeatPlanForState(state, SGAutoMixBlendSeconds());
    if (!plan.valid || fabsf(plan.glidePeakRate - 1.0f) < 0.005f) {
        SGPlayerSetAutoMixRate(1.0f);
        return;
    }

    double fadeStart = dur - plan.crossfadeSeconds;
    double rampDur = MIN(6.0, MAX(2.5, fadeStart * 0.2));
    double rampStart = fadeStart - rampDur;

    if (pos >= rampStart && pos < fadeStart) {
        double u = (pos - rampStart) / rampDur;
        double ease = 0.5 * (1.0 - cos(M_PI * fmax(0.0, fmin(1.0, u))));
        float rate = (float)(1.0 + ((double)plan.glidePeakRate - 1.0) * ease);
        SGPlayerSetAutoMixRate(rate);
    } else if (pos >= fadeStart && pos <= dur + 0.5) {
        double u = (pos - fadeStart) / MAX(0.5, plan.crossfadeSeconds);
        double ease = 0.5 * (1.0 - cos(M_PI * fmax(0.0, fmin(1.0, u))));
        float rate = (float)((double)plan.glidePeakRate + (1.0 - (double)plan.glidePeakRate) * ease);
        SGPlayerSetAutoMixRate(rate);
    } else {
        SGPlayerSetAutoMixRate(1.0f);
    }
}

static void startDriverIfNeeded(void) {
    if (sg_driverTimer) return;
    sg_driverTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(sg_driverTimer, dispatch_time(DISPATCH_TIME_NOW, 0),
                              (uint64_t)(0.12 * NSEC_PER_SEC), (uint64_t)(0.03 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(sg_driverTimer, ^{ driverTick(); });
    dispatch_resume(sg_driverTimer);
}

void SGAutoMixBeatReset(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ SGAutoMixBeatReset(); });
        return;
    }
    stopDriver();
    sg_driverTrackURI = nil;
    sg_driverNextURI = nil;
    sg_phaseNotified = NO;
}

void SGAutoMixBeatUpdate(id state, BOOL activeSmartBlend, void (^onPlanChanged)(void)) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ SGAutoMixBeatUpdate(state, activeSmartBlend, onPlanChanged); });
        return;
    }
    sg_onPlanChanged = [onPlanChanged copy];
    if (!activeSmartBlend || !state) {
        SGAutoMixBeatReset();
        return;
    }

    id trackA = safeGet(state, @"track");
    id future = safeGet(state, @"future");
    id trackB = ([future isKindOfClass:NSArray.class] && [future count]) ? [future firstObject] : nil;
    NSString *uriA = SGURIString(safeGet(trackA, @"URI")) ?: @"";
    NSString *uriB = SGURIString(safeGet(trackB, @"URI")) ?: @"";

    if (![uriA isEqualToString:sg_driverTrackURI]) {
        sg_driverTrackURI = [uriA copy];
        sg_phaseNotified = NO;
        SGPlayerSetAutoMixRate(1.0f);
        atomic_fetch_add_explicit(&sg_trackEpoch, 1, memory_order_relaxed);
    }
    sg_driverNextURI = [uriB copy];

    beatSession();
    NSString *idA = spotifyTrackID(uriA);
    SGAutoMixFeatures *featA = idA ? sg_cache[idA] : nil;
    storeDoubleAtomic(&sg_knownBpmBits, featA ? featA.bpm : 0.0);

    double pos = currentPositionSeconds(state);
    if (pos >= 0) {
        storeDoubleAtomic(&sg_anchorMediaBits, CACurrentMediaTime());
        storeDoubleAtomic(&sg_anchorPosBits, pos);
    }

    prefetchTracks(state, ^{
        NSString *curID = spotifyTrackID(sg_driverTrackURI);
        SGAutoMixFeatures *updatedA = curID ? sg_cache[curID] : nil;
        if (updatedA) storeDoubleAtomic(&sg_knownBpmBits, updatedA.bpm);
        if (sg_onPlanChanged) sg_onPlanChanged();
    });

    startDriverIfNeeded();
    driverTick();
}

NSArray<NSString *> *SGAutoMixBeatDetailLines(id state, NSInteger userBlendSeconds) {
    SGAutoMixBeatPlan plan = SGAutoMixBeatPlanForState(state, userBlendSeconds);
    if (!plan.valid) {
        return @[@"Beat-match engine: analyzing BPM (ReccoBeats / live audio)..."];
    }
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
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
    [lines addObject:[NSString stringWithFormat:@"Phrase blend: %.2f s (%ld %@)%@",
                      plan.crossfadeSeconds, (long)plan.bars, plan.bars == 1 ? @"bar" : @"bars",
                      plan.phaseLocked ? @" · beat-phase locked" : @""]];
    if (fabsf(plan.glidePeakRate - 1.0f) >= 0.005f) {
        [lines addObject:[NSString stringWithFormat:@"Tempo glide: %+.1f%% (pitch-preserved)",
                          (plan.glidePeakRate - 1.0f) * 100.0f]];
    }
    return lines;
}
