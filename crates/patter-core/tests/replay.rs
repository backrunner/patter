use patter_core::*;
use std::ptr;

struct Replay(*mut PatterCore);

impl Replay {
    fn new() -> Self {
        Self(patter_core_new())
    }

    fn push(&self, id: u64, epoch: u64, sample: u64, pcm: &[f32]) -> bool {
        unsafe {
            patter_core_push(
                self.0,
                id,
                epoch,
                sample,
                sample * 62_500,
                pcm.as_ptr(),
                pcm.len(),
            )
        }
    }

    fn next(&self) -> Option<(u64, u64, u64, u64, Vec<f32>)> {
        self.read(patter_core_next)
    }

    fn draft(&self) -> Option<(u64, u64, u64, u64, Vec<f32>)> {
        self.read(patter_core_next_draft)
    }

    fn read(
        &self,
        take: unsafe extern "C" fn(*mut PatterCore) -> *mut PatterSegment,
    ) -> Option<(u64, u64, u64, u64, Vec<f32>)> {
        unsafe {
            let pointer = take(self.0);
            let segment = pointer.as_ref()?;
            assert_eq!(
                segment.end_sample - segment.start_sample,
                segment.count as u64
            );
            assert_eq!(
                segment.end_ns - segment.start_ns,
                segment.count as u64 * 62_500
            );
            let pcm = std::slice::from_raw_parts(segment.samples, segment.count).to_vec();
            let result = (
                segment.source_id,
                segment.epoch,
                segment.segment_id,
                segment.start_sample,
                pcm,
            );
            patter_segment_free(pointer);
            Some(result)
        }
    }

    fn stats(&self, id: u64, epoch: u64) -> PatterSourceStats {
        unsafe {
            let mut stats = std::mem::MaybeUninit::uninit();
            assert!(patter_core_stats(self.0, id, epoch, stats.as_mut_ptr()));
            stats.assume_init()
        }
    }
}

impl Drop for Replay {
    fn drop(&mut self) {
        unsafe { patter_core_free(self.0) }
    }
}

#[test]
fn two_overlapping_sources_keep_private_audio_clocks_and_epochs() {
    let replay = Replay::new();
    let a = unsafe { patter_core_start(replay.0, 11) };
    let b = unsafe { patter_core_start(replay.0, 22) };
    for sample in (0..16_000).step_by(160) {
        let speech = (4800..9600).contains(&sample);
        assert!(replay.push(11, a, sample, &[if speech { 0.2 } else { 0.0 }; 160]));
        assert!(replay.push(
            22,
            b,
            sample + 1000,
            &[if speech { -0.7 } else { 0.0 }; 160]
        ));
    }
    for (id, epoch, start, amplitude) in [(11, a, 1600, 0.2), (22, b, 2600, -0.7)] {
        let (actual_id, actual_epoch, segment, position, pcm) = replay.next().unwrap();
        assert_eq!(
            (actual_id, actual_epoch, segment, position),
            (id, epoch, 0, start)
        );
        assert_eq!(pcm.len(), 3200 + 4800 + 1600);
        assert_eq!(pcm.iter().filter(|&&s| s == amplitude).count(), 4800);
        assert!(pcm.iter().all(|&s| s == amplitude || s == 0.0));
    }
    let a2 = unsafe { patter_core_start(replay.0, 11) };
    assert_ne!(a2, a);
    assert!(!replay.push(11, a, 16_000, &[1.; 160]));
    assert!(!unsafe { patter_core_stop(replay.0, 11, a) });
    assert!(unsafe { patter_core_is_current(replay.0, 22, b) });
    assert!(replay.push(22, b, 17_000, &[-0.7; 1600]));
    assert!(unsafe { patter_core_flush(replay.0, 22, b) });
    assert_eq!(replay.next().unwrap().2, 1);
}

#[test]
fn queue_is_bounded_and_one_busy_source_cannot_starve_another() {
    let replay = Replay::new();
    let a = unsafe { patter_core_start(replay.0, 1) };
    let b = unsafe { patter_core_start(replay.0, 2) };
    for (id, epoch) in [(1, a), (2, b)] {
        for n in 0..4 {
            assert!(replay.push(id, epoch, n * 64_000, &vec![0.5; 64_000]));
        }
        let stats = replay.stats(id, epoch);
        assert_eq!((stats.ready_segments, stats.dropped_segments), (3, 1));
    }
    assert_eq!(replay.next().unwrap().0, 1);
    assert_eq!(replay.next().unwrap().0, 2);
    assert!(unsafe { patter_core_stop(replay.0, 1, a) });
    assert!(!unsafe { patter_core_is_current(replay.0, 1, a) });
    assert_eq!(replay.next().unwrap().0, 2);
    assert_eq!(replay.next().unwrap().0, 2);
    assert!(replay.next().is_none());
}

