#include "CAudioBuffer.h"
#include <Accelerate/Accelerate.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

// The HAL mono tap writes one native Float32 input stream. Only the HAL thread
// writes slots; only the consumer advances readIndex. Neither waits for the other.
enum { framesPerBlock = 1024, maxInputChannels = 256 };
typedef struct {
    float samples[framesPerBlock];
    uint32_t frames;
    uint64_t sampleStart;
    uint64_t hostTime;
} AudioBlock;

struct PatterAudioRing {
    PatterAudioRing *right;
    uint32_t blocks;
    double ticksPerFrame;
    _Atomic bool discard;
    _Atomic bool formatChanged;

    // Separate producer (HAL IOProc) and consumer (Swift drain queue) state across
    // 128-byte Apple Silicon cache lines to eliminate false-sharing coherence traffic.
    _Alignas(128) _Atomic uint64_t writeIndex;
    _Atomic uint64_t dropped;
    uint64_t nextSample;

    _Alignas(128) _Atomic uint64_t readIndex;
    uint64_t nextReadSample;
    uint32_t readOffset;

    _Alignas(128) AudioBlock slots[];
};

PatterAudioRing *PatterRingCreate(double rate, unsigned int blocks) {
    if (!isfinite(rate) || rate <= 0 || blocks == 0 || blocks > 4096) return NULL;
    size_t totalBytes = sizeof(struct PatterAudioRing) + (size_t)blocks * sizeof(AudioBlock);
    size_t alignedBytes = (totalBytes + 127u) & ~(size_t)127u;
    PatterAudioRing *ring = aligned_alloc(128, alignedBytes);
    if (!ring) return NULL;
    memset(ring, 0, alignedBytes);
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    ring->ticksPerFrame = (1e9 / rate) * timebase.denom / timebase.numer;
    ring->blocks = blocks;
    atomic_init(&ring->writeIndex, 0);
    atomic_init(&ring->readIndex, 0);
    atomic_init(&ring->dropped, 0);
    atomic_init(&ring->discard, false);
    atomic_init(&ring->formatChanged, false);
    return ring;
}

PatterAudioRing *PatterStereoRingCreate(double rate, unsigned int blocks) {
    PatterAudioRing *left = PatterRingCreate(rate, blocks);
    if (!left) return NULL;
    left->right = PatterRingCreate(rate, blocks);
    if (!left->right) { free(left); return NULL; }
    return left;
}

PatterAudioRing *PatterRingChannel(PatterAudioRing *root, unsigned int channel) {
    if (!root || channel > 1) return NULL;
    return channel == 0 ? root : root->right;
}

void PatterRingDestroy(PatterAudioRing *ring) {
    if (!ring) return;
    free(ring->right);
    free(ring);
}

void PatterRingDiscard(PatterAudioRing *ring) {
    if (!ring) return;
    atomic_store_explicit(&ring->discard, true, memory_order_release);
}

uint64_t PatterRingTotalDropped(PatterAudioRing *ring) {
    if (!ring) return 0;
    return atomic_load_explicit(&ring->dropped, memory_order_relaxed);
}

bool PatterRingHasData(PatterAudioRing *ring) {
    if (!ring || atomic_load_explicit(&ring->discard, memory_order_acquire)) return false;
    return atomic_load_explicit(&ring->readIndex, memory_order_relaxed) !=
           atomic_load_explicit(&ring->writeIndex, memory_order_acquire);
}

bool PatterRingFormatChanged(PatterAudioRing *ring) {
    if (!ring) return false;
    return atomic_load_explicit(&ring->formatChanged, memory_order_acquire);
}

static void writeChannel(PatterAudioRing *ring, const float *samples, uint32_t stride,
                         uint32_t frames, uint64_t start, uint64_t host) {
    if (!ring || !samples || atomic_load_explicit(&ring->discard, memory_order_acquire)) return;
    const float zero = 0.0f;
    for (uint32_t offset = 0; offset < frames;) {
        uint64_t write = atomic_load_explicit(&ring->writeIndex, memory_order_relaxed);
        uint64_t read = atomic_load_explicit(&ring->readIndex, memory_order_acquire);
        if (write - read >= ring->blocks) {
            atomic_fetch_add_explicit(&ring->dropped, frames - offset, memory_order_relaxed);
            break;
        }
        AudioBlock *block = &ring->slots[write % ring->blocks];
        uint32_t count = frames - offset;
        if (count > framesPerBlock) count = framesPerBlock;
        if (stride == 1) {
            memcpy(block->samples, samples + offset, sizeof(float) * count);
        } else {
            vDSP_vsadd(samples + (size_t)offset * stride, (vDSP_Stride)stride, &zero,
                       block->samples, 1, count);
        }
        block->frames = count;
        block->sampleStart = start + offset;
        block->hostTime = host + (uint64_t)(offset * ring->ticksPerFrame);
        atomic_store_explicit(&ring->writeIndex, write + 1, memory_order_release);
        offset += count;
    }
}

