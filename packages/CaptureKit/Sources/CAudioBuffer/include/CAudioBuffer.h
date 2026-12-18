#pragma once
#include <CoreAudio/CoreAudio.h>
#include <stdint.h>

typedef struct PatterAudioRing PatterAudioRing;
PatterAudioRing *PatterRingCreate(double sampleRate, unsigned int blocks);
/* Each stereo lane is a mono ring with its own read cursor. The first ring
   owns the second. Destroy only the root after detaching the hardware callback. */
PatterAudioRing *PatterStereoRingCreate(double sampleRate, unsigned int blocks);
PatterAudioRing *PatterRingChannel(PatterAudioRing *root, unsigned int channel);
void PatterRingDestroy(PatterAudioRing *ring);
uint32_t PatterRingRead(PatterAudioRing *ring, float *output, uint32_t capacity,
                        uint64_t *sampleStart, uint64_t *hostTime, uint64_t *gap);
uint64_t PatterRingTotalDropped(PatterAudioRing *ring);
bool PatterRingHasData(PatterAudioRing *ring);
bool PatterRingFormatChanged(PatterAudioRing *ring);
void PatterRingDiscard(PatterAudioRing *ring);
OSStatus PatterInstallIOProc(AudioObjectID device, PatterAudioRing *ring, AudioDeviceIOProcID *outProc);
OSStatus PatterCaptureIOProc(AudioObjectID device, const AudioTimeStamp *now,
                            const AudioBufferList *input, const AudioTimeStamp *time,
                            AudioBufferList *output, const AudioTimeStamp *outputTime, void *context);
OSStatus PatterInstallInputIOProc(AudioObjectID device, PatterAudioRing *ring, AudioDeviceIOProcID *outProc);
OSStatus PatterInputCaptureIOProc(AudioObjectID device, const AudioTimeStamp *now,
                                  const AudioBufferList *input, const AudioTimeStamp *time,
                                  AudioBufferList *output, const AudioTimeStamp *outputTime, void *context);
uint64_t PatterProcessStart(int32_t pid);
/* The process a system service is working for, or -1 when macOS cannot tell. */
int32_t PatterResponsibleProcess(int32_t pid);
