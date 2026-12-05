#ifndef PATTER_CORE_H
#define PATTER_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PatterCore PatterCore;

typedef struct {
    uint64_t source_id;
    uint64_t epoch;
    uint64_t segment_id;
    uint64_t start_sample; /* inclusive, 16 kHz source clock */
    uint64_t end_sample;   /* exclusive */
    uint64_t start_ns;     /* client monotonic clock */
    uint64_t end_ns;
    const float *samples;
    size_t count;
} PatterSegment;

typedef struct {
    uint64_t samples_received;
    uint64_t discontinuities;
    uint64_t missing_samples;
    uint64_t dropped_segments;
    size_t ready_segments;
} PatterSourceStats;

/* Thread-safe on consumer/worker queues. Never call from a HAL IOProc.
   Join all callers before freeing the core. */
PatterCore *patter_core_new(void);
void patter_core_free(PatterCore *core);

/* Starting an existing ID discards its queued audio and issues a fresh
   epoch. Zero denotes failure. Other sources keep their clocks and epochs. */
uint64_t patter_core_start(PatterCore *core, uint64_t source_id);
bool patter_core_stop(PatterCore *core, uint64_t source_id, uint64_t epoch);
bool patter_core_is_current(PatterCore *core, uint64_t source_id, uint64_t epoch);

/* Normalized mono Float32 at 16000 Hz. start_ns timestamps the first sample,
   not the time this call was issued. Send ordered, non-overlapping buffers.
   A forward gap closes the current utterance and starts a fresh audio span.
   Zero samples is a no-op on a current source. Input is borrowed for the call. */
bool patter_core_push(PatterCore *core, uint64_t source_id, uint64_t epoch,
                      uint64_t start_sample, uint64_t start_ns,
                      const float *samples, size_t count);

/* Finalize remaining speech at a natural EOF. For a privacy stop, use stop
   directly so pending audio is discarded. */
bool patter_core_flush(PatterCore *core, uint64_t source_id, uint64_t epoch);
bool patter_core_stats(PatterCore *core, uint64_t source_id, uint64_t epoch,
                       PatterSourceStats *out);

/* Round-robin between sources with completed utterances. NULL when empty.
   Caller owns the returned segment (including its borrowed samples) until
   patter_segment_free. Recheck the epoch before publishing async results. */
PatterSegment *patter_core_next(PatterCore *core);
/* Latest voiced prefix, round-robin across sources. NULL when a final is
   queued or no prefix is eligible. First draft after 0.8 s of voiced input;
   subsequent drafts need 1.2 s of additional source timeline. The final
   keeps the same source_id, epoch and segment_id. Release like a final.
   An exported snapshot can go stale while ASR runs: discard it if its epoch
   changed, its final arrived, or a newer prefix was already presented. */
PatterSegment *patter_core_next_draft(PatterCore *core);
/* Skip sources with in-flight requests without consuming their audio. */
PatterSegment *patter_core_next_available(PatterCore *core, const uint64_t *busy,
                                          size_t count, bool draft);
void patter_segment_free(PatterSegment *segment);

#ifdef __cplusplus
}
#endif
#endif
