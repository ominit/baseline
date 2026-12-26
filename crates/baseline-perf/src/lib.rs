use std::env::var_os;
use std::fs::File;
use std::io::{BufRead, BufReader, Write};

const PROTOCOL: u32 = 1;

pub fn section<T>(work: impl FnOnce() -> T) -> T {
    let control = var_os("BASELINE_PERF_CONTROL");
    let ack = var_os("BASELINE_PERF_ACK");
    let version = var_os("BASELINE_PERF_PROTOCOL");
    if control.is_none() && ack.is_none() && version.is_none() {
        return work();
    }

    let runner: u32 = version
        .and_then(|value| value.to_str()?.parse().ok())
        .expect("missing or invalid BASELINE_PERF_PROTOCOL, update the baseline flake");
    if runner != PROTOCOL {
        let update = if runner > PROTOCOL {
            "the baseline-perf crate"
        } else {
            "the baseline flake"
        };
        panic!(
            "baseline-perf uses protocol {PROTOCOL}, the runner uses {runner}. Update {update}."
        );
    }

    let mut control = File::options()
        .write(true)
        .open(control.expect("missing BASELINE_PERF_CONTROL"))
        .expect("cannot open perf control pipe");
    let mut ack = BufReader::new(
        File::open(ack.expect("missing BASELINE_PERF_ACK")).expect("cannot open perf ack pipe"),
    );
    let mut send = |command: &[u8]| {
        control.write_all(command).expect("cannot control perf");
        let mut reply = String::new();
        ack.read_line(&mut reply).expect("cannot read perf reply");
        assert!(
            matches!(reply.as_str(), "ack\n" | "\0ack\n"),
            "unexpected perf reply: {reply:?}"
        );
    };
    send(b"enable\n");
    let result = work();
    send(b"disable\n");
    result
}
