//! Source-scoped clocks, energy endpointing, and bounded utterance delivery.
//! The C contract is in include/patter_core.h.
mod audio;

use audio::{AudioSegment, Track};
use std::collections::{HashMap, VecDeque};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;
use std::sync::{Mutex, MutexGuard};

#[derive(Default)]
struct Session {
    epoch: u64,
    tracks: HashMap<u64, Track>,
    ready: VecDeque<u64>,
    draft_order: VecDeque<u64>,
}

impl Session {
    fn start(&mut self, id: u64) -> u64 {
        let Some(epoch) = self.epoch.checked_add(1) else {
            return 0;
        };
        self.epoch = epoch;
        self.ready.retain(|&key| key != id);
        if self.tracks.insert(id, Track::new(epoch)).is_none() {
            self.draft_order.push_back(id);
        }
        epoch
    }

    fn current(&self, id: u64, epoch: u64) -> bool {
        self.tracks
            .get(&id)
            .is_some_and(|track| track.epoch == epoch)
    }

    fn stop(&mut self, id: u64, epoch: u64) -> bool {
        if !self.current(id, epoch) {
            return false;
        }
        self.tracks.remove(&id);
        self.ready.retain(|&key| key != id);
        self.draft_order.retain(|&key| key != id);
        true
    }

    fn update(&mut self, id: u64, epoch: u64, apply: impl FnOnce(&mut Track) -> bool) -> bool {
        let Some(track) = self
            .tracks
            .get_mut(&id)
            .filter(|track| track.epoch == epoch)
        else {
            return false;
        };
        let was_empty = track.ready.is_empty();
        let accepted = apply(track);
        if was_empty && !track.ready.is_empty() {
            self.ready.push_back(id);
        }
        accepted
    }

    fn next(&mut self) -> Option<(u64, u64, AudioSegment)> {
        self.next_final_except(&[])
    }

    fn next_final_except(&mut self, busy: &[u64]) -> Option<(u64, u64, AudioSegment)> {
        let index = self.ready.iter().position(|id| !busy.contains(id))?;
        let id = self.ready.remove(index)?;
        let track = self.tracks.get_mut(&id)?;
        let segment = track.ready.pop_front()?;
        if !track.ready.is_empty() {
            self.ready.push_back(id);
        }
        Some((id, track.epoch, segment))
    }

    fn next_draft(&mut self) -> Option<(u64, u64, AudioSegment)> {
        self.next_draft_except(&[])
    }

    fn next_draft_except(&mut self, busy: &[u64]) -> Option<(u64, u64, AudioSegment)> {
        if self.ready.iter().any(|id| !busy.contains(id)) {
            return None;
        }
        // Keep only source IDs in this roster. A prefix is copied only when a
        // consumer has capacity, directly from the source's current utterance.
        for _ in 0..self.draft_order.len() {
            let id = self.draft_order.pop_front()?;
            self.draft_order.push_back(id);
            if busy.contains(&id) {
                continue;
            }
            let track = self.tracks.get_mut(&id)?;
            if let Some(segment) = track.take_draft() {
                return Some((id, track.epoch, segment));
            }
        }
        None
    }
}

pub struct PatterCore {
    session: Mutex<Session>,
}

unsafe fn lock<'a>(core: *mut PatterCore) -> Option<MutexGuard<'a, Session>> {
    // Callers own the core lifetime. A NULL handle is accepted as an error.
    let core = unsafe { core.as_ref() }?;
    Some(core.session.lock().unwrap_or_else(|err| err.into_inner()))
}

#[repr(C)]
pub struct PatterSegment {
    pub source_id: u64,
    pub epoch: u64,
    pub segment_id: u64,
    pub start_sample: u64,
    pub end_sample: u64,
    pub start_ns: u64,
    pub end_ns: u64,
    pub samples: *const f32,
    pub count: usize,
}

#[repr(C)]
struct OwnedSegment {
    header: PatterSegment,
    _storage: Vec<f32>,
}

#[repr(C)]
pub struct PatterSourceStats {
    pub samples_received: u64,
    pub discontinuities: u64,
    pub missing_samples: u64,
    pub dropped_segments: u64,
    pub ready_segments: usize,
}

#[unsafe(no_mangle)]
pub extern "C" fn patter_core_new() -> *mut PatterCore {
    catch_unwind(|| {
        Box::into_raw(Box::new(PatterCore {
            session: Mutex::default(),
        }))
    })
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// `core` must be NULL or a live handle from new, with no concurrent callers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn patter_core_free(core: *mut PatterCore) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !core.is_null() {
            drop(unsafe { Box::from_raw(core) });
        }
    }));
}

/// # Safety
/// `core` must be NULL or live for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn patter_core_start(core: *mut PatterCore, source_id: u64) -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        unsafe { lock(core) }.map_or(0, |mut session| session.start(source_id))
    }))
    .unwrap_or(0)
}

