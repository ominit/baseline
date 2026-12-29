use std::hint::black_box;
use std::task::{Context, Poll, Waker};
use std::thread;
use std::time::Duration;

use baseline_perf::{section, section_async};

#[inline(never)]
fn spin(rounds: u64) {
    assert_ne!(
        (0..rounds).fold(1u64, |sum, value| black_box(sum.wrapping_mul(31) ^ value)),
        0
    );
}

#[test]
fn steady() {
    assert!(!cfg!(debug_assertions));
    spin(20_000_000);
}

#[inline(never)]
fn introduced_work() {
    for i in 0..black_box(40_000_000u64) {
        black_box(i.wrapping_mul(103));
    }
}

#[inline(never)]
fn parent() {
    spin(20_000_000);
    black_box(1);
}

#[test]
fn workload() {
    section(|| {
        parent();
        if NEW {
            introduced_work();
        }
    });
}

#[test]
fn changing() {
    const BYTES: usize = if NEW { 10_000_000 } else { 40_000_000 };
    spin(if NEW { 20_000_000 } else { 60_000_000 });
    assert_eq!(
        black_box(vec![1u8; BYTES])
            .iter()
            .map(|byte| u64::from(*byte))
            .sum::<u64>(),
        BYTES as u64
    );
}

#[test]
fn setup() {
    if NEW {
        thread::sleep(Duration::from_millis(60));
        black_box(vec![1u8; 20_000_000]);
    }
    let mut cx = Context::from_waker(Waker::noop());
    let mut first = true;
    let work = std::future::poll_fn(|cx| {
        if std::mem::take(&mut first) {
            cx.waker().wake_by_ref();
            return Poll::Pending;
        }
        thread::sleep(Duration::from_millis(15));
        Poll::Ready(42)
    });
    let mut measured = std::pin::pin!(section_async(work));
    assert!(measured.as_mut().poll(&mut cx).is_pending());
    assert_eq!(measured.as_mut().poll(&mut cx), Poll::Ready(42));
}

#[test]
#[ignore]
fn nested() {
    section(|| section(|| spin(1)));
}

#[test]
#[ignore]
fn cancelled() {
    let mut measured = std::pin::pin!(section_async(std::future::pending::<()>()));
    let mut cx = Context::from_waker(Waker::noop());
    assert!(measured.as_mut().poll(&mut cx).is_pending());
}

#[test]
#[ignore]
#[should_panic(expected = "inside section")]
fn panicked() {
    section(|| panic!("inside section"));
}

#[test]
fn workers() {
    let work = || thread::spawn(|| spin(12_000_000)).join().unwrap();
    section(work);
    if NEW {
        section(work);
    }
}

#[test]
fn one_side() {
    let work = || thread::sleep(Duration::from_millis(10));
    if NEW {
        thread::sleep(Duration::from_millis(50));
        section(work);
    } else {
        work();
    }
}

#[test]
#[ignore]
fn ignored() {
    panic!();
}
