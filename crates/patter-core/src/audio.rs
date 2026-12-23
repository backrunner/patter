use std::collections::VecDeque;

const FRAME: usize = 320; // 20 ms at 16 kHz
const PRE_ROLL: usize = FRAME * 10;
const RELEASE: usize = FRAME * 15; // 300 ms silence hangover for crisp short-phrase finalization
// After two seconds, prefer a 200 ms phrase break over an eventual cut
// through a word at four seconds. Short utterances retain the full hangover.
const PHRASE_LENGTH: usize = FRAME * 100;
const PHRASE_BREAK: usize = FRAME * 10;
const TAIL: usize = FRAME * 5;
const MAX_UTTERANCE: usize = FRAME * 200;
const MIN_VOICE: usize = FRAME * 2;
const FIRST_DRAFT_VOICE: usize = FRAME * 20; // 400 ms voiced (+ 200 ms pre-roll) for snappy first caption
const DRAFT_INTERVAL: usize = FRAME * 18; // 360 ms live draft cadence matching <100 ms MLX inference
const RMS_FLOOR: f64 = 0.003;
const SAMPLE_NS: u64 = 62_500;
const CLOCK_TOLERANCE_NS: u64 = 200_000_000;
const CLOCK_SUSPEND_NS: u64 = 2_000_000_000;
const READY_LIMIT: usize = 3;

pub(crate) struct AudioSegment {
    pub id: u64,
    pub start: u64,
    pub start_ns: u64,
    pub end_ns: u64,
    pub pcm: Vec<f32>,
}

#[derive(Default)]
struct Utterance {
    history: VecDeque<f32>,
    pcm: Vec<f32>,
    start: u64,
    voiced: usize,
    trailing: usize,
    last_draft_length: Option<usize>,
}

impl Utterance {
    fn frame(&mut self, start: u64, pcm: &[f32]) -> Option<(u64, Vec<f32>)> {
        let power: f64 = pcm.iter().map(|&s| f64::from(s).powi(2)).sum();
        let voiced = power >= RMS_FLOOR.powi(2) * pcm.len() as f64;
        if self.pcm.is_empty() {
            if !voiced {
                self.history.extend(pcm);
                let expired = self.history.len().saturating_sub(PRE_ROLL);
                self.history.drain(..expired);
                return None;
            }
            self.start = start - self.history.len() as u64;
            self.pcm.extend(self.history.drain(..));
        }
        self.pcm.extend_from_slice(pcm);
        if voiced {
            self.voiced += pcm.len();
            self.trailing = 0;
        } else {
            self.trailing += pcm.len();
        }
        let release = if self.pcm.len() >= PHRASE_LENGTH {
            PHRASE_BREAK
        } else {
            RELEASE
        };
        if self.trailing >= release || self.pcm.len() >= MAX_UTTERANCE {
            self.finish()
        } else {
            None
        }
    }

    fn finish(&mut self) -> Option<(u64, Vec<f32>)> {
        self.last_draft_length = None;
        let mut pcm = std::mem::take(&mut self.pcm);
        let keep = pcm.len() - self.trailing.saturating_sub(TAIL);
        let history_start = keep.max(pcm.len().saturating_sub(PRE_ROLL));
        self.history.extend(&pcm[history_start..]);
        pcm.truncate(keep);
        let voiced = std::mem::take(&mut self.voiced);
        self.trailing = 0;
        (voiced >= MIN_VOICE).then_some((self.start, pcm))
    }
}

#[derive(Clone, Copy)]
struct Clock {
    start: u64,
    time_ns: u64,
    next: u64,
}

impl Clock {
    fn time(&self, sample: u64) -> Option<u64> {
        self.time_ns
            .checked_add(sample.checked_sub(self.start)?.checked_mul(SAMPLE_NS)?)
    }

    fn segment(self, id: u64, start: u64, pcm: Vec<f32>) -> AudioSegment {
        // The prefix and the final use the same checked source span.
        AudioSegment {
            id,
            start,
            start_ns: self.time(start).expect("accepted start"),
            end_ns: self.time(start + pcm.len() as u64).expect("accepted end"),
            pcm,
        }
    }
}

pub(crate) struct Track {
    pub epoch: u64,
    clock: Option<Clock>,
    last_end_ns: u64,
    frame: Vec<f32>,
    utterance: Utterance,
    next_id: u64,
    pub ready: VecDeque<AudioSegment>,
    pub received: u64,
    pub missing: u64,
    pub gaps: u64,
    pub dropped: u64,
}

impl Track {
    pub fn new(epoch: u64) -> Self {
        Self {
            epoch,
            clock: None,
            last_end_ns: 0,
            frame: Vec::with_capacity(FRAME),
            utterance: Utterance::default(),
            next_id: 0,
            ready: VecDeque::new(),
            received: 0,
            missing: 0,
            gaps: 0,
            dropped: 0,
        }
    }

    fn enqueue(&mut self, (start, pcm): (u64, Vec<f32>), clock: Clock) {
        let segment = clock.segment(self.next_id, start, pcm);
        self.last_end_ns = self.last_end_ns.max(segment.end_ns);
        self.next_id += 1;
        if self.ready.len() == READY_LIMIT {
            self.ready.pop_front();
            self.dropped += 1;
        }
        self.ready.push_back(segment);
    }

