use core::{iter, str};
use std::io;
use std::os::fd::OwnedFd;
use std::process::Stdio;

use futures::{TryStreamExt as _, stream};
use itertools::iproduct;
use nix::pty::{OpenptyResult, Winsize, openpty};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_bench_terminal::keys::{DIGITS, READY, UNBOUND};
use rustix::fs::{OFlags, fcntl_getfl, fcntl_setfl};
use rustix::io::{Errno, FdFlags, fcntl_getfd, fcntl_setfd, read, retry_on_intr, write};
use tokio::io::unix::AsyncFd;
use tokio::io::{AsyncReadExt as _, Interest};
use tokio::process::ChildStderr;
use tokio::time::timeout;
use xxhash_rust::xxh3::Xxh3Default;

use super::{Peer, RESPONSE_LIMIT};

// --- [VALUES] --------------------------------------------------------------------------

const CHUNK: usize = 4096;

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn write_pending(terminal: &AsyncFd<OwnedFd>, pending: &[u8]) -> io::Result<usize> {
    terminal.async_io(Interest::WRITABLE, |fd| retry_on_intr(|| write(fd, pending)).map_err(io::Error::from)).await
}

async fn received(terminal: &AsyncFd<OwnedFd>, buffer: &mut [u8]) -> io::Result<usize> {
    terminal
        .async_io(Interest::READABLE, |fd| match retry_on_intr(|| read(fd, &mut *buffer)) {
            Ok(0) | Err(Errno::IO) => Err(io::ErrorKind::UnexpectedEof.into()),
            Ok(bytes) => Ok(bytes),
            Err(error) => Err(error.into()),
        })
        .await
}

// --- [FIXTURES] ------------------------------------------------------------------------

struct Session {
    terminal: AsyncFd<OwnedFd>,
    report: ChildStderr,
    keys: String,
    expected: u64,
    peer: Peer,
}

impl Session {
    fn open(bindings: u16, events: usize) -> io::Result<Self> {
        let glyph = |action: u16| must(char::from_u32(0x4E00 + u32::from(action)).ok_or("bound glyph is a CJK ideograph"));
        let mut random = ChaCha8Rng::seed_from_u64(0x6B65_7973_0000_0000 | u64::from(bindings));
        let mut dispatched = Xxh3Default::new();
        let keys = iter::repeat_with(|| {
            let unbound = random.random_ratio(1, 8).then(|| char::from(random.random_range(b'a'..=b'z')));
            let (key, action) = unbound.map_or_else(
                || {
                    let action = random.random_range(0..bindings);
                    (glyph(action), action)
                },
                |key| (key, UNBOUND),
            );
            dispatched.update(&action.to_le_bytes());
            key
        })
        .take(events)
        .chain(['\r'])
        .collect();

        let OpenptyResult { master, slave } = openpty(&Winsize { ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0 }, None)?;
        [&master, &slave].into_iter().try_for_each(|fd| fcntl_setfd(fd, fcntl_getfd(fd)? | FdFlags::CLOEXEC))?;
        let input = slave.try_clone()?;
        let mut peer = Peer::spawn(env!("CARGO_BIN_EXE_tui-peer"), |command| {
            _ = command.arg("--keys").arg((0..bindings).map(glyph).collect::<String>()).env("TERM", "xterm-256color").stdin(input).stdout(slave).stderr(Stdio::piped());
        })?;
        let report = peer.child.stderr.take().ok_or(io::ErrorKind::BrokenPipe)?;
        fcntl_setfl(&master, fcntl_getfl(&master)? | OFlags::NONBLOCK)?;

        #[expect(unsafe_code, reason = "the owned PTY master keeps the same open descriptor until Tokio deregisters it")]
        let terminal = {
            let _entered = peer.runtime.enter();
            unsafe { AsyncFd::register(master)? }
        };
        peer.runtime.block_on(async { timeout(RESPONSE_LIMIT, ready(&terminal)).await? })?;
        Ok(Self { terminal, report, keys, expected: dispatched.digest(), peer })
    }

    fn exchange(&mut self) -> io::Result<u64> {
        let terminal = &self.terminal;
        let report = &mut self.report;
        let sending = stream::try_unfold(self.keys.as_bytes(), async |pending| match pending {
            [] => Ok(None),
            pending => {
                let sent = write_pending(terminal, pending).await?;
                match sent {
                    0 => Err(io::Error::from(io::ErrorKind::WriteZero)),
                    _ => Ok(Some(((), &pending[sent..]))),
                }
            }
        })
        .try_collect::<()>();

        let completed = async {
            sending.await?;
            let mut wire = [0; DIGITS + 1];
            report.read_exact(&mut wire).await?;
            let text = str::from_utf8(wire.strip_suffix(b"\n").ok_or(io::ErrorKind::InvalidData)?).map_err(io::Error::other)?;
            u64::from_str_radix(text, 16).map_err(io::Error::other)
        };

        let mut scratch = [0; CHUNK];
        let draining = stream::try_unfold(scratch.as_mut_slice(), async |buffer| {
            received(terminal, buffer).await?;
            Ok::<_, io::Error>(Some(((), buffer)))
        })
        .try_collect::<()>();

        let exchange = async {
            tokio::select! {
                biased;
                reported = completed => reported,
                drained = draining => drained.and(Err(io::ErrorKind::UnexpectedEof.into())),
            }
        };
        self.peer.runtime.block_on(async { timeout(RESPONSE_LIMIT, exchange).await? })
    }
}

async fn ready(terminal: &AsyncFd<OwnedFd>) -> io::Result<()> {
    const OVERLAP: usize = READY.len() - 1;
    let mut transcript = [0; CHUNK + OVERLAP];
    stream::try_unfold(transcript.as_mut_slice(), async |buffer| {
        let count = received(terminal, &mut buffer[OVERLAP..]).await?;
        let end = OVERLAP + count;
        let pending = !buffer[..end].array_windows::<{ READY.len() }>().any(|window| window == READY.as_bytes());
        Ok(pending.then(|| {
            buffer.copy_within(count..end, 0);
            ((), buffer)
        }))
    })
    .try_collect::<()>()
    .await
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::stateful(
        iproduct!([(64, "64-bindings"), (512, "512-bindings")], [1_000, 100_000]),
        |((_, regime), events)| Id::new("tui-keys", regime, Size::new(events, "events")),
        |((bindings, _), events)| must(Session::open(bindings, must(usize::try_from(events)))),
        Session::exchange,
        |session, dispatched| {
            let resolved = *dispatched.as_ref().or_refuse("key session reports its dispatched actions")?;
            Refused::equal(resolved, session.expected, "resolved actions in order").map(|()| digest([resolved.to_le_bytes()]))
        },
    )
    .map(Case::pooled)
}
