use std::hint::black_box;
use std::io::{Read, Write};

#[inline(never)]
fn child_work() {
    for _ in 0..10 {
        black_box(vec![42u8; black_box(2048)]);
    }
}

fn main() {
    let mut input = std::io::stdin().lock();
    let mut output = std::io::stdout().lock();
    black_box(vec![1u8; black_box(100_000)]);
    output.write_all(b"\n").unwrap();
    input.read_exact(&mut [0]).unwrap();
    child_work();
    output.write_all(b"\n").unwrap();
    input.read_exact(&mut [0]).unwrap();
}
