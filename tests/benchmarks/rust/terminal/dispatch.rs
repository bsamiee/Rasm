use core::hint::black_box;
use core::str;
use core::time::Duration;
use std::io;
use std::os::fd::{AsFd as _, OwnedFd};
use std::path::Path;
use std::process::Stdio;

use criterion::{Criterion, Throughput};
use nix::errno::Errno;
use nix::fcntl::{FcntlArg, OFlag, fcntl};
use nix::poll::{PollFd, PollFlags, poll};
use nix::pty::{Winsize, openpty};
use nix::unistd::{read, write};
use rasm_bench::{assert_digest, must};
use tokio::process::Command;
use tokio::runtime::Builder;
use tokio::task::yield_now;
use tokio::time::timeout;
use xxhash_rust::xxh3::xxh3_64;

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn exchange(master: &OwnedFd, input: &[u8]) -> io::Result<u64> {
    const READY: &[u8] = b"dispatch-ready";
    const RESULT: &[u8] = b"dispatch-result=";
    const TRANSCRIPT_LIMIT: usize = 4 * 1024 * 1024;
    let flags = OFlag::from_bits_truncate(fcntl(master, FcntlArg::F_GETFL)?);
    _ = fcntl(master, FcntlArg::F_SETFL(flags | OFlag::O_NONBLOCK))?;
    let mut transcript = Vec::new();
    let mut remaining = input;
    let mut ready = false;
    let digest = loop {
        yield_now().await;
        let interest = PollFlags::POLLIN
            | match (ready, remaining.is_empty()) {
                (true, false) => PollFlags::POLLOUT,
                _ => PollFlags::empty(),
            };
        let mut readiness = [PollFd::new(master.as_fd(), interest)];
        match poll(&mut readiness, 100_u16) {
            Ok(_) => {}
            Err(Errno::EINTR) => continue,
            Err(error) => return Err(error.into()),
        }
        let events = readiness[0].revents().ok_or_else(|| io::Error::other("PTY polling returned invalid flags"))?;
        if events.contains(PollFlags::POLLIN) {
            let mut chunk = [0; 4096];
            let count = match read(master, &mut chunk) {
                Ok(0) => return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "PTY closed before dispatch result")),
                Ok(count) => count,
                Err(Errno::EAGAIN | Errno::EINTR) => continue,
                Err(error) => return Err(error.into()),
            };
            let tail_start = transcript.len().saturating_sub(RESULT.len() + 16);
            transcript.extend_from_slice(&chunk[..count]);
            if transcript.len() > TRANSCRIPT_LIMIT {
                return Err(io::Error::other("TUI dispatch transcript exceeded its bounded buffer"));
            }
            let tail = &transcript[tail_start..];
            ready |= tail.windows(READY.len()).any(|window| window == READY);
            if let Some(encoded) = tail.windows(RESULT.len()).position(|window| window == RESULT).and_then(|start| tail.get(start + RESULT.len()..start + RESULT.len() + 16)) {
                break u64::from_str_radix(str::from_utf8(encoded).map_err(io::Error::other)?, 16).map_err(io::Error::other)?;
            }
        }
        if events.contains(PollFlags::POLLOUT) {
            match write(master, remaining) {
                Ok(0) => return Err(io::Error::new(io::ErrorKind::WriteZero, "PTY accepted no input")),
                Ok(written) => remaining = &remaining[written..],
                Err(Errno::EAGAIN | Errno::EINTR) => {}
                Err(error) => return Err(error.into()),
            }
        }
        if events.intersects(PollFlags::POLLERR | PollFlags::POLLNVAL) || (events.contains(PollFlags::POLLHUP) && !events.contains(PollFlags::POLLIN)) {
            return Err(io::Error::other("PTY reported failure before dispatch result"));
        }
    };
    remaining.is_empty().then_some(digest).ok_or_else(|| io::Error::other(format!("{} input bytes not sent before dispatch completed", remaining.len())))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn bench(criterion: &mut Criterion) {
    const EVENTS: [(&str, usize); 2] = [("10k-events", 10_000), ("100k-events", 100_000)];
    async fn dispatched(directory: &Path, input: &[u8]) -> io::Result<u64> {
        const LIMIT: Duration = Duration::from_secs(60);
        timeout(LIMIT, async {
            let terminal = openpty(&Winsize { ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0 }, None)?;
            let mut child = Command::new(env!("CARGO_BIN_EXE_terminal-tui-fixture"))
                .env_clear()
                .current_dir(directory)
                .env("HOME", directory)
                .env("TMPDIR", directory)
                .env("TERM", "xterm-256color")
                .args(["--log-target", "stderr", "--log-level", "off", "--sdk-disabled", "true", "--color", "never"])
                .stdin(Stdio::from(terminal.slave.try_clone()?))
                .stdout(Stdio::from(terminal.slave.try_clone()?))
                .stderr(Stdio::inherit())
                .kill_on_drop(true)
                .spawn()?;
            drop(terminal.slave);
            let digest = exchange(&terminal.master, input).await?;
            let status = child.wait().await?;
            status.success().then_some(digest).ok_or_else(|| io::Error::other(format!("TUI fixture exited with {status}")))
        })
        .await
        .map_err(io::Error::other)?
    }
    let runtime = must(Builder::new_current_thread().enable_all().build());
    let directory = must(tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")));
    let actions = [1, 2, 3, 4, 5, 6, 7, 255];
    let mut group = criterion.benchmark_group("session-dispatch");
    group.sample_size(10);
    for (name, count) in EVENTS {
        let mut input = "abAé梁م\x1b[Zx".as_bytes().repeat(count / actions.len());
        input.push(b'q');
        let expected = xxh3_64(&actions.repeat(count / actions.len()));
        let measure = || runtime.block_on(dispatched(directory.path(), black_box(&input)));
        let mut ran = false;
        group.throughput(Throughput::Elements(count as u64));
        group.bench_function(name, |bencher| {
            if !ran {
                must(assert_digest(expected, must(measure())));
                ran = true;
            }
            bencher.iter(|| black_box(must(measure())));
        });
        if ran {
            must(assert_digest(expected, must(measure())));
        }
    }
    group.finish();
}
