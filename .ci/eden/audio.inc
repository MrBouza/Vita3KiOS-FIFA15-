#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>

// One retro_run producer and one AudioQueue consumer. Counters are in stereo
// frames. Never wait for a hardware buffer on the emulation thread.
enum { HKRing = 8192, HKChunk = 480 };
static int16_t pcm[HKRing * 2];
static _Atomic uint32_t produced, consumed, callbacks;
static _Atomic bool audioActive, audioFault;
static AudioQueueRef outputQueue;
static uint32_t lastCallbacks, stalledRuns, audioLimit;

// Only the queue's callback uses these. A game below full speed runs the ring dry again and again:
// every cut to silence is a click. The sound fades out, waits for 20 ms of sound, and fades back in.
enum { HKFade = 96 };
static bool dry;
static int16_t lastSample[2];

static void FinishedBuffer(void *unused, AudioQueueRef queue, AudioQueueBufferRef b) {
    if (!atomic_load(&audioActive)) return;
    uint32_t head = atomic_load(&consumed);
    uint32_t available = atomic_load(&produced) - head;
    uint32_t n = available < HKChunk ? available : HKChunk;
    const bool resuming = dry && available >= 2 * HKChunk;
    if (dry && !resuming) n = 0;
    uint32_t offset = head % HKRing;
    uint32_t first = n < HKRing - offset ? n : HKRing - offset;
    int16_t *out = b->mAudioData;
    memcpy(out, pcm + 2 * offset, first * 4);
    memcpy(out + 2 * first, pcm, (n - first) * 4);
    memset(out + 2 * n, 0, (HKChunk - n) * 4);
    if (resuming) {
        for (int i = 0; i < HKFade * 2; ++i) out[i] = (int16_t)(out[i] * (i / 2) / HKFade);
    }
    if (n) {
        lastSample[0] = out[2 * n - 2];
        lastSample[1] = out[2 * n - 1];
    }
    if (n < HKChunk) {
        const int left = HKChunk - (int)n, fade = left < HKFade ? left : HKFade;
        for (int i = 0; i < fade; ++i)
            for (int c = 0; c < 2; ++c)
                out[2 * (n + i) + c] = (int16_t)(lastSample[c] * (fade - 1 - i) / fade);
        lastSample[0] = lastSample[1] = 0;
    }
    dry = n < HKChunk;
    atomic_store(&consumed, head + n);
    b->mAudioDataByteSize = HKChunk * 4;
    if (atomic_load(&audioActive) && AudioQueueEnqueueBuffer(queue, b, 0, NULL))
        atomic_store(&audioFault, true);
    atomic_fetch_add(&callbacks, 1);
}

static void CloseOutput(void) {
    atomic_store(&audioActive, false);
    if (outputQueue) {
        AudioQueueStop(outputQueue, true);
        AudioQueueDispose(outputQueue, true);
        outputQueue = NULL;
    }
}

static void OpenOutput(void) {
    CloseOutput();
    lastCallbacks = stalledRuns = 0;
    dry = false;
    lastSample[0] = lastSample[1] = 0;
    atomic_store(&produced, 0);
    atomic_store(&consumed, 0);
    atomic_store(&callbacks, 0);
    atomic_store(&audioFault, false);
    @autoreleasepool {
        AVAudioSession *session = AVAudioSession.sharedInstance;
        NSError *error = nil;
        if (![session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:AVAudioSessionCategoryOptionMixWithOthers error:&error]
            || ![session setActive:YES error:&error]) {
            NSLog(@"Nintendo Switch audio session: %@", error);
            return;
        }
        NSUserDefaults *audioPrefs = NSUserDefaults.standardUserDefaults;
        NSInteger delay = [audioPrefs integerForKey:@"switch.audioBuffer"];
        audioLimit = delay == 40 ? 1920 : delay == 100 ? 4800 : 2880;
        AudioStreamBasicDescription fmt = {48000, kAudioFormatLinearPCM,
            kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4, 1, 4, 2, 16, 0};
        OSStatus err = AudioQueueNewOutput(&fmt, FinishedBuffer, NULL, NULL, NULL, 0, &outputQueue);
        // Prime before starting. Returning a buffer always schedules another,
        // including during loading screens or a frame pacing stall.
        for (int i = 0; !err && i < 3; ++i) {
            AudioQueueBufferRef b = NULL;
            err = AudioQueueAllocateBuffer(outputQueue, HKChunk * 4, &b);
            if (err) break;
            memset(b->mAudioData, 0, HKChunk * 4);
            b->mAudioDataByteSize = HKChunk * 4;
            err = AudioQueueEnqueueBuffer(outputQueue, b, 0, NULL);
        }
        if (!err) {
            NSNumber *gain = [audioPrefs objectForKey:@"eden_volume"];
            AudioQueueSetParameter(outputQueue, kAudioQueueParam_Volume, gain ? fminf(1, fmaxf(0, gain.floatValue)) : 0.8f);
            atomic_store(&audioActive, true);
            err = AudioQueueStart(outputQueue, NULL);
        }
        if (err) {
            NSLog(@"Nintendo Switch audio queue failed (%d)", (int)err);
            CloseOutput();
        }
    }
}

static size_t EdenAudioSampleBatchCB(const int16_t *data, size_t frames) {
    uint32_t count = atomic_load(&callbacks);
    if (count != lastCallbacks) stalledRuns = 0;
    lastCallbacks = count;
    if (++stalledRuns >= 90 || atomic_load(&audioFault)) OpenOutput();
    if (!data || !frames || !atomic_load(&audioActive)) return frames;
    uint32_t tail = atomic_load(&produced);
    uint32_t used = tail - atomic_load(&consumed);
    if (used >= audioLimit) return frames;
    uint32_t room = audioLimit - used;
    uint32_t n = frames < room ? (uint32_t)frames : room;
    uint32_t offset = tail % HKRing;
    uint32_t first = n < HKRing - offset ? n : HKRing - offset;
    memcpy(pcm + 2 * offset, data, first * 4);
    memcpy(pcm, data + first * 2, (n - first) * 4);
    atomic_store(&produced, tail + n);
    return frames;
}
