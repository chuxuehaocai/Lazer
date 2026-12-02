#import "LazerAppleAnalysisPlugin.h"

#import <AVFoundation/AVFoundation.h>
#import <MediaToolbox/MTAudioProcessingTap.h>

#if __has_include(<just_audio/AudioPlayer.h>)
#import <just_audio/AudioPlayer.h>
#else
@import just_audio;
#endif

#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum { kPcmCapacity = 1 << 17, kPcmWindowFrames = 2048 };
static const double kMaximumPcmLag = 0.120;

typedef float (*SampleReader)(const uint8_t *);

typedef struct {
    // Only prepare/process/unprepare touch the format. The ring is shared with
    // the main thread. The callback drops a batch on contention and never waits.
    AudioStreamBasicDescription format;
    SampleReader readSample;
    UInt32 bytesPerSample;
    os_unfair_lock lock;
    atomic_uint revision;
    unsigned publishedRevision;
    double rate;
    unsigned next;
    unsigned count;
    float samples[kPcmCapacity];
    double endTimes[kPcmCapacity];
} LazerPcmTap;

static float ReadFloat32(const uint8_t *data) {
    float value;
    memcpy(&value, data, sizeof(value));
    return isfinite(value) ? value : 0;
}

static float ReadFloat64(const uint8_t *data) {
    double value;
    memcpy(&value, data, sizeof(value));
    return isfinite((float)value) ? (float)value : 0;
}

static float ReadInt16(const uint8_t *data) {
    int16_t value;
    memcpy(&value, data, sizeof(value));
    return (float)value / 32768.0f;
}

static float ReadInt32(const uint8_t *data) {
    int32_t value;
    memcpy(&value, data, sizeof(value));
    return (float)value / 2147483648.0f;
}

static void InvalidatePcm(LazerPcmTap *pcm) {
    atomic_fetch_add_explicit(&pcm->revision, 1, memory_order_relaxed);
}

static void TapInit(MTAudioProcessingTapRef tap, void *clientInfo, void **storage) {
    LazerPcmTap *pcm = calloc(1, sizeof(*pcm));
    if (pcm != NULL) {
        pcm->lock = (os_unfair_lock)OS_UNFAIR_LOCK_INIT;
        atomic_init(&pcm->revision, 0);
    }
    *storage = pcm;
}

static void TapFinalize(MTAudioProcessingTapRef tap) {
    free(MTAudioProcessingTapGetStorage(tap));
}

