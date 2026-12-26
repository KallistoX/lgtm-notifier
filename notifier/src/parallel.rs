use std::{
    sync::{
        Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    thread,
};

/// Gitea never gets more requests than this at the same time.
pub const AT_ONCE: usize = 4;

/// Several at the same time, in the order of the input.
pub fn gather<I: Sync, T: Send>(inputs: &[I], work: impl Fn(&I) -> T + Sync) -> Vec<T> {
    let next = AtomicUsize::new(0);
    let results: Vec<Mutex<Option<T>>> = inputs.iter().map(|_| Mutex::new(None)).collect();
    let run = || {
        while let Some((input, result)) = Some(next.fetch_add(1, Ordering::Relaxed)).and_then(|i| inputs.get(i).zip(results.get(i))) {
            *result.lock().expect("no panic") = Some(work(input));
        }
    };
    thread::scope(|s| {
        // This thread works as well.
        for _ in 1..inputs.len().min(AT_ONCE) {
            s.spawn(run);
        }
        run();
    });
    results.into_iter().map(|r| r.into_inner().expect("no panic").expect("every input had its turn")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn in_order_and_never_too_many() {
        let (running, most) = (AtomicUsize::new(0), AtomicUsize::new(0));
        let inputs: Vec<u64> = (0..20).collect();
        let result = gather(&inputs, |n| {
            most.fetch_max(running.fetch_add(1, Ordering::SeqCst) + 1, Ordering::SeqCst);
            thread::sleep(Duration::from_millis(20 - n));
            running.fetch_sub(1, Ordering::SeqCst);
            n * 2
        });
        assert_eq!(result, (0..20).map(|n| n * 2).collect::<Vec<_>>());
        assert_eq!(most.load(Ordering::SeqCst), AT_ONCE);
        assert_eq!(gather(&[] as &[u8], |_| ()), []);
    }
}