/// # Safety
/// `core` must be NULL or live for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn patter_core_stop(
    core: *mut PatterCore,
    source_id: u64,
    epoch: u64,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        unsafe { lock(core) }.is_some_and(|mut session| session.stop(source_id, epoch))
    }))
    .unwrap_or(false)
}

/// # Safety
/// `core` must be NULL or live for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn patter_core_is_current(
    core: *mut PatterCore,
    source_id: u64,
    epoch: u64,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        unsafe { lock(core) }.is_some_and(|session| session.current(source_id, epoch))
    }))
    .unwrap_or(false)
}

/// # Safety
/// `core` must be NULL or live. Nonempty input must point to `count` aligned,
/// initialized floats readable for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn patter_core_push(
    core: *mut PatterCore,
    source_id: u64,
    epoch: u64,
    start_sample: u64,
    start_ns: u64,
    samples: *const f32,
    count: usize,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        let Some(mut session) = (unsafe { lock(core) }) else {
            return false;
        };
        if count == 0 {
            return session.current(source_id, epoch);
        }
        if samples.is_null()
            || !samples.is_aligned()
            || count > isize::MAX as usize / size_of::<f32>()
        {
            return false;
        }
        session.update(source_id, epoch, |track| {
            track.push(start_sample, start_ns, unsafe {
                std::slice::from_raw_parts(samples, count)
            })
        })
    }))
    .unwrap_or(false)
}

/// # Safety
/// `core` must be NULL or live for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn patter_core_flush(
    core: *mut PatterCore,
    source_id: u64,
    epoch: u64,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        unsafe { lock(core) }.is_some_and(|mut session| {
            session.update(source_id, epoch, |track| {
                track.flush();
                true
            })
        })
    }))
    .unwrap_or(false)
}

/// # Safety
/// `core` must be NULL or live. A non-null output must be writable and aligned.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn patter_core_stats(
    core: *mut PatterCore,
    source_id: u64,
    epoch: u64,
    out: *mut PatterSourceStats,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if out.is_null() || !out.is_aligned() {
            return false;
        }
        let Some(session) = (unsafe { lock(core) }) else {
            return false;
        };
        let Some(track) = session
            .tracks
            .get(&source_id)
            .filter(|track| track.epoch == epoch)
        else {
            return false;
        };
        unsafe {
            out.write(PatterSourceStats {
                samples_received: track.received,
                discontinuities: track.gaps,
                missing_samples: track.missing,
                dropped_segments: track.dropped,
                ready_segments: track.ready.len(),
            })
        };
        true
    }))
    .unwrap_or(false)
}

/// # Safety
/// `core` must be NULL or live for this call. Release the returned segment once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn patter_core_next(core: *mut PatterCore) -> *mut PatterSegment {
    catch_unwind(AssertUnwindSafe(|| {
        export_segment((unsafe { lock(core) }).and_then(|mut session| session.next()))
    }))
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// `core` must be NULL or live for this call. Release the returned snapshot once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn patter_core_next_draft(core: *mut PatterCore) -> *mut PatterSegment {
    catch_unwind(AssertUnwindSafe(|| {
        export_segment((unsafe { lock(core) }).and_then(|mut session| session.next_draft()))
    }))
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// `core` must be NULL or live. `busy` must hold `count` readable source IDs
/// when nonempty. Release a returned snapshot with `patter_segment_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn patter_core_next_available(
    core: *mut PatterCore,
    busy: *const u64,
    count: usize,
    draft: bool,
) -> *mut PatterSegment {
    catch_unwind(AssertUnwindSafe(|| {
        let excluded = if count == 0 {
            &[]
        } else if busy.is_null()
            || !busy.is_aligned()
            || count > isize::MAX as usize / size_of::<u64>()
        {
            return ptr::null_mut();
        } else {
            unsafe { std::slice::from_raw_parts(busy, count) }
        };
        export_segment(unsafe { lock(core) }.and_then(|mut session| {
            if draft {
                session.next_draft_except(excluded)
            } else {
                session.next_final_except(excluded)
            }
        }))
    }))
    .unwrap_or(ptr::null_mut())
}

fn export_segment(next: Option<(u64, u64, AudioSegment)>) -> *mut PatterSegment {
    let Some((source_id, epoch, segment)) = next else {
        return ptr::null_mut();
    };
    let header = PatterSegment {
        source_id,
        epoch,
        segment_id: segment.id,
        start_sample: segment.start,
        end_sample: segment.start + segment.pcm.len() as u64,
        start_ns: segment.start_ns,
        end_ns: segment.end_ns,
        samples: segment.pcm.as_ptr(),
        count: segment.pcm.len(),
    };
    Box::into_raw(Box::new(OwnedSegment {
        header,
        _storage: segment.pcm,
    }))
    .cast()
}

/// # Safety
/// `segment` must be NULL or an unreleased pointer returned by next.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn patter_segment_free(segment: *mut PatterSegment) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !segment.is_null() {
            // The C view is the first field of this repr(C) allocation.
            drop(unsafe { Box::from_raw(segment.cast::<OwnedSegment>()) });
        }
    }));
}