static void TapPrepare(MTAudioProcessingTapRef tap, CMItemCount maxFrames,
                       const AudioStreamBasicDescription *format) {
    LazerPcmTap *pcm = MTAudioProcessingTapGetStorage(tap);
    if (pcm == NULL) return;
    InvalidatePcm(pcm);
    pcm->format = *format;
    pcm->readSample = NULL;
    if (format->mFormatID != kAudioFormatLinearPCM ||
        (format->mFormatFlags & kAudioFormatFlagIsBigEndian) ||
        !isfinite(format->mSampleRate) || format->mSampleRate <= 0 ||
        format->mChannelsPerFrame == 0) return;

    UInt32 bits = format->mBitsPerChannel;
    bool planar = (format->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 channelsInBuffer = planar ? 1 : format->mChannelsPerFrame;
    if (bits % 8 != 0 || (uint64_t)(bits / 8) * channelsInBuffer != format->mBytesPerFrame) {
        return;
    }
    pcm->bytesPerSample = bits / 8;
    if (format->mFormatFlags & kAudioFormatFlagIsFloat) {
        if (bits == 32) pcm->readSample = ReadFloat32;
        if (bits == 64) pcm->readSample = ReadFloat64;
    } else if (format->mFormatFlags & kAudioFormatFlagIsSignedInteger) {
        if (bits == 16) pcm->readSample = ReadInt16;
        if (bits == 32) pcm->readSample = ReadInt32;
    }
}

static void TapUnprepare(MTAudioProcessingTapRef tap) {
    LazerPcmTap *pcm = MTAudioProcessingTapGetStorage(tap);
    if (pcm != NULL) InvalidatePcm(pcm);
}

static void TapProcess(MTAudioProcessingTapRef tap, CMItemCount requestedFrames,
                       MTAudioProcessingTapFlags flags, AudioBufferList *buffers,
                       CMItemCount *framesOut, MTAudioProcessingTapFlags *flagsOut) {
    LazerPcmTap *pcm = MTAudioProcessingTapGetStorage(tap);
    unsigned revision = pcm ? atomic_load_explicit(&pcm->revision, memory_order_relaxed) : 0;
    CMTimeRange range = kCMTimeRangeInvalid;
    *framesOut = 0;
    *flagsOut = 0;
    OSStatus status = MTAudioProcessingTapGetSourceAudio(
        tap, requestedFrames, buffers, flagsOut, &range, framesOut);
    if (pcm == NULL) return;
    if (status != noErr) {
        InvalidatePcm(pcm);
        return;
    }
    if ((flags | *flagsOut) & kMTAudioProcessingTapFlag_StartOfStream) {
        // Retire the previous window even when this batch contains no frames.
        // An invalidate issued during the source read also retires this batch.
        unsigned beforeStart = atomic_fetch_add_explicit(&pcm->revision, 1, memory_order_relaxed);
        if (beforeStart != revision) return;
        ++revision;
    }
    if (pcm->readSample == NULL || *framesOut <= 0 || !CMTIMERANGE_IS_VALID(range)) return;

    // Buffer times come from the playing asset. The span may differ from the
    // PCM duration when the player changes speed.
    double start = CMTimeGetSeconds(range.start);
    double secondsPerFrame = CMTimeGetSeconds(range.duration) / (double)*framesOut;
    if (!isfinite(start) || !isfinite(secondsPerFrame) || secondsPerFrame <= 0) return;

    AudioStreamBasicDescription format = pcm->format;
    bool planar = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 channelsInBuffer = planar ? 1 : format.mChannelsPerFrame;
    if (buffers->mNumberBuffers != (planar ? format.mChannelsPerFrame : 1)) return;
    for (UInt32 i = 0; i < buffers->mNumberBuffers; ++i) {
        AudioBuffer buffer = buffers->mBuffers[i];
        if (buffer.mData == NULL || buffer.mNumberChannels != channelsInBuffer ||
            *framesOut > buffer.mDataByteSize / format.mBytesPerFrame) return;
    }

    if (!os_unfair_lock_trylock(&pcm->lock)) return;
    if (revision != atomic_load_explicit(&pcm->revision, memory_order_relaxed)) {
        os_unfair_lock_unlock(&pcm->lock);
        return;
    }
    CMItemCount firstFrame = *framesOut > kPcmCapacity ? *framesOut - kPcmCapacity : 0;
    double previousEnd = pcm->endTimes[(pcm->next - 1) & (kPcmCapacity - 1)];
    double tolerance = fmax(0.002, 2 * secondsPerFrame);
    if (pcm->publishedRevision != revision || firstFrame != 0 ||
        (pcm->count != 0 && fabs(start - previousEnd) > tolerance)) {
        pcm->count = 0;
    }
    pcm->publishedRevision = revision;
    pcm->rate = format.mSampleRate;
    double lastEnd = pcm->count == 0 ? -INFINITY : previousEnd;
    for (CMItemCount frame = firstFrame; frame < *framesOut; ++frame) {
        double frameEnd = start + (double)(frame + 1) * secondsPerFrame;
        // CMTime rounding can leave a slight overlap between adjacent batches.
        if (frameEnd <= lastEnd) continue;
        double sum = 0;
        size_t offset = (size_t)frame * format.mBytesPerFrame;
        for (UInt32 i = 0; i < buffers->mNumberBuffers; ++i) {
            const uint8_t *data = (const uint8_t *)buffers->mBuffers[i].mData + offset;
            for (UInt32 channel = 0; channel < channelsInBuffer; ++channel) {
                sum += pcm->readSample(data + channel * pcm->bytesPerSample);
            }
        }
        pcm->samples[pcm->next] = (float)(sum / format.mChannelsPerFrame);
        pcm->endTimes[pcm->next] = frameEnd;
        lastEnd = frameEnd;
        pcm->next = (pcm->next + 1) & (kPcmCapacity - 1);
        if (pcm->count < kPcmCapacity) ++pcm->count;
    }
    os_unfair_lock_unlock(&pcm->lock);
}

static NSDictionary *ReadPcm(LazerPcmTap *pcm, double position) {
    if (!isfinite(position) || !os_unfair_lock_trylock(&pcm->lock)) return nil;
    unsigned revision = atomic_load_explicit(&pcm->revision, memory_order_relaxed);
    unsigned oldest = (pcm->next - pcm->count) & (kPcmCapacity - 1);
    unsigned latest = (pcm->next - 1) & (kPcmCapacity - 1);
    if (pcm->count == 0 || pcm->publishedRevision != revision ||
        position < pcm->endTimes[oldest] || position - pcm->endTimes[latest] > kMaximumPcmLag) {
        os_unfair_lock_unlock(&pcm->lock);
        return nil;
    }

    // AVFoundation may render ahead. Search for the last frame at the playhead.
    unsigned low = 0;
    unsigned high = pcm->count;
    while (low < high) {
        unsigned middle = low + (high - low) / 2;
        if (pcm->endTimes[(oldest + middle) & (kPcmCapacity - 1)] <= position) low = middle + 1;
        else high = middle;
    }
    unsigned count = low < kPcmWindowFrames ? low : kPcmWindowFrames;
    float window[kPcmWindowFrames];
    unsigned start = (oldest + low - count) & (kPcmCapacity - 1);
    unsigned firstCount = kPcmCapacity - start;
    if (firstCount > count) firstCount = count;
    memcpy(window, pcm->samples + start, firstCount * sizeof(float));
    memcpy(window + firstCount, pcm->samples, (count - firstCount) * sizeof(float));
    double rate = pcm->rate;
    os_unfair_lock_unlock(&pcm->lock);
    if (revision != atomic_load_explicit(&pcm->revision, memory_order_relaxed)) return nil;
    NSData *bytes = [NSData dataWithBytes:window length:count * sizeof(float)];
    return @{@"samples": [FlutterStandardTypedData typedDataWithFloat32:bytes], @"sampleRate": @(rate)};
}

@interface LazerAppleAnalysisSession : NSObject
- (instancetype)initWithPlayer:(AudioPlayer *)upstream;
- (void)synchronize;
- (void)invalidate;
- (nullable NSDictionary *)read;
- (void)dispose:(BOOL)calledFromDealloc;
@end

static char kPlayerObservation;
static char kItemObservation;

@implementation LazerAppleAnalysisSession {
    AudioPlayer *_upstream;
    AVQueuePlayer *_player;
    AVPlayerItem *_item;
    MTAudioProcessingTapRef _tap;
    CMPersistentTrackID _trackID;
}

- (instancetype)initWithPlayer:(AudioPlayer *)upstream {
    self = [super init];
    if (self) _upstream = upstream;
    return self;
}

- (BOOL)ownsAudioMix {
    NSArray<AVAudioMixInputParameters *> *inputs = _item.audioMix.inputParameters;
    return _tap != NULL && inputs.count == 1 && inputs.firstObject.audioTapProcessor == _tap;
}

- (void)detachTap {
    if (_tap == NULL) return;
    if ([self ownsAudioMix]) _item.audioMix = nil;
    CFRelease(_tap);
    _tap = NULL;
}

- (void)useItem:(AVPlayerItem *)item {
    if (item == _item) return;
    [self detachTap];
    [_item removeObserver:self forKeyPath:@"tracks" context:&kItemObservation];
    [_item removeObserver:self forKeyPath:@"status" context:&kItemObservation];
    if (_item != nil) {
        [NSNotificationCenter.defaultCenter removeObserver:self name:AVPlayerItemTimeJumpedNotification object:_item];
    }
    _item = item;
    _trackID = kCMPersistentTrackID_Invalid;
    [_item addObserver:self forKeyPath:@"tracks" options:0 context:&kItemObservation];
    [_item addObserver:self forKeyPath:@"status" options:0 context:&kItemObservation];
    if (_item != nil) {
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(timeJumped:)
                                                   name:AVPlayerItemTimeJumpedNotification object:_item];
    }
}