#[test]
fn gaps_finalize_without_stitching_and_duplicate_or_wrapping_input_is_rejected() {
    let replay = Replay::new();
    let epoch = unsafe { patter_core_start(replay.0, 4) };
    assert!(replay.push(4, epoch, 0, &[0.2; 693]));
    assert!(!replay.push(4, epoch, 100, &[0.5; 160]));
    assert!(replay.push(4, epoch, 1000, &[-0.4; 821]));
    assert!(unsafe { patter_core_flush(replay.0, 4, epoch) });
    assert!(unsafe { patter_core_flush(replay.0, 4, epoch) });
    let (_, _, _, pos_a, pcm_a) = replay.next().unwrap();
    let (_, _, _, pos_b, pcm_b) = replay.next().unwrap();
    assert_eq!((pos_a, pos_b), (0, 1000));
    assert_eq!(pcm_a, vec![0.2; 693]);
    assert_eq!(pcm_b, vec![-0.4; 821]);
    assert!(replay.next().is_none());
    let stats = replay.stats(4, epoch);
    assert_eq!(
        (
            stats.missing_samples,
            stats.discontinuities,
            stats.samples_received
        ),
        (307, 1, 1514)
    );
    unsafe {
        assert!(!patter_core_push(
            replay.0,
            4,
            epoch,
            u64::MAX,
            u64::MAX,
            [0.0].as_ptr(),
            1
        ));
        assert!(!patter_core_push(replay.0, 4, epoch, 0, 0, ptr::null(), 1));
        assert!(patter_core_push(replay.0, 4, epoch, 0, 0, ptr::null(), 0));
    }
}

#[test]
fn quiet_and_invalid_floats_never_create_speech_work() {
    let replay = Replay::new();
    let epoch = unsafe { patter_core_start(replay.0, 1) };
    for n in 0..100 {
        assert!(replay.push(
            1,
            epoch,
            (n * 193) as u64,
            &[if n % 2 == 0 { f32::NAN } else { 0.0 }; 193]
        ));
    }
    assert!(unsafe { patter_core_flush(replay.0, 1, epoch) });
    assert!(replay.next().is_none());
}

#[test]
fn draft_updates_are_latest_voiced_prefixes_with_final_identity() {
    let r = Replay::new();
    let epoch = unsafe { patter_core_start(r.0, 5) };
    assert!(r.push(5, epoch, 0, &vec![0.; 6400]));
    assert!(r.push(5, epoch, 6400, &vec![0.1; 6_080]));
    assert!(r.draft().is_none()); // pre-roll does not count as voiced input
    assert!(r.push(5, epoch, 12_480, &[0.1; 320]));
    let (source, generation, id, start, first) = r.draft().unwrap();
    assert_eq!(
        (source, generation, id, start, first.len()),
        (5, epoch, 0, 3200, 9_600)
    );
    assert!(r.draft().is_none());
    assert!(r.push(5, epoch, 12_800, &vec![0.; 3200]));
    assert!(r.draft().is_none()); // a short pause never republishes old words
    assert!(r.push(5, epoch, 16_000, &vec![0.2; 6_400]));
    assert!(r.push(5, epoch, 22_400, &[0.; 960]));
    let second = r.draft().unwrap();
    assert_eq!(second.2, id);
    assert_eq!(&second.4[..first.len()], first);
    assert_eq!(second.3 + second.4.len() as u64, 22_400); // trims trailing quiet
    assert!(r.push(5, epoch, 23_360, &vec![0.; 6400]));
    assert!(r.draft().is_none());
    let final_segment = r.next().unwrap();
    assert_eq!(final_segment.2, id);
    assert_eq!(&final_segment.4[..second.4.len()], second.4);
    assert!(r.draft().is_none());
}

