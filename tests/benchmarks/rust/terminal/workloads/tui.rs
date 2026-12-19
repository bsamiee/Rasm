use core::cell::Cell;
use core::ops::ControlFlow;
use core::{iter, str};
use std::io::{self, PipeReader};
use std::os::fd::{AsFd as _, OwnedFd};

use itertools::iproduct;
use nix::errno::Errno;
use nix::fcntl::{FcntlArg, OFlag, fcntl};
use nix::poll::{PollFd, PollFlags, poll};
use nix::pty::{OpenptyResult, Winsize, openpty};
use nix::unistd::{read, write};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use xxhash_rust::xxh3::Xxh3Default;

use super::Peer;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CHUNK: usize = 4096;

// --- [SERVICES] ------------------------------------------------------------------------

struct Session {
    _peer: Peer,
    master: OwnedFd,
    report: PipeReader,
    keys: String,
    expected: u64,
}

impl Session {
    fn exchanged(&self) -> io::Result<u64> {
        let (mut chunk, mut report) = ([0_u8; CHUNK], [0_u8; 2 * size_of::<u64>() + 1]);
        let mut polled = [PollFd::new(self.master.as_fd(), PollFlags::POLLIN | PollFlags::POLLOUT), PollFd::new(self.report.as_fd(), PollFlags::POLLIN)];
        let mut exchange = |keys: usize, received: usize, bytes: &mut [u8]| -> io::Result<(usize, usize)> {
            wait(&mut polled)?;
            let [terminal, reported] = polled.each_ref().map(|descriptor| descriptor.revents().unwrap_or_else(PollFlags::empty));
            match terminal.contains(PollFlags::POLLIN).then(|| read(&self.master, &mut chunk)) {
                Some(Ok(0) | Err(Errno::EIO)) => Err(io::Error::from(io::ErrorKind::UnexpectedEof)),
                Some(Ok(_) | Err(Errno::EAGAIN | Errno::EINTR)) => Ok(()),
                Some(Err(errno)) => Err(errno.into()),
                None if terminal.intersects(PollFlags::POLLHUP | PollFlags::POLLERR | PollFlags::POLLNVAL) => Err(io::ErrorKind::BrokenPipe.into()),
                None => Ok(()),
            }?;
            let sent = match terminal.contains(PollFlags::POLLOUT).then(|| write(&self.master, &self.keys.as_bytes()[keys..])) {
                Some(Ok(count)) => {
                    (keys + count == self.keys.len()).then(|| polled[0].set_events(PollFlags::POLLIN));
                    Ok(count)
                }
                Some(Err(Errno::EAGAIN | Errno::EINTR)) | None => Ok(0),
                Some(Err(errno)) => Err(io::Error::from(errno)),
            }?;
            let count = match reported.intersects(PollFlags::POLLIN | PollFlags::POLLHUP).then(|| read(&self.report, &mut bytes[received..])) {
                Some(Ok(0)) => Err(io::Error::from(io::ErrorKind::UnexpectedEof)),
                Some(Ok(count)) => Ok(count),
                Some(Err(Errno::EINTR)) | None => Ok(0),
                Some(Err(errno)) => Err(errno.into()),
            }?;
            Ok((keys + sent, received + count))
        };
        iter::repeat(())
            .try_fold((0, 0), |(keys, received), ()| match exchange(keys, received, &mut report) {
                Ok((_, total)) if total == report.len() => {
                    let result = report
                        .strip_suffix(b"\n")
                        .ok_or(io::Error::from(io::ErrorKind::InvalidData))
                        .and_then(|line| str::from_utf8(line).map_err(io::Error::other))
                        .and_then(|text| u64::from_str_radix(text, 16).map_err(io::Error::other));
                    ControlFlow::Break(result)
                }
                Ok(progress) => ControlFlow::Continue(progress),
                Err(error) => ControlFlow::Break(Err(error)),
            })
            .break_value()
            .unwrap_or_else(|| Err(io::ErrorKind::UnexpectedEof.into()))
    }
}

fn wait(polled: &mut [PollFd<'_>]) -> io::Result<()> {
    iter::repeat_with(|| poll(polled, 10_000_u16))
        .find(|result| !matches!(result, Err(Errno::EINTR)))
        .or_refuse("terminal poll returns")
        .map_err(io::Error::other)?
        .map_err(io::Error::from)
        .and_then(|count| (count > 0).then_some(()).ok_or_else(|| io::Error::new(io::ErrorKind::TimedOut, "key session stalled")))
}

fn ready(master: &OwnedFd) -> io::Result<()> {
    const READY: &[u8] = b"keys-ready";
    let mut transcript = [0_u8; CHUNK + READY.len() - 1];
    let retained = Cell::<usize>::default();
    let mut polled = [PollFd::new(master.as_fd(), PollFlags::POLLIN)];
    iter::repeat_with(|| -> io::Result<Option<()>> {
        wait(&mut polled)?;
        match read(master, &mut transcript[retained.get()..]) {
            Ok(0) => Err(io::ErrorKind::UnexpectedEof.into()),
            Ok(count) => {
                let end = retained.get() + count;
                let seen = transcript[..end].array_windows::<{ READY.len() }>().any(|window| window == READY);
                let tail = end.min(READY.len() - 1);
                transcript.copy_within(end - tail..end, 0);
                retained.set(tail);
                Ok(seen.then_some(()))
            }
            Err(Errno::EINTR) => Ok(None),
            Err(error) => Err(error.into()),
        }
    })
    .find_map(Result::transpose)
    .unwrap_or_else(|| Err(io::ErrorKind::UnexpectedEof.into()))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!([(64, "64-bindings"), (512, "512-bindings")], [1_000, 100_000]),
        |((_, regime), events)| Id::new("tui-keys", regime, Size::new(events, "events")),
        |((bindings, _), events)| {
            let glyph = |action: u16| must(char::from_u32(0x4E00 + u32::from(action)).ok_or("bound glyph is a CJK ideograph"));
            let mut random = ChaCha8Rng::seed_from_u64(0x6B65_7973_0000_0000 | u64::from(bindings));
            let mut dispatched = Xxh3Default::new();
            let keys: String = iter::repeat_with(|| {
                let (key, action) = if random.random_ratio(1, 8) {
                    (char::from(random.random_range(b'a'..=b'z')), u16::MAX - 1)
                } else {
                    let action = random.random_range(0..bindings);
                    (glyph(action), action)
                };
                dispatched.update(&action.to_le_bytes());
                key
            })
            .take(must(usize::try_from(events)))
            .chain(['\r'])
            .collect();
            let OpenptyResult { master, slave } = must(openpty(&Winsize { ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0 }, None));
            let (report, reported) = must(io::pipe());
            let peer = Peer::spawn(env!("CARGO_BIN_EXE_tui-peer"), |command| {
                _ = command.arg("--keys").arg((0..bindings).map(glyph).collect::<String>()).env("TERM", "xterm-256color").stdin(must(slave.try_clone())).stdout(slave).stderr(reported);
            });
            must(ready(&master));
            must(fcntl(&master, FcntlArg::F_SETFL(OFlag::O_NONBLOCK)));
            Session { _peer: peer, master, report, keys, expected: dispatched.digest() }
        },
        Session::exchanged,
        |peer, dispatched| {
            let resolved = *dispatched.as_ref().or_refuse("key session reports its dispatched actions")?;
            Refused::equal(resolved, peer.expected, "resolved actions in order").map(|()| digest([resolved.to_le_bytes()]))
        },
    )
    .map(Case::pooled)
}
