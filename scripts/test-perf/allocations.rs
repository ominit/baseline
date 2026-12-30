use baseline_perf::section;
use std::hint::black_box;
use std::io::{Read, Write};
use std::process::{Command, Stdio};

#[inline(never)]
fn allocate(bytes: usize) {
    black_box(vec![0u8; black_box(bytes)]);
}

#[test]
fn allocation_sections() {
    let mut buf = Vec::<u8>::with_capacity(black_box(64));
    allocate(100_000);
    section(|| {
        allocate(512);
        buf.reserve_exact(black_box(1024));
        black_box(&buf);
    });
    allocate(200_000);
    section(|| allocate(512));
}

#[test]
fn allocation_whole() {
    allocate(900_001);
}

#[inline(never)]
fn aligned() {
    #[repr(align(4096))]
    struct Aligned([u8; 4096]);
    let bytes = black_box(Box::new(Aligned([1; 4096])));
    black_box(bytes.0[0]);
}

#[test]
fn allocation_async() {
    let mut work = std::pin::pin!(baseline_perf::section_async(async {
        aligned();
        std::future::pending::<()>().await;
    }));
    let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
    assert!(std::future::Future::poll(work.as_mut(), &mut cx).is_pending());
}

#[test]
fn allocation_empty() {
    allocate(100_000);
    section(|| black_box(()));
}

#[test]
fn allocation_child() {
    let mut child = Command::new(env!("CARGO_BIN_EXE_alloc-child"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let input = child.stdin.as_mut().unwrap();
    let output = child.stdout.as_mut().unwrap();
    output.read_exact(&mut [0]).unwrap();
    section(|| {
        input.write_all(b"x").unwrap();
        output.read_exact(&mut [0]).unwrap();
    });
    child.kill().unwrap();
    child.wait().unwrap();
}

#[test]
fn allocation_workers() {
    section(|| {
        let threads = (0..4)
            .map(|_| {
                std::thread::spawn(|| {
                    for _ in 0..100 {
                        allocate(1024);
                    }
                })
            })
            .collect::<Vec<_>>();
        for t in threads {
            t.join().unwrap();
        }
    });
}
