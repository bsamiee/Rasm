use core::{iter, str};
use std::io::{self, PipeReader};
use std::os::fd::{AsFd as _, OwnedFd};
use std::process::{Child, Command};

use itertools::iproduct;
use nix::errno::Errno;
use nix::fcntl::{FcntlArg, OFlag, fcntl};
use nix::poll::{PollFd, PollFlags, poll};
use nix::pty::{OpenptyResult, Winsize, openpty};
use nix::unistd::{read, write};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use strum::{IntoStaticStr, VariantArray};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Bindings {
    #[strum(serialize = "64-bindings")]
    Few,
    #[strum(serialize = "512-bindings")]
    Many,
}

impl Bindings {
    const fn count(self) -> u16 {
        match self {
            Self::Few => 64,
            Self::Many => 512,
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const EVENTS: [u64; 2] = [1_000, 100_000];
const READY: &[u8] = b"keys-ready";
const GLYPHS: u32 = 0x4E00;
const UNBOUND: u16 = u16::MAX - 1;
const REPORT: u8 = b'\r';
const STALL: u16 = 10_000;
const CHUNK: usize = 4096;
const FOLDER: &str = env!("CARGO_TARGET_TMPDIR");
const WINDOW: Winsize = Winsize { ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0 };

// --- [SERVICES] ------------------------------------------------------------------------

struct Peer {
    child: Child,
    master: OwnedFd,
    report: PipeReader,
    keys: Vec<u8>,
    expected: u64,
}

impl Peer {
    fn new(bindings: Bindings, events: u64) -> Self {
        let glyph = |action: u16| must(char::from_u32(GLYPHS + u32::from(action)).ok_or("bound glyph is a CJK ideograph"));
        let mut random = ChaCha8Rng::seed_from_u64(0x6B65_7973_0000_0000 | u64::from(bindings.count()));
        let (typed, actions) = iter::repeat_with(|| {
            if random.random_ratio(1, 8) {
                (char::from(random.random_range(b'a'..=b'z')), UNBOUND)
            } else {
                let action = random.random_range(0..bindings.count());
                (glyph(action), action)
            }
        })
        .take(must(usize::try_from(events)))
        .unzip::<_, _, String, Vec<_>>();
        let OpenptyResult { master, slave } = must(openpty(&WINDOW, None));
        let (report, reported) = must(io::pipe());
        let child = must(
            Command::new(env!("CARGO_BIN_EXE_tui-peer"))
                .args(["--log-target", "stderr", "--log-level", "off", "--sdk-disabled", "true", "--color", "never", "--keys"])
                .arg((0..bindings.count()).map(glyph).collect::<String>())
                .env_clear()
                .envs([("TERM", "xterm-256color"), ("HOME", FOLDER), ("TMPDIR", FOLDER)])
                .current_dir(FOLDER)
                .stdin(must(slave.try_clone()))
                .stdout(slave)
                .stderr(reported)
                .spawn(),
        );
        must(awaited(&master));
        must(fcntl(&master, FcntlArg::F_SETFL(OFlag::O_NONBLOCK)));
        let mut keys = typed.into_bytes();
        keys.push(REPORT);
        Self { child, master, report, keys, expected: digest(actions.iter().map(|action| action.to_le_bytes())) }
    }
}

impl Drop for Peer {
    fn drop(&mut self) { drop(self.child.kill().and_then(|()| self.child.wait())); }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn awaited(master: &OwnedFd) -> io::Result<()> {
    let mut chunk = [0_u8; CHUNK];
    iter::repeat_with(|| {
        read(master, &mut chunk).map_err(io::Error::from).and_then(|count| match chunk.get(..count) {
            Some([]) | None => Err(io::Error::from(io::ErrorKind::UnexpectedEof)),
            Some(bytes) => Ok(bytes.to_vec()),
        })
    })
    .scan(Vec::new(), |transcript, chunked| {
        Some(chunked.map(|bytes| {
            transcript.extend(bytes);
            transcript.array_windows::<{ READY.len() }>().any(|window| window == READY)
        }))
    })
    .find(|seen| !matches!(seen, Ok(false)))
    .map_or_else(|| Err(io::ErrorKind::UnexpectedEof.into()), |seen| seen.and(Ok(())))
}

fn drained(result: nix::Result<usize>) -> io::Result<()> {
    match result {
        Ok(0) | Err(Errno::EIO) => Err(io::ErrorKind::UnexpectedEof.into()),
        Ok(_) | Err(Errno::EAGAIN | Errno::EINTR) => Ok(()),
        Err(errno) => Err(errno.into()),
    }
}

fn accepted(result: nix::Result<usize>) -> io::Result<usize> {
    match result {
        Ok(count) => Ok(count),
        Err(Errno::EAGAIN | Errno::EINTR) => Ok(0),
        Err(errno) => Err(errno.into()),
    }
}

fn pumped(peer: &Peer, sent: &mut usize, report: &mut Vec<u8>, chunk: &mut [u8; CHUNK]) -> io::Result<Option<u64>> {
    let pending = peer.keys.get(*sent..).unwrap_or_default();
    let interest = match pending {
        [] => PollFlags::POLLIN,
        [_, ..] => PollFlags::POLLIN | PollFlags::POLLOUT,
    };
    let mut polled = [PollFd::new(peer.master.as_fd(), interest), PollFd::new(peer.report.as_fd(), PollFlags::POLLIN)];
    let ready = poll(&mut polled, STALL)?;
    let [terminal, reported] = polled.map(|descriptor| descriptor.revents().unwrap_or_else(PollFlags::empty));
    match (ready, terminal.contains(PollFlags::POLLIN), terminal.intersects(PollFlags::POLLHUP | PollFlags::POLLERR | PollFlags::POLLNVAL)) {
        (0, _, _) => Err(io::Error::new(io::ErrorKind::TimedOut, "key session stalled")),
        (_, true, _) => drained(read(&peer.master, chunk)),
        (_, false, true) => Err(io::ErrorKind::BrokenPipe.into()),
        (_, false, false) => Ok(()),
    }?;
    *sent += match (terminal.contains(PollFlags::POLLOUT), pending) {
        (true, [_, ..]) => accepted(write(&peer.master, pending))?,
        (false, _) | (true, []) => 0,
    };
    match reported.contains(PollFlags::POLLIN).then(|| read(&peer.report, chunk)).transpose()? {
        Some(0) => Err(io::ErrorKind::UnexpectedEof.into()),
        Some(count) => {
            report.extend_from_slice(chunk.get(..count).unwrap_or_default());
            match report.as_slice() {
                [.., b'\n'] => str::from_utf8(report.as_slice()).map_err(io::Error::other).and_then(|text| u64::from_str_radix(text.trim_end(), 16).map_err(io::Error::other)).map(Some),
                _ => Ok(None),
            }
        }
        None => Ok(None),
    }
}

fn dispatch(peer: &Peer) -> io::Result<u64> {
    let (mut sent, mut report, mut chunk) = (0, Vec::new(), [0_u8; CHUNK]);
    iter::repeat_with(|| pumped(peer, &mut sent, &mut report, &mut chunk)).find_map(Result::transpose).unwrap_or_else(|| Err(io::ErrorKind::UnexpectedEof.into()))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    iproduct!(Bindings::VARIANTS, EVENTS).map(|(&bindings, events)| {
        Case::new(
            Id::new("tui-keys", bindings.into(), Size::new(events, "events")),
            Throughput::Elements(events),
            move || Peer::new(bindings, events),
            dispatch,
            |peer, dispatched| {
                let resolved = *dispatched.as_ref().or_refuse("key session reports its dispatched actions")?;
                Refused::equal(resolved, peer.expected, "resolved actions in order").map(|()| digest([resolved.to_le_bytes()]))
            },
        )
        .pooled()
    })
}