OSStatus PatterCaptureIOProc(AudioObjectID device, const AudioTimeStamp *now,
                             const AudioBufferList *input, const AudioTimeStamp *time,
                             AudioBufferList *output, const AudioTimeStamp *outputTime, void *context) {
    PatterAudioRing *ring = context;
    if (!ring || !input || !input->mNumberBuffers) return noErr;
    if (atomic_load_explicit(&ring->discard, memory_order_acquire) &&
        (!ring->right || atomic_load_explicit(&ring->right->discard, memory_order_acquire))) return noErr;

    const uint32_t channels = ring->right ? 2 : 1;
    const AudioBuffer *first = &input->mBuffers[0];
    const float *left = first->mData, *right = NULL;
    uint32_t stride;
    if (input->mNumberBuffers == 1 && first->mNumberChannels == channels) {
        stride = channels;
        if (!left || !first->mDataByteSize) return noErr;
        if (first->mDataByteSize % (sizeof(float) * stride)) goto formatChanged;
        if (ring->right) right = left + 1;
    } else if (channels == 2 && input->mNumberBuffers == 2) {
        const AudioBuffer *second = &input->mBuffers[1];
        if (first->mNumberChannels != 1 || second->mNumberChannels != 1 ||
            first->mDataByteSize != second->mDataByteSize || first->mDataByteSize % sizeof(float)) goto formatChanged;
        if (!first->mDataByteSize) return noErr;
        right = second->mData;
        if (!left || !right) goto formatChanged;
        stride = 1;
    } else {
        goto formatChanged;
    }
    uint32_t frames = first->mDataByteSize / (sizeof(float) * stride);
    uint64_t start = ring->nextSample;
    ring->nextSample += frames;
    uint64_t host = time && (time->mFlags & kAudioTimeStampHostTimeValid)
                         ? time->mHostTime : mach_absolute_time();
    writeChannel(ring, left, stride, frames, start, host);
    if (ring->right) writeChannel(ring->right, right, stride, frames, start, host);
    return noErr;

formatChanged:
    atomic_store_explicit(&ring->formatChanged, true, memory_order_release);
    return noErr;
}

uint32_t PatterRingRead(PatterAudioRing *ring, float *output, uint32_t capacity,
                        uint64_t *sampleStart, uint64_t *hostTime, uint64_t *gap) {
    if (!ring || !capacity || !output || !sampleStart || !hostTime || !gap ||
        atomic_load_explicit(&ring->discard, memory_order_acquire)) return 0;
    uint64_t read = atomic_load_explicit(&ring->readIndex, memory_order_relaxed);
    if (read == atomic_load_explicit(&ring->writeIndex, memory_order_acquire)) return 0;
    AudioBlock *block = &ring->slots[read % ring->blocks];
    uint32_t count = block->frames - ring->readOffset;
    if (count > capacity) count = capacity;
    *sampleStart = block->sampleStart + ring->readOffset;
    *hostTime = block->hostTime + (uint64_t)(ring->readOffset * ring->ticksPerFrame);
    *gap = *sampleStart - ring->nextReadSample;
    ring->nextReadSample = *sampleStart + count;
    memcpy(output, block->samples + ring->readOffset, count * sizeof(float));
    ring->readOffset += count;
    if (ring->readOffset == block->frames) {
        ring->readOffset = 0;
        atomic_store_explicit(&ring->readIndex, read + 1, memory_order_release);
    }
    return count;
}

uint64_t PatterProcessStart(int32_t pid) {
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) return 0;
    return info.pbi_start_tvsec * 1000000 + info.pbi_start_tvusec;
}

int32_t PatterResponsibleProcess(int32_t pid) {
    // libSystem exports this without a header. If it ever goes away the service
    // simply stays unattributed.
    static pid_t (*lookup)(pid_t);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lookup = (pid_t (*)(pid_t))dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid"); });
    return lookup ? lookup(pid) : -1;
}

OSStatus PatterInstallIOProc(AudioObjectID device, PatterAudioRing *ring, AudioDeviceIOProcID *outProc) {
    if (!ring || !outProc) return kAudio_ParamError;
    return AudioDeviceCreateIOProcID(device, PatterCaptureIOProc, ring, outProc);
}