- (AVAssetTrack *)enabledAudioTrack {
    if (_item.status != AVPlayerItemStatusReadyToPlay) return nil;
    // Streaming playback can expose no usable asset track. AVAudioMix supports
    // file-based media, including progressive URLs if AVFoundation exposes it.
    AVAsset *asset = _item.asset;
    if ([asset isKindOfClass:AVURLAsset.class]) {
        NSString *extension = ((AVURLAsset *)asset).URL.pathExtension.lowercaseString;
        if ([extension isEqualToString:@"m3u8"] || [extension isEqualToString:@"m3u"]) return nil;
    }
    AVAssetTrack *audioTrack = nil;
    for (AVPlayerItemTrack *itemTrack in _item.tracks) {
        if (!itemTrack.enabled) continue;
        AVAssetTrack *track = itemTrack.assetTrack;
        if (![track.mediaType isEqualToString:AVMediaTypeAudio]) continue;
        // A mix tap is track-specific. Require a single audible asset track.
        if (audioTrack != nil || track.trackID == kCMPersistentTrackID_Invalid) return nil;
        audioTrack = track;
    }
    return audioTrack;
}

- (void)synchronize {
    AVQueuePlayer *player = _upstream.player;
    if (player != _player) {
        [_player removeObserver:self forKeyPath:@"currentItem" context:&kPlayerObservation];
        _player = player;
        [_player addObserver:self forKeyPath:@"currentItem" options:0 context:&kPlayerObservation];
    }
    [self useItem:_player.currentItem];
    AVAssetTrack *track = [self enabledAudioTrack];
    CMPersistentTrackID trackID = track == nil ? kCMPersistentTrackID_Invalid : track.trackID;
    if (_trackID == trackID) return;
    [self detachTap];
    _trackID = trackID;
    if (track == nil || _item.audioMix != nil) return;

    // Some network items ignore audioMix. Make one attempt for this track;
    // they produce no samples and don't retry on each Dart poll.
    MTAudioProcessingTapCallbacks callbacks = {
        .version = kMTAudioProcessingTapCallbacksVersion_0,
        .init = TapInit,
        .finalize = TapFinalize,
        .prepare = TapPrepare,
        .unprepare = TapUnprepare,
        .process = TapProcess,
    };
    MTAudioProcessingTapRef tap = NULL;
    if (MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                  kMTAudioProcessingTapCreationFlag_PreEffects, &tap) != noErr) return;
    if (MTAudioProcessingTapGetStorage(tap) == NULL) {
        CFRelease(tap);
        return;
    }
    AVMutableAudioMixInputParameters *input = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
    input.audioTapProcessor = tap;
    AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
    mix.inputParameters = @[input];
    _tap = tap;
    _item.audioMix = mix;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change context:(void *)context {
    if (context != &kPlayerObservation && context != &kItemObservation) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    __weak LazerAppleAnalysisSession *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf synchronize]; });
}

