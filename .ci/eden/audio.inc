#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>

// Producer is the retro_run thread. AudioQueue returns each slot on completion.
static AudioQueueRef outputQueue;
static AudioQueueBufferRef slots[4];
static _Atomic bool busy[4];

static void FinishedBuffer(void *unused, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    for (int i = 0; i < 4; ++i)
        if (slots[i] == buffer) atomic_store(&busy[i], false);
}

static void CloseOutput(void) {
    if (outputQueue) AudioQueueDispose(outputQueue, true);
    outputQueue = NULL;
}

static void OpenOutput(void) {
    @autoreleasepool {
        AVAudioSession *session = AVAudioSession.sharedInstance;
        [session setCategory:AVAudioSessionCategoryPlayback error:nil];
        [session setActive:YES error:nil];
    }
    AudioStreamBasicDescription fmt = {48000, kAudioFormatLinearPCM,
        kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4, 1, 4, 2, 16, 0};
    if (AudioQueueNewOutput(&fmt, FinishedBuffer, NULL, NULL, NULL, 0, &outputQueue)) return;
    for (int i = 0; i < 4; ++i) {
        atomic_store(&busy[i], false);
        if (AudioQueueAllocateBuffer(outputQueue, 4096, &slots[i])) {
            CloseOutput();
            return;
        }
    }
    if (AudioQueueStart(outputQueue, NULL)) CloseOutput();
}

static size_t EdenAudioSampleBatchCB(const int16_t *data, size_t frames) {
    if (!outputQueue || !data || frames > 1024) return frames;
    for (int i = 0; i < 4; ++i) {
        if (atomic_exchange(&busy[i], true)) continue;
        AudioQueueBufferRef b = slots[i];
        b->mAudioDataByteSize = (UInt32)frames * 4;
        memcpy(b->mAudioData, data, b->mAudioDataByteSize);
        if (AudioQueueEnqueueBuffer(outputQueue, b, 0, NULL)) atomic_store(&busy[i], false);
        break;
    }
    return frames;
}

