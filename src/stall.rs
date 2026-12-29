//! Notices a restore that has stopped making progress, for a DMTCP job's
//! supervisor and a CRIU job's warden.
use std::fs;
use std::time::{Duration, Instant};

/// How long a restore may make no progress. In all, one of a large image on
/// a throttled worker can take hours.
const PATIENCE: Duration = Duration::from_secs(300);

pub struct Stall {
    patience: Duration,
    progress: Option<u64>,
    idle: Duration,
    checked: Instant,
}

impl Stall {
    pub fn new() -> Self {
        // Tests shorten the wait.
        let patience = std::env::var("COMPUTE_RESTORE_PATIENCE").ok();
        let patience = patience.and_then(|seconds| seconds.parse().ok());
        Self {
            patience: patience.map_or(PATIENCE, Duration::from_secs),
            progress: None,
            idle: Duration::ZERO,
            checked: Instant::now(),
        }
    }

    /// Whether the restore has stopped for too long. PROGRESS returns a
    /// number that changes while the restore goes on, or None if that cannot
    /// be told. It is asked at most once a second.
    pub fn stuck(&mut self, progress: impl FnOnce() -> Option<u64>) -> bool {
        self.checked.elapsed() >= Duration::from_secs(1) && self.stalls(progress(), Instant::now())
    }

    // Pauses stop this process too, so a long gap between two checks counts
    // as a short one.
    fn stalls(&mut self, progress: Option<u64>, now: Instant) -> bool {
        let gap = now.duration_since(self.checked).min(Duration::from_secs(2));
        self.checked = now;
        if progress.is_none() || progress != self.progress {
            self.progress = progress;
            self.idle = Duration::ZERO;
        } else {
            self.idle += gap;
        }
        self.idle >= self.patience
    }
}

/// A number that grows as PID reads, unless it has gone or hides it. The
/// kernel counts files and pipes in rchar only once a call returns, and CRIU
/// loads up to 2 GiB in one, which can take a slow disk minutes. read_bytes
/// counts what the call has asked of the disk so far.
pub fn bytes_read(pid: u32) -> Option<u64> {
    let io = fs::read_to_string(format!("/proc/{pid}/io")).ok()?;
    let count = |name| -> Option<u64> {
        io.lines()
            .find_map(|line| line.strip_prefix(name)?.parse().ok())
    };
    Some(count("rchar: ")? + count("read_bytes: ")?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_restore_that_does_nothing_for_long_is_stuck() {
        let start = Instant::now();
        let mut stall = Stall {
            patience: Duration::from_secs(5),
            progress: None,
            idle: Duration::ZERO,
            checked: start,
        };
        let mut second = 0;
        let mut after = |seconds: u64, progress| {
            second += seconds;
            stall.stalls(progress, start + Duration::from_secs(second))
        };
        // While it cannot be measured, and while it reads, however slowly.
        for _ in 0..10 {
            assert!(!after(1, None));
        }
        for read in 1..10 {
            assert!(!after(1, Some(read)));
            assert!(!after(4, Some(read)));
        }
        // A pause stops the watcher and the restore together.
        assert!(!after(3600, Some(9)));
        assert!(after(1, Some(9)));
    }

    #[test]
    fn a_process_reads_its_input() {
        let before = bytes_read(std::process::id()).unwrap();
        fs::read("/proc/self/stat").unwrap();
        assert!(bytes_read(std::process::id()).unwrap() > before);
        assert_eq!(bytes_read(0), None);
    }
}