    pub fn take_draft(&mut self) -> Option<AudioSegment> {
        let clock = self.clock?;
        let utterance = &mut self.utterance;
        let voiced_end = utterance.pcm.len() - utterance.trailing;
        if utterance.voiced < FIRST_DRAFT_VOICE
            || utterance
                .last_draft_length
                .is_some_and(|last| voiced_end < last + DRAFT_INTERVAL)
        {
            return None;
        }
        utterance.last_draft_length = Some(voiced_end);
        Some(clock.segment(
            self.next_id,
            utterance.start,
            utterance.pcm[..voiced_end].to_vec(),
        ))
    }

    fn consume_frame(&mut self, start: u64, clock: Clock, hw_frame_end_ns: Option<u64>) {
        let completed = self.utterance.frame(start, &self.frame);
        self.frame.clear();
        if let Some(segment) = completed {
            self.enqueue(segment, clock);
            if self.utterance.pcm.is_empty()
                && let Some(hw_ns) = hw_frame_end_ns
            {
                let cut_sample = start + FRAME as u64;
                let buffered = self.utterance.history.len() as u64;
                let anchor_sample = cut_sample - buffered;
                let anchor_ns = hw_ns
                    .saturating_sub(buffered * SAMPLE_NS)
                    .max(self.last_end_ns);
                let updated = Clock {
                    start: anchor_sample,
                    time_ns: anchor_ns,
                    next: clock.next,
                };
                if updated.time(clock.next).is_some() {
                    self.clock = Some(updated);
                }
            }
        }
    }

    pub fn flush(&mut self) {
        if let Some(clock) = self.clock {
            if !self.frame.is_empty() {
                self.consume_frame(clock.next - self.frame.len() as u64, clock, None);
            }
            if let Some(segment) = self.utterance.finish() {
                self.enqueue(segment, clock);
            }
            self.utterance.history.clear();
        }
    }

    pub fn push(&mut self, start: u64, ns: u64, pcm: &[f32]) -> bool {
        if pcm.is_empty() {
            return true;
        }
        let Some(end) = start.checked_add(pcm.len() as u64) else {
            return false;
        };
        let mut clock = Clock {
            start,
            time_ns: ns,
            next: end,
        };
        if clock.time(end).is_none() {
            return false;
        }
        if let Some(old) = self.clock {
            if start < old.next {
                return false;
            }
            let expected_ns = old.time(old.next).expect("accepted clock");
            if start == old.next {
                if ns.saturating_add(CLOCK_SUSPEND_NS) < expected_ns {
                    return false;
                }
                if ns > expected_ns.saturating_add(CLOCK_SUSPEND_NS) {
                    let worst_case = Clock {
                        start,
                        time_ns: ns.max(expected_ns).max(self.last_end_ns),
                        next: end,
                    };
                    if worst_case.time(end).is_none() {
                        return false;
                    }
                    self.flush();
                    self.gaps += 1;
                    clock = Clock {
                        start,
                        time_ns: ns.max(self.last_end_ns),
                        next: end,
                    };
                } else if expected_ns.abs_diff(ns) <= CLOCK_TOLERANCE_NS
                    || !self.utterance.pcm.is_empty()
                {
                    clock = Clock { next: end, ..old };
                } else {
                    let buffered = (self.frame.len() + self.utterance.history.len()) as u64;
                    let anchor_sample = start - buffered;
                    let anchor_ns = ns.saturating_sub(buffered * SAMPLE_NS).max(self.last_end_ns);
                    clock = Clock {
                        start: anchor_sample,
                        time_ns: anchor_ns,
                        next: end,
                    };
                }
                if clock.time(end).is_none() {
                    return false;
                }
            } else {
                if ns.saturating_add(CLOCK_SUSPEND_NS) < expected_ns {
                    return false;
                }
                let candidate = Clock {
                    start,
                    time_ns: ns.max(expected_ns).max(self.last_end_ns),
                    next: end,
                };
                if candidate.time(end).is_none() {
                    return false;
                }
                self.flush();
                self.gaps += 1;
                self.missing = self.missing.saturating_add(start - old.next);
                clock = Clock {
                    start,
                    time_ns: ns.max(expected_ns).max(self.last_end_ns),
                    next: end,
                };
            }
        }
        self.clock = Some(clock);
        self.received = self.received.saturating_add(pcm.len() as u64);
        let mut offset = 0;
        while offset < pcm.len() {
            let len = (FRAME - self.frame.len()).min(pcm.len() - offset);
            self.frame
                .extend(pcm[offset..offset + len].iter().map(|&s| {
                    if s.is_finite() {
                        s.clamp(-1.0, 1.0)
                    } else {
                        0.0
                    }
                }));
            offset += len;
            if self.frame.len() == FRAME {
                let active_clock = self.clock.expect("initialized clock");
                let hw_frame_end_ns = ns.checked_add((offset as u64).saturating_mul(SAMPLE_NS));
                self.consume_frame(
                    start + offset as u64 - FRAME as u64,
                    active_clock,
                    hw_frame_end_ns,
                );
            }
        }
        true
    }
}
