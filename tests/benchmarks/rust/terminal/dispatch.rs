use core::hint::black_box;
use core::str;
use core::time::Duration;
use std::io;
use std::os::fd::AsFd as _;
use std::path::Path;
use std::process::Stdio;

use criterion::{Criterion, Throughput};
use nix::errno::Errno;
use nix::fcntl::{FcntlArg, OFlag, fcntl};
use nix::poll::{PollFd, PollFlags, PollTimeout, poll};
use nix::pty::{Winsize, openpty};
use nix::unistd::{read, write};
use rasm_bench::{assert_digest, digest, must};
use tokio::process::Command;
use tokio::runtime::Builder;
use tokio::time::{Instant, timeout};

// --- [CONSTANTS] -----------------------------------------------------------------------

const EVENTS: usize = 100_000;
const LIMIT: Duration = Duration::from_secs(60);
const READY: &[u8] = b"dispatch-ready";
const RESULT: &[u8] = b"dispatch-result=";
const TRANSCRIPT_LIMIT: usize = 4 * 1024 * 1024;

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn dispatched(directory: &Path, input: &[u8]) -> io::Result<u64> {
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
    let master = terminal.master;
    _ = fcntl(&master, FcntlArg::F_SETFL(OFlag::O_NONBLOCK))?;
    let deadline = Instant::now() + LIMIT;
    let (mut ready, mut sent, mut transcript) = (false, 0, Vec::new());
    let actual = loop {
        let remain = deadline.saturating_duration_since(Instant::now());
        if remain.is_zero() {
            return Err(io::Error::new(io::ErrorKind::TimedOut, format!("TUI dispatch timed out after writing {sent} input bytes")));
        }
        let mut events = PollFlags::POLLIN;
        if ready && sent < input.len() {
            events |= PollFlags::POLLOUT;
        }
        let mut descriptors = [PollFd::new(master.as_fd(), events)];
        match poll(&mut descriptors, PollTimeout::try_from(remain).map_err(io::Error::other)?) {
            Err(Errno::EINTR) => continue,
            result => {
                _ = result?;
            }
        }
        let flags = descriptors[0].revents().ok_or_else(|| io::Error::other("PTY polling returned invalid flags"))?;
        if flags.contains(PollFlags::POLLIN) {
            let previous_len = transcript.len();
            let mut chunk = [0; 4096];
            match read(&master, &mut chunk) {
                Ok(0) => return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "PTY closed before dispatch result")),
                Ok(count) => transcript.extend_from_slice(&chunk[..count]),
                Err(Errno::EAGAIN | Errno::EINTR) => {}
                Err(error) => return Err(error.into()),
            }
            if transcript.len() > TRANSCRIPT_LIMIT {
                return Err(io::Error::other("TUI dispatch transcript exceeded its bounded buffer"));
            }
            let tail = &transcript[previous_len.saturating_sub(RESULT.len() + 16)..];
            ready |= tail.windows(READY.len()).any(|window| window == READY);
            if let Some(start) = tail.windows(RESULT.len()).position(|window| window == RESULT)
                && let Some(encoded) = tail.get(start + RESULT.len()..start + RESULT.len() + 16)
            {
                break u64::from_str_radix(str::from_utf8(encoded).map_err(io::Error::other)?, 16).map_err(io::Error::other)?;
            }
        }
        if flags.contains(PollFlags::POLLOUT) && sent < input.len() {
            match write(&master, &input[sent..]) {
                Ok(count) => sent += count,
                Err(Errno::EAGAIN | Errno::EINTR) => {}
                Err(error) => return Err(error.into()),
            }
        }
        if flags.intersects(PollFlags::POLLERR | PollFlags::POLLNVAL) || (flags.contains(PollFlags::POLLHUP) && !flags.contains(PollFlags::POLLIN)) {
            return Err(io::Error::other("PTY reported failure before dispatch result"));
        }
    };
    let status = timeout(deadline.saturating_duration_since(Instant::now()), child.wait()).await.map_err(io::Error::other)??;
    (status.success() && sent == input.len()).then_some(actual).ok_or_else(|| io::Error::other(format!("TUI fixture exited with {status} after writing {sent} input bytes")))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn bench(criterion: &mut Criterion) {
    let runtime = must(Builder::new_current_thread().enable_all().build());
    let directory = must(tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")));
    let actions = [1, 2, 3, 4, 5, 6, 7, 255];
    let mut input = "abAé梁م\x1b[Zx".as_bytes().repeat(EVENTS / actions.len());
    input.push(b'q');
    let expected = digest(&actions.repeat(EVENTS / actions.len()));
    let measure = || runtime.block_on(dispatched(directory.path(), black_box(&input)));
    must(assert_digest(expected, must(measure())));
    let mut group = criterion.benchmark_group("session-dispatch");
    group.throughput(Throughput::Elements(EVENTS as u64)).sample_size(10);
    group.bench_function("100k-events", |bencher| bencher.iter(|| black_box(must(measure()))));
    group.finish();
}