OSStatus PatterInputCaptureIOProc(AudioObjectID device, const AudioTimeStamp *now,
                                  const AudioBufferList *input, const AudioTimeStamp *time,
                                  AudioBufferList *output, const AudioTimeStamp *outputTime, void *context) {
    PatterAudioRing *ring = context;
    if (!ring || !input || !input->mNumberBuffers) return noErr;
    if (atomic_load_explicit(&ring->discard, memory_order_acquire) &&
        (!ring->right || atomic_load_explicit(&ring->right->discard, memory_order_acquire))) return noErr;

    uint32_t totalChannels = 0;
    uint32_t frames = 0;
    bool haveFrames = false;
    for (uint32_t b = 0; b < input->mNumberBuffers; b++) {
        const AudioBuffer *buf = &input->mBuffers[b];
        if (!buf->mNumberChannels) continue;
        if (buf->mNumberChannels > maxInputChannels || totalChannels > maxInputChannels - buf->mNumberChannels) {
            goto formatChanged;
        }
        if (!buf->mDataByteSize) return noErr;
        if (!buf->mData) goto formatChanged;
        uint32_t bytesPerFrame = (uint32_t)sizeof(float) * buf->mNumberChannels;
        if (buf->mDataByteSize % bytesPerFrame) goto formatChanged;
        uint32_t bufFrames = buf->mDataByteSize / bytesPerFrame;
        if (!haveFrames) {
            frames = bufFrames;
            haveFrames = true;
        } else if (bufFrames != frames) {
            goto formatChanged;
        }
        totalChannels += buf->mNumberChannels;
    }
    if (!haveFrames || frames == 0 || totalChannels == 0) return noErr;

    uint64_t start = ring->nextSample;
    ring->nextSample += frames;
    uint64_t host = time && (time->mFlags & kAudioTimeStampHostTimeValid)
                         ? time->mHostTime : mach_absolute_time();

    if (ring->right) {
        if (totalChannels < 2) goto formatChanged;
        const float *chPtr[2] = { NULL, NULL };
        uint32_t chStride[2] = { 1, 1 };
        uint32_t flat = 0;
        for (uint32_t b = 0; b < input->mNumberBuffers && flat < 2; b++) {
            const AudioBuffer *buf = &input->mBuffers[b];
            const float *base = buf->mData;
            for (uint32_t c = 0; c < buf->mNumberChannels && flat < 2; c++) {
                chPtr[flat] = base + c;
                chStride[flat] = buf->mNumberChannels;
                flat++;
            }
        }
        if (!chPtr[0] || !chPtr[1]) goto formatChanged;
        writeChannel(ring, chPtr[0], chStride[0], frames, start, host);
        writeChannel(ring->right, chPtr[1], chStride[1], frames, start, host);
        return noErr;
    }

    if (totalChannels == 1 && input->mNumberBuffers == 1) {
        writeChannel(ring, input->mBuffers[0].mData, 1, frames, start, host);
        return noErr;
    }

    // Lock-free N-channel to mono SIMD downmix via Accelerate vDSP on the HAL thread.
    float mixed[framesPerBlock];
    const float invChannels = 1.0f / (float)totalChannels;
    for (uint32_t offset = 0; offset < frames; offset += framesPerBlock) {
        uint32_t count = frames - offset;
        if (count > framesPerBlock) count = framesPerBlock;
        vDSP_vclr(mixed, 1, count);
        for (uint32_t b = 0; b < input->mNumberBuffers; b++) {
            const AudioBuffer *buf = &input->mBuffers[b];
            const uint32_t ch = buf->mNumberChannels;
            if (!ch || !buf->mData) continue;
            const float *src = (const float *)buf->mData + (size_t)offset * ch;
            if (ch == 1) {
                vDSP_vadd(mixed, 1, src, 1, mixed, 1, count);
            } else {
                for (uint32_t c = 0; c < ch; c++) {
                    vDSP_vadd(mixed, 1, src + c, (vDSP_Stride)ch, mixed, 1, count);
                }
            }
        }
        vDSP_vsmul(mixed, 1, &invChannels, mixed, 1, count);
        uint64_t chunkHost = host + (uint64_t)(offset * ring->ticksPerFrame);
        writeChannel(ring, mixed, 1, count, start + offset, chunkHost);
    }
    return noErr;

formatChanged:
    atomic_store_explicit(&ring->formatChanged, true, memory_order_release);
    return noErr;
}

OSStatus PatterInstallInputIOProc(AudioObjectID device, PatterAudioRing *ring, AudioDeviceIOProcID *outProc) {
    if (!ring || !outProc) return kAudio_ParamError;
    return AudioDeviceCreateIOProcID(device, PatterInputCaptureIOProc, ring, outProc);
}