- (void)timeJumped:(NSNotification *)notification {
    if (NSThread.isMainThread) {
        if (notification.object == _item) [self invalidate];
        return;
    }
    __weak LazerAppleAnalysisSession *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf timeJumped:notification]; });
}

- (void)invalidate {
    if (_tap != NULL) InvalidatePcm(MTAudioProcessingTapGetStorage(_tap));
}

- (NSDictionary *)read {
    [self synchronize];
    if (_player.timeControlStatus != AVPlayerTimeControlStatusPlaying || ![self ownsAudioMix]) return nil;
    AVPlayerItem *item = _item;
    NSDictionary *window = ReadPcm(MTAudioProcessingTapGetStorage(_tap), CMTimeGetSeconds(item.currentTime));
    return _player.currentItem == item && _player.timeControlStatus == AVPlayerTimeControlStatusPlaying
        ? window : nil;
}

- (void)dispose:(BOOL)calledFromDealloc {
    [self useItem:nil];
    [_player removeObserver:self forKeyPath:@"currentItem" context:&kPlayerObservation];
    _player = nil;
    [_upstream dispose:calledFromDealloc];
    _upstream = nil;
}

- (void)dealloc {
    [self dispose:YES];
}

@end

@implementation LazerAppleAnalysisPlugin {
    NSObject<FlutterPluginRegistrar> *_registrar;
    NSMutableDictionary<NSString *, LazerAppleAnalysisSession *> *_sessions;
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
    LazerAppleAnalysisPlugin *plugin = [[self alloc] init];
    plugin->_registrar = registrar;
    plugin->_sessions = [NSMutableDictionary dictionary];
    FlutterMethodChannel *channel = [FlutterMethodChannel methodChannelWithName:@"dev.naominet.lazer/apple_analysis"
                                                               binaryMessenger:[registrar messenger]];
    [registrar addMethodCallDelegate:plugin channel:channel];
    [registrar publish:plugin];
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
    if ([call.method isEqualToString:@"init"]) {
        NSDictionary *request = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : nil;
        id playerID = request[@"id"];
        if (![playerID isKindOfClass:NSString.class] || [playerID length] == 0 || _sessions[playerID] != nil) {
            result([FlutterError errorWithCode:@"bad_player" message:@"Expected an unused player ID" details:nil]);
            return;
        }
        // Its constructor registers the normal just_audio methods, events and
        // data channels for this UUID on the same Flutter engine.
        AudioPlayer *upstream = [[AudioPlayer alloc] initWithRegistrar:_registrar playerId:playerID
                                                  loadConfiguration:request[@"audioLoadConfiguration"] ?: NSNull.null];
        _sessions[playerID] = [[LazerAppleAnalysisSession alloc] initWithPlayer:upstream];
        result(nil);
        return;
    }
    if ([call.method isEqualToString:@"disposeAll"]) {
        [self disposeAll:NO];
        result(nil);
        return;
    }

    NSString *playerID = [call.arguments isKindOfClass:NSString.class] ? call.arguments : nil;
    LazerAppleAnalysisSession *session = playerID != nil ? _sessions[playerID] : nil;
    if ([call.method isEqualToString:@"read"]) {
        result([session read]);
    } else if ([call.method isEqualToString:@"sync"]) {
        [session synchronize];
        result(nil);
    } else if ([call.method isEqualToString:@"invalidate"]) {
        [session synchronize];
        [session invalidate];
        result(nil);
    } else if ([call.method isEqualToString:@"dispose"]) {
        if (session != nil) {
            [_sessions removeObjectForKey:playerID];
            [session dispose:NO];
        }
        result(nil);
    } else {
        result(FlutterMethodNotImplemented);
    }
}

- (void)disposeAll:(BOOL)calledFromDealloc {
    for (LazerAppleAnalysisSession *session in _sessions.objectEnumerator) {
        [session dispose:calledFromDealloc];
    }
    [_sessions removeAllObjects];
}

- (void)detachFromEngineForRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
    [self disposeAll:YES];
    _registrar = nil;
}

@end
