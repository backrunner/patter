use std::{
    collections::{HashMap, HashSet, VecDeque},
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

pub type Key = (String, String);
pub struct Job {
    pub cancellation: CancellationToken,
    pub audio: bool,
}
#[derive(Debug, PartialEq)]
pub enum Rejected {
    Duplicate,
    Full,
}

// The client's resource timeout is 118 seconds. Leave room for a late body or
// a cancelled exchange that was already buffered by a network intermediary.
const RETENTION: Duration = Duration::from_secs(180);
const PER_DEVICE: usize = 4096;

#[derive(Default)]
struct RecentWindow {
    order: VecDeque<(String, Instant)>,
    ids: HashSet<String>,
}

impl RecentWindow {
    fn prune(&mut self, now: Instant) {
        while self.order.front().is_some_and(|(_, until)| *until <= now) {
            if let Some((id, _)) = self.order.pop_front() {
                self.ids.remove(&id);
            }
        }
    }
    fn insert(&mut self, id: String, until: Instant) {
        if self.ids.insert(id.clone()) {
            self.order.push_back((id, until));
        }
    }
    fn len(&self) -> usize {
        self.ids.len()
    }
    fn is_empty(&self) -> bool {
        self.ids.is_empty()
    }
}

#[derive(Default)]
pub struct Jobs {
    pub active: HashMap<Key, Job>,
    active_per_device: HashMap<String, usize>,
    recent: HashMap<String, RecentWindow>,
}
impl Jobs {
    fn prune(&mut self, now: Instant) {
        self.recent.retain(|_, window| {
            window.prune(now);
            !window.is_empty()
        });
    }
    fn admit(&mut self, key: &Key, now: Instant) -> Result<(), Rejected> {
        self.prune(now);
        let recent = self.recent.get(&key.0);
        if self.active.contains_key(key) || recent.is_some_and(|w| w.ids.contains(&key.1)) {
            return Err(Rejected::Duplicate);
        }
        let active = self.active_per_device.get(&key.0).copied().unwrap_or(0);
        if active + recent.map_or(0, RecentWindow::len) >= PER_DEVICE {
            return Err(Rejected::Full);
        }
        Ok(())
    }
    pub fn start(&mut self, key: Key, job: Job) -> Result<(), Rejected> {
        self.admit(&key, Instant::now())?;
        *self.active_per_device.entry(key.0.clone()).or_insert(0) += 1;
        self.active.insert(key, job);
        Ok(())
    }
    fn retire(&mut self, (owner, id): Key, now: Instant) {
        self.recent
            .entry(owner)
            .or_default()
            .insert(id, now + RETENTION);
    }
    pub fn cancel(&mut self, key: Key) -> Result<(), Rejected> {
        if let Some(job) = self.active.get(&key) {
            job.cancellation.cancel();
            return Ok(());
        }
        let now = Instant::now();
        match self.admit(&key, now) {
            Ok(()) => self.retire(key, now),
            Err(Rejected::Duplicate) => (), // Repeated cancellation is idempotent.
            Err(error) => return Err(error),
        }
        Ok(())
    }
    pub fn finish(&mut self, key: Key) {
        if self.active.remove(&key).is_some() {
            if let Some(count) = self.active_per_device.get_mut(&key.0) {
                *count = count.saturating_sub(1);
                if *count == 0 {
                    self.active_per_device.remove(&key.0);
                }
            }
            self.retire(key, Instant::now());
        }
    }
    pub fn expire(&mut self) {
        self.prune(Instant::now());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn job() -> Job {
        Job {
            cancellation: CancellationToken::new(),
            audio: true,
        }
    }
    fn key(owner: &str, id: &str) -> Key {
        (owner.into(), id.into())
    }

    #[test]
    fn cancellation_before_body_and_replayed_completion_are_scoped_to_device() {
        let mut jobs = Jobs::default();
        let original = key("device-one", "same");
        jobs.cancel(original.clone()).unwrap();
        jobs.cancel(original.clone()).unwrap();
        assert_eq!(jobs.start(original, job()), Err(Rejected::Duplicate));
        let other = key("device-two", "same");
        jobs.start(other.clone(), job()).unwrap();
        assert_eq!(jobs.start(other.clone(), job()), Err(Rejected::Duplicate));
        jobs.finish(other.clone());
        assert_eq!(jobs.start(other, job()), Err(Rejected::Duplicate));
    }

    #[test]
    fn full_window_does_not_evict_recent_ids_or_block_a_second_device() {
        let mut jobs = Jobs::default();
        let now = Instant::now();
        for i in 0..PER_DEVICE {
            jobs.retire(key("one", &i.to_string()), now);
        }
        assert_eq!(jobs.start(key("one", "new"), job()), Err(Rejected::Full));
        assert_eq!(jobs.start(key("one", "0"), job()), Err(Rejected::Duplicate));
        jobs.start(key("two", "new"), job()).unwrap();
        jobs.prune(now + RETENTION);
        jobs.start(key("one", "new"), job()).unwrap();
    }
}