#[test]
fn drafts_are_isolated_fair_and_do_not_outrank_another_sources_final() {
    let r = Replay::new();
    let a = unsafe { patter_core_start(r.0, 1) };
    let b = unsafe { patter_core_start(r.0, 2) };
    assert!(r.push(1, a, 0, &vec![0.25; 16_000]));
    assert!(r.push(2, b, 0, &vec![-0.5; 16_000]));
    assert_eq!(r.draft().unwrap().0, 1);
    assert!(r.push(1, a, 16_000, &vec![0.25; 24_000]));
    let draft_b = r.draft().unwrap();
    assert_eq!((draft_b.0, draft_b.1), (2, b));
    assert!(draft_b.4.iter().all(|&v| v == -0.5));
    assert!(unsafe { patter_core_flush(r.0, 2, b) });
    assert!(r.draft().is_none());
    assert_eq!(r.next().unwrap().0, 2);
    let current = unsafe { patter_core_start(r.0, 1) };
    assert!(r.draft().is_none()); // backlog from the old epoch was discarded
    assert!(r.push(1, current, 0, &vec![0.8; 16_000]));
    assert!(unsafe { patter_core_stop(r.0, 1, current) });
    assert!(r.draft().is_none());
}

#[test]
fn long_speech_starts_a_new_draft_only_after_the_hard_cut_final() {
    let r = Replay::new();
    let epoch = unsafe { patter_core_start(r.0, 6) };
    assert!(r.push(6, epoch, 0, &vec![0.1; 48_000]));
    let first = r.draft().unwrap(); // one snapshot even if the consumer was idle
    assert_eq!((first.2, first.4.len()), (0, 48_000));
    assert!(r.draft().is_none());
    assert!(r.push(6, epoch, 48_000, &vec![0.2; 32_000]));
    assert!(r.draft().is_none());
    let completed = r.next().unwrap();
    assert_eq!((completed.2, completed.4.len()), (0, 64_000));
    let later = r.draft().unwrap();
    assert_eq!((later.2, later.3, later.4.len()), (1, 64_000, 16_000));
    assert!(r.draft().is_none());
}

#[test]
fn long_phrase_break_prevents_a_split_word_and_preserves_short_replies() {
    let r = Replay::new();
    let epoch = unsafe { patter_core_start(r.0, 2) };
    // A long sentence, 220 ms between phrases, and a word straddling 4 s.
    // Every voiced sample belongs to exactly one final segment.
    let mut pcm = vec![0.25; 55_040];
    pcm.extend(vec![0.; 3520]);
    pcm.extend(vec![-0.25; 11_200]);
    pcm.extend(vec![0.; 6400]);
    assert!(r.push(2, epoch, 0, &pcm));
    let first = r.next().unwrap();
    let second = r.next().unwrap();
    assert_eq!(first.4.iter().filter(|&&s| s == 0.25).count(), 55_040);
    assert!(first.4.iter().all(|&s| s >= 0.0));
    assert_eq!(second.4.iter().filter(|&&s| s == -0.25).count(), 11_200);
    assert!(second.3 < 64_000 && second.3 + second.4.len() as u64 > 64_000);
    assert!(r.next().is_none());

    // A 180 ms standalone reply still emits after a genuine endpoint.
    let mut reply = vec![0.3; 2880];
    reply.extend(vec![0.; 6400]);
    assert!(r.push(2, epoch, pcm.len() as u64, &reply));
    assert_eq!(
        r.next().unwrap().4.iter().filter(|&&s| s == 0.3).count(),
        2880
    );
}

