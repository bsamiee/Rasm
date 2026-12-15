use core::{iter, str};
use std::io::{self, PipeReader};
use std::os::fd::{AsFd as _, OwnedFd};
use std::process::{Child, Command};

use criterion::Throughput;
use itertools::iproduct;
use nix::errno::Errno;
use nix::fcntl::{FcntlArg, OFlag, fcntl};
use nix::poll::{PollFd, PollFlags, poll};
use nix::pty::{OpenptyResult, Winsize, openpty};
use nix::unistd::{read, write};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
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

const CHUNK: usize = 4096;
const FOLDER: &str = env!("CARGO_TARGET_TMPDIR");

// --- [SERVICES] ------------------------------------------------------------------------

struct Peer {
    child: Child,
    master: OwnedFd,
    report: PipeReader,
    keys: Vec<u8>,
    expected: u64,
}

impl Drop for Peer {
    fn drop(&mut self) { drop(self.child.kill().and_then(|()| self.child.wait())); }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    iproduct!(Bindings::VARIANTS, [1_000, 100_000]).map(|(&bindings, events)| {
        Case::new(
            Id::new("tui-keys", bindings.into(), Size::new(events, "events")),
            Throughput::Elements(events),
            move || {
                const READY: &[u8] = b"keys-ready";

                let glyph = |action: u16| must(char::from_u32(0x4E00 + u32::from(action)).ok_or("bound glyph is a CJK ideograph"));
                let mut random = ChaCha8Rng::seed_from_u64(0x6B65_7973_0000_0000 | u64::from(bindings.count()));
                let (typed, actions) = iter::repeat_with(|| {
                    if random.random_ratio(1, 8) {
                        (char::from(random.random_range(b'a'..=b'z')), u16::MAX - 1)
                    } else {
                        let action = random.random_range(0..bindings.count());
                        (glyph(action), action)
                    }
                })
                .take(must(usize::try_from(events)))
                .unzip::<_, _, String, Vec<_>>();
                let OpenptyResult { master, slave } = must(openpty(&Winsize { ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0 }, None));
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
                let mut chunk = [0_u8; CHUNK];
                let mut transcript = Vec::new();
                must(
                    iter::from_fn(|| match read(&master, &mut chunk) {
                        Ok(0) => None,
                        Ok(count) => {
                            transcript.extend_from_slice(&chunk[..count]);
                            Some(Ok(transcript.array_windows::<{ READY.len() }>().any(|window| window == READY)))
                        }
                        Err(error) => Some(Err(io::Error::from(error))),
                    })
                    .find(|seen| !matches!(seen, Ok(false)))
                    .unwrap_or_else(|| Err(io::ErrorKind::UnexpectedEof.into())),
                );
                must(fcntl(&master, FcntlArg::F_SETFL(OFlag::O_NONBLOCK)));
                let mut keys = typed.into_bytes();
                keys.push(b'\r');
                Peer { child, master, report, keys, expected: digest(actions.iter().map(|action| action.to_le_bytes())) }
            },
            |peer| {
                let mut chunk = [0_u8; CHUNK];
                iter::repeat(())
                    .scan((0, Vec::new()), |(sent, report), ()| {
                        let pending = peer.keys.get(*sent..).unwrap_or_default();
                        let interest = match pending {
                            [] => PollFlags::POLLIN,
                            [_, ..] => PollFlags::POLLIN | PollFlags::POLLOUT,
                        };
                        let mut polled = [PollFd::new(peer.master.as_fd(), interest), PollFd::new(peer.report.as_fd(), PollFlags::POLLIN)];
                        let ready = poll(&mut polled, 10_000_u16);
                        Some(ready.map_err(io::Error::from).and_then(|ready| {
                            let [terminal, reported] = polled.map(|descriptor| descriptor.revents().unwrap_or_else(PollFlags::empty));
                            match (ready, terminal.contains(PollFlags::POLLIN), terminal.intersects(PollFlags::POLLHUP | PollFlags::POLLERR | PollFlags::POLLNVAL)) {
                                (0, ..) => Err(io::Error::new(io::ErrorKind::TimedOut, "key session stalled")),
                                (_, true, _) => match read(&peer.master, &mut chunk) {
                                    Ok(0) | Err(Errno::EIO) => Err(io::ErrorKind::UnexpectedEof.into()),
                                    Ok(_) | Err(Errno::EAGAIN | Errno::EINTR) => Ok(()),
                                    Err(errno) => Err(errno.into()),
                                },
                                (_, false, true) => Err(io::ErrorKind::BrokenPipe.into()),
                                (_, false, false) => Ok(()),
                            }?;
                            *sent += match (terminal.contains(PollFlags::POLLOUT), pending) {
                                (true, [_, ..]) => match write(&peer.master, pending) {
                                    Ok(count) => Ok(count),
                                    Err(Errno::EAGAIN | Errno::EINTR) => Ok(0),
                                    Err(errno) => Err(io::Error::from(errno)),
                                }?,
                                (false, _) | (true, []) => 0,
                            };
                            match reported.contains(PollFlags::POLLIN).then(|| read(&peer.report, &mut chunk)).transpose()? {
                                Some(0) => Err(io::ErrorKind::UnexpectedEof.into()),
                                Some(count) => {
                                    report.extend_from_slice(chunk.get(..count).unwrap_or_default());
                                    report
                                        .ends_with(b"\n")
                                        .then(|| {
                                            let text = str::from_utf8(report).map_err(io::Error::other)?;
                                            u64::from_str_radix(text.trim_end(), 16).map_err(io::Error::other)
                                        })
                                        .transpose()
                                }
                                None => Ok(None),
                            }
                        }))
                    })
                    .find_map(Result::transpose)
                    .unwrap_or_else(|| Err(io::ErrorKind::UnexpectedEof.into()))
            },
            |peer, dispatched| {
                let resolved = *dispatched.as_ref().or_refuse("key session reports its dispatched actions")?;
                Refused::equal(resolved, peer.expected, "resolved actions in order").map(|()| digest([resolved.to_le_bytes()]))
            },
        )
        .pooled()
    })
}
