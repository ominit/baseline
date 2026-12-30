use std::env::var_os;
use std::fs::File;
use std::io::{self, BufReader, Read, Write};
use std::sync::atomic::{AtomicBool, Ordering};

const PROTOCOL: u32 = 1;
static ACTIVE: AtomicBool = AtomicBool::new(false);

pub fn section<T>(work: impl FnOnce() -> T) -> T {
    let _section = start();
    work()
}

pub async fn section_async<F: Future>(work: F) -> F::Output {
    let _section = start();
    work.await
}

struct Active;

impl Drop for Active {
    fn drop(&mut self) {
        ACTIVE.store(false, Ordering::Release);
    }
}

struct Section {
    _active: Active,
    control: File,
    ack: BufReader<File>,
}

fn send(control: &mut File, ack: &mut BufReader<File>, command: &[u8]) -> io::Result<()> {
    control.write_all(command)?;
    let mut reply = [0; 5];
    let mut len = 0;
    for byte in ack.bytes().take(reply.len()) {
        let byte = byte?;
        reply[len] = byte;
        len += 1;
        if byte == b'\n' {
            break;
        }
    }
    match &reply[..len] {
        b"ack\n" | b"\0ack\n" => Ok(()),
        bytes => Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "unexpected perf reply: {:?}",
                String::from_utf8_lossy(bytes)
            ),
        )),
    }
}

impl Drop for Section {
    fn drop(&mut self) {
        if let Err(error) = send(&mut self.control, &mut self.ack, b"disable\n")
            && !std::thread::panicking()
        {
            panic!("cannot disable perf: {error}");
        }
    }
}

fn start() -> Option<Section> {
    let control = var_os("BASELINE_PERF_CONTROL");
    let ack = var_os("BASELINE_PERF_ACK");
    let version = var_os("BASELINE_PERF_PROTOCOL");
    if control.is_none() && ack.is_none() && version.is_none() {
        return None;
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

    assert!(
        !ACTIVE.swap(true, Ordering::Acquire),
        "baseline-perf sections must not overlap"
    );
    let active = Active;
    let mut control = File::options()
        .write(true)
        .open(control.expect("missing BASELINE_PERF_CONTROL"))
        .expect("cannot open perf control pipe");
    let mut ack = BufReader::new(
        File::open(ack.expect("missing BASELINE_PERF_ACK")).expect("cannot open perf ack pipe"),
    );
    send(&mut control, &mut ack, b"enable\n").expect("cannot enable perf");
    Some(Section {
        _active: active,
        control,
        ack,
    })
}