#[test]
fn gradual_crystal_clock_drift_reanchors_without_false_gaps_or_mid_word_cuts() {
    let r = Replay::new();
    let epoch = unsafe { patter_core_start(r.0, 9) };
    let base_ns = 10_000_000_000u64;
    let mut sample = 0u64;

    // Simulate a fast USB DAC crystal (-350 ms cumulative skew across speech + silence)
    // followed by a slow crystal (+350 ms cumulative skew), all with contiguous sample indices.
    let push_skewed = |start: u64, skew_ns: i64, pcm: &[f32]| -> bool {
        let nominal = base_ns + start * 62_500;
        let ns = if skew_ns >= 0 {
            nominal + skew_ns as u64
        } else {
            nominal - (-skew_ns) as u64
        };
        unsafe { patter_core_push(r.0, 9, epoch, start, ns, pcm.as_ptr(), pcm.len()) }
    };

    // Utterance 1 while drift crosses -250 ms mid-speech: must NOT cut mid-word or reject!
    assert!(push_skewed(sample, 0, &[0.0; 3200]));
    sample += 3200;
    assert!(push_skewed(sample, -120_000_000, &[0.25; 8000]));
    sample += 8000;
    assert!(push_skewed(sample, -260_000_000, &[0.25; 8000]));
    sample += 8000;
    assert!(push_skewed(sample, -300_000_000, &[0.0; 6400]));
    sample += 6400;

    let first_ptr = unsafe { patter_core_next(r.0) };
    assert!(!first_ptr.is_null());
    let first_end_ns = unsafe {
        let seg = &*first_ptr;
        assert_eq!(seg.end_ns - seg.start_ns, seg.count as u64 * 62_500);
        let voiced = std::slice::from_raw_parts(seg.samples, seg.count)
            .iter()
            .filter(|&&v| v == 0.25)
            .count();
        assert_eq!(voiced, 16_000);
        let end_ns = seg.end_ns;
        patter_segment_free(first_ptr);
        end_ns
    };

    // Silence re-anchors the clock cleanly (preserving pre-roll) even at -350 ms skew.
    assert!(push_skewed(sample, -350_000_000, &[0.0; 3200]));
    sample += 3200;
    assert!(push_skewed(sample, -360_000_000, &[0.4; 6400]));
    sample += 6400;
    assert!(push_skewed(sample, -370_000_000, &[0.0; 6400]));
    sample += 6400;

    let second_ptr = unsafe { patter_core_next(r.0) };
    assert!(!second_ptr.is_null());
    let second_end_ns = unsafe {
        let seg = &*second_ptr;
        assert!(seg.start_ns >= first_end_ns);
        assert_eq!(seg.end_ns - seg.start_ns, seg.count as u64 * 62_500);
        let end_ns = seg.end_ns;
        patter_segment_free(second_ptr);
        end_ns
    };

    // Now drift in the positive direction (+300 ms relative to nominal).
    assert!(push_skewed(sample, 300_000_000, &[0.0; 3200]));
    sample += 3200;
    assert!(push_skewed(sample, 320_000_000, &[0.3; 6400]));
    sample += 6400;
    assert!(push_skewed(sample, 340_000_000, &[0.0; 6400]));

    let third_ptr = unsafe { patter_core_next(r.0) };
    assert!(!third_ptr.is_null());
    unsafe {
        let seg = &*third_ptr;
        assert!(seg.start_ns >= second_end_ns);
        assert_eq!(seg.end_ns - seg.start_ns, seg.count as u64 * 62_500);
        patter_segment_free(third_ptr);
    }

    let stats = r.stats(9, epoch);
    assert_eq!(stats.discontinuities, 0);
    assert_eq!(stats.missing_samples, 0);
}

#[test]
fn sample_gap_with_minor_negative_clock_skew_recovers_and_corrupt_clock_or_unaligned_stats_fails() {
    let r = Replay::new();
    let epoch = unsafe { patter_core_start(r.0, 12) };
    let base_ns = 5_000_000_000u64;

    unsafe {
        assert!(patter_core_push(
            r.0,
            12,
            epoch,
            0,
            base_ns,
            [0.3f32; 3200].as_ptr(),
            3200
        ));
        // Dropped 800 samples while hardware clock was 30 ms fast relative to old expected_ns:
        let expected_at_3200 = base_ns + 3200 * 62_500;
        assert!(patter_core_push(
            r.0,
            12,
            epoch,
            4000,
            expected_at_3200 - 30_000_000,
            [0.5f32; 3200].as_ptr(),
            3200
        ));
        // Corrupt backwards jump (> 2 s backwards) is rejected:
        assert!(!patter_core_push(
            r.0,
            12,
            epoch,
            7200,
            base_ns - 3_000_000_000,
            [0.5f32; 320].as_ptr(),
            320
        ));
        assert!(patter_core_flush(r.0, 12, epoch));

        let seg_a = patter_core_next(r.0);
        let seg_b = patter_core_next(r.0);
        assert!(!seg_a.is_null() && !seg_b.is_null());
        assert!((*seg_b).start_ns >= (*seg_a).end_ns);
        patter_segment_free(seg_a);
        patter_segment_free(seg_b);

        // Unaligned stats pointer must fail safely instead of UB.
        let mut raw = [0u8; std::mem::size_of::<PatterSourceStats>() + 8];
        let unaligned = raw.as_mut_ptr().add(1).cast::<PatterSourceStats>();
        assert!(!patter_core_stats(r.0, 12, epoch, unaligned));
    }

    let stats = r.stats(12, epoch);
    assert_eq!(stats.discontinuities, 1);
    assert_eq!(stats.missing_samples, 800);
}
