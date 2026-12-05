use std::{
    collections::{HashMap, VecDeque},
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
pub struct Jobs {
    pub active: HashMap<Key, Job>,
    recent: HashMap<String, VecDeque<(String, Instant)>>,
}
impl Jobs {
    fn prune(&mut self, now: Instant) {
        self.recent.retain(|_, entries| {
            while entries.front().is_some_and(|(_, until)| *until <= now) {
                entries.pop_front();
            }
            !entries.is_empty()
        });
    }
    fn admit(&mut self, key: &Key, now: Instant) -> Result<(), Rejected> {
        self.prune(now);
        let recent = self.recent.get(&key.0);
        if self.active.contains_key(key)
            || recent.is_some_and(|entries| entries.iter().any(|(id, _)| id == &key.1))
        {
            return Err(Rejected::Duplicate);
        }
        let active = self
            .active
            .keys()
            .filter(|(owner, _)| owner == &key.0)
            .count();
        if active + recent.map_or(0, VecDeque::len) >= PER_DEVICE {
            return Err(Rejected::Full);
        }
        Ok(())
    }
    pub fn start(&mut self, key: Key, job: Job) -> Result<(), Rejected> {
        self.admit(&key, Instant::now())?;
        self.active.insert(key, job);
        Ok(())
    }
    fn retire(&mut self, (owner, id): Key, now: Instant) {
        self.recent
            .entry(owner)
            .or_default()
            .push_back((id, now + RETENTION));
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
