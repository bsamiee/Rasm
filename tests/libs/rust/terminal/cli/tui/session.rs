use core::iter;
use core::num::NonZero;
use core::time::Duration;
use std::borrow::Cow;
use std::io;
use std::os::fd::{AsFd as _, OwnedFd};
use std::path::Path;
use std::process::Stdio;

use futures::future::join;
use futures::{TryStreamExt as _, stream};
use nix::errno::Errno;
use nix::fcntl::{FcntlArg, OFlag, fcntl};
use nix::poll::{PollFd, PollFlags, PollTimeout, poll};
use nix::pty::{Winsize, openpty};
use nix::sys::termios::{LocalFlags, SetArg, Termios, tcgetattr, tcsetattr};
use nix::unistd::{read, write};
use rasm_testing::fixtures::decoded;
use rasm_testing::process::isolated;
use rstest::rstest;
use serde::Deserialize;
use tempfile::TempDir;
use tokio::io::unix::AsyncFd;
use tokio::io::{AsyncReadExt as _, Interest};
use tokio::process::{Child, Command};
use tokio::time::timeout;
use vt100::{Parser, Screen};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn records(stderr: &[u8]) -> io::Result<Vec<(Cow<'_, str>, Option<u64>)>> {
    #[derive(Deserialize)]
    struct Log<'text> {
        #[serde(borrow)]
        body: Cow<'text, str>,
        attributes: Option<Attributes>,
    }

    #[derive(Deserialize)]
    struct Attributes {
        history: Option<u64>,
    }

    stderr
        .split(|&byte| byte == b'\n')
        .filter(|line| line.starts_with(b"{"))
        .map(|line| {
            let Log { body, attributes } = decoded(line).map_err(io::Error::other)?;
            Ok((body, attributes.and_then(|attributes| attributes.history)))
        })
        .collect()
}

// --- [FIXTURES] ------------------------------------------------------------------------

const LIMIT: Duration = Duration::from_secs(8);
const ROWS: NonZero<u16> = NonZero::new(48).unwrap();

struct Pty {
    child: Child,

    master: AsyncFd<OwnedFd>,
    slave: OwnedFd,
    cooked: Termios,

    parser: Parser,
    transcript: Vec<u8>,
    buffer: [u8; 4096],

    _directory: TempDir,
}

impl Pty {
    #[expect(unsafe_code, reason = "the registered descriptor owns the PTY master for the lifetime of AsyncFd")]
    async fn started(columns: u16, args: &[&str]) -> io::Result<Self> {
        let columns = NonZero::try_from(columns).map_err(io::Error::other)?;
        let terminal = openpty(&Winsize { ws_row: ROWS.get(), ws_col: columns.get(), ws_xpixel: 0, ws_ypixel: 0 }, None)?;
        fcntl(&terminal.master, FcntlArg::F_SETFL(OFlag::O_NONBLOCK))?;
        let master = unsafe { AsyncFd::register(terminal.master) }?;
        let mut cooked = tcgetattr(&terminal.slave)?;
        cooked.local_flags.insert(LocalFlags::ECHO | LocalFlags::ICANON);
        tcsetattr(&terminal.slave, SetArg::TCSANOW, &cooked)?;

        let directory = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR"))?;
        let child = fixture(directory.path())?.args(args).stdin(terminal.slave.try_clone()?).stdout(terminal.slave.try_clone()?).stderr(Stdio::piped()).spawn()?;
        let parser = Parser::new(ROWS, columns, 0);
        let mut pty = Self { child, master, slave: terminal.slave, cooked, parser, transcript: Vec::new(), buffer: [0; 4096], _directory: directory };

        pty.awaited("first complete frame", |screen| {
            screen.alternate_screen() && {
                let contents = screen.contents();
                contents.contains("fixture:ready") && contents.contains("F2 logs")
            }
        })
        .await?;
        let raw = tcgetattr(&pty.slave)?;
        assert_eq!(raw.local_flags.intersection(LocalFlags::ECHO | LocalFlags::ICANON), LocalFlags::empty());
        let stderr = pty.child.stderr.as_ref().ok_or_else(|| io::Error::other("fixture stderr not piped"))?;
        let mut descriptors = [PollFd::new(stderr.as_fd(), PollFlags::POLLIN)];
        assert_eq!(poll(&mut descriptors, PollTimeout::ZERO)?, 0, "held telemetry must not reach stderr while alternate screen is active");
        Ok(pty)
    }

    async fn send(&mut self, input: &[u8], description: &str, reached: impl Fn(&Screen) -> bool) -> io::Result<()> {
        let writes = stream::try_unfold(input, async |rest| match rest {
            [] => Ok::<_, io::Error>(None),
            _ => {
                let sent = self.master.async_io(Interest::WRITABLE, |master| write(master, rest).map_err(io::Error::from)).await?;
                (sent != 0).ok_or(io::ErrorKind::WriteZero)?;
                Ok(Some(((), &rest[sent..])))
            }
        });
        timeout(LIMIT, writes.try_collect::<()>()).await.map_err(io::Error::other)??;
        self.awaited(description, reached).await
    }

    async fn text(&mut self, input: &[u8], description: &str, visible: &[&str], absent: &[&str]) -> io::Result<()> {
        self.send(input, description, |screen| {
            let text = screen.contents();
            visible.iter().all(|&part| text.contains(part)) && absent.iter().all(|&part| !text.contains(part))
        })
        .await
    }

    async fn awaited(&mut self, description: &str, reached: impl Fn(&Screen) -> bool) -> io::Result<()> {
        let stalled = |kind, screen: &Screen| io::Error::new(kind, format!("waiting for {description}; screen:\n{}", screen.contents()));
        let reads = stream::try_unfold(&mut *self, async |pty| match pty.parser.screen() {
            screen if reached(screen) => Ok(None),
            _ => {
                let size = pty.master.async_io(Interest::READABLE, |master| read(master, &mut pty.buffer).map_err(io::Error::from)).await?;
                (size != 0).ok_or_else(|| stalled(io::ErrorKind::UnexpectedEof, pty.parser.screen()))?;
                pty.record(size);
                Ok(Some(((), pty)))
            }
        });
        timeout(LIMIT, reads.try_collect::<()>()).await.map_err(|_| stalled(io::ErrorKind::TimedOut, self.parser.screen()))?
    }

    fn record(&mut self, size: usize) {
        self.parser.process(&self.buffer[..size]);
        self.transcript.extend_from_slice(&self.buffer[..size]);
    }

    async fn finished(mut self, input: &[u8], code: i32) -> io::Result<Vec<u8>> {
        self.send(input, "alternate screen release", |screen| !screen.alternate_screen()).await?;

        let mut stderr = self.child.stderr.take().ok_or(io::ErrorKind::BrokenPipe)?;
        let mut logs = Vec::new();
        let (exit, drained) = timeout(LIMIT, join(self.child.wait(), stderr.read_to_end(&mut logs))).await.map_err(io::Error::other)?;
        let status = exit?;
        drained?;

        iter::from_fn(|| match read(self.master.get_ref(), &mut self.buffer) {
            Ok(0) | Err(Errno::EAGAIN) => None,
            Ok(size) => {
                self.record(size);
                Some(Ok(()))
            }
            Err(error) => Some(Err(error)),
        })
        .collect::<Result<(), _>>()?;

        let mut regained = nix::libc::termios::from(tcgetattr(&self.slave)?);
        regained.c_lflag &= !nix::libc::PENDIN;
        assert_eq!(regained, self.cooked.clone().into(), "terminal must regain its original cooked attributes, beside the pending input macOS marks on its own");
        let transcript = String::from_utf8_lossy(&self.transcript);
        assert_eq!(
            ["\x1b[?1049h", "\x1b[?2004h", "\x1b[?1004h", "\x1b[?1000h", "\x1b[?1000l", "\x1b[?1004l", "\x1b[?2004l", "\x1b[?1049l"].map(|sequence| transcript.matches(sequence).count()),
            [1; 8],
            "alternate screen, paste, focus and mouse modes must be entered and left once"
        );
        assert!(!self.parser.screen().hide_cursor(), "terminal cursor must be restored");
        assert_eq!(status.code(), Some(code), "{}", String::from_utf8_lossy(&logs));
        Ok(logs)
    }
}

fn fixture(directory: &Path) -> io::Result<Command> {
    let mut command = isolated(env!("CARGO_BIN_EXE_tui-fixture"), directory)?;
    command.env("TERM", "xterm-256color").args(["--log-target", "stderr", "--sdk-disabled", "true", "--color", "never"]);
    Ok(command)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [LIFECYCLE]

#[tokio::test]
async fn detached_stdout_refuses_to_enter_terminal() -> io::Result<()> {
    let directory = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR"))?;
    let output = timeout(LIMIT, fixture(directory.path())?.output()).await.map_err(io::Error::other)??;
    assert_eq!(output.status.code(), Some(64));
    assert_eq!(output.stdout, Vec::<u8>::new());
    Ok(())
}

#[tokio::test]
async fn update_panic_restores_terminal_and_flushes_held_telemetry_once() -> io::Result<()> {
    let output = Pty::started(100, &[]).await?.finished(b"p", 101).await?;
    assert_eq!(records(&output)?.iter().filter(|(body, index)| body == "held-session-record" && index.is_none()).count(), 1);
    assert!(String::from_utf8_lossy(&output).contains("fixture deliberate panic"), "panic must originate in Program::update");
    Ok(())
}

// --- [BINDINGS]

#[rstest]
#[case::wide(100, &["m mark  p fail  q stop  Control+c quit  Control+z suspend  F1 keys  F2 logs"])]
#[case::narrow(45, &["m mark  p fail  q stop  Control+c quit", "Control+z suspend  F1 keys  F2 logs"])]
#[tokio::test]
async fn footer_coalesces_hints_without_losing_actions(#[case] columns: u16, #[case] footer: &[&str]) -> io::Result<()> {
    let pty = Pty::started(columns, &[]).await?;
    let rows = pty.parser.screen().rows(0, columns).collect::<Vec<_>>();
    let body = usize::from(ROWS.get()) - footer.len();
    assert_eq!(rows.first().map(String::as_str), Some(format!("fixture:ready | level:info | body:{body}").as_str()));
    assert_eq!(&rows[body..], footer);
    let output = pty.finished(b"\x03", 0).await?;
    assert_eq!(records(&output)?, [(Cow::Borrowed("held-session-record"), None)]);
    Ok(())
}

#[tokio::test]
async fn builtin_panes_toggle_and_log_actions_only_apply_in_logs() -> io::Result<()> {
    let mut pty = Pty::started(160, &[]).await?;
    let steps: &[(&[u8], &str, &[&str], &[&str])] = &[
        (b"\x1b[1;2A", "Shift+Up forwarded with no pane", &["fixture:unbound-up | level:info"], &[]),
        (b"\x1bOP", "key pane and key table", &["┌keys", "verbose", "newest"], &[]),
        (b"\x1b[1;2B", "Shift+Down forwarded in keys pane", &["fixture:unbound-down | level:info"], &[]),
        (b"\x1bOQ", "log pane", &["┌logs", "held-session-record"], &["┌keys"]),
        (b"\x1b[1;2A", "verbose level and active log shortcuts", &["fixture:unbound-down | level:debug", "Shift+Up verbose"], &[]),
        (b"m", "new diagnostic rendered and program action", &["fixture:marked | level:debug", "debug-session-record"], &[]),
        (b"\x1b[1;2B", "quiet level", &["fixture:marked | level:info"], &[]),
        (b"\x1bOQ", "same pane toggles closed", &["fixture:marked | level:info | body:47"], &["┌logs", "Shift+Up verbose"]),
        (b"\x1b[5;2~", "Shift+PageUp forwarded after closing logs", &["fixture:unbound-older | level:info"], &[]),
        (b"\x1b[6;2~", "Shift+PageDown forwarded after closing logs", &["fixture:unbound-newer | level:info"], &[]),
        (b"\x1b[1;2F", "Shift+End forwarded after closing logs", &["fixture:unbound-newest | level:info"], &[]),
    ];
    stream::iter(steps.iter().copied().map(Ok))
        .try_fold(&mut pty, async |terminal, (input, description, visible, absent)| {
            terminal.text(input, description, visible, absent).await?;
            Ok::<_, io::Error>(terminal)
        })
        .await?;
    let output = pty.finished(b"\x03", 0).await?;
    assert_eq!(records(&output)?, [(Cow::Borrowed("held-session-record"), None), (Cow::Borrowed("debug-session-record"), None)]);
    Ok(())
}

#[tokio::test]
async fn program_overrides_shadow_default_quit_and_keys_actions() -> io::Result<()> {
    let mut pty = Pty::started(100, &["--override-bindings"]).await?;
    let footer = pty.parser.screen().contents();
    assert!(footer.contains("Control+c override-quit"), "override must be listed in the footer: {footer}");
    assert!(!footer.contains("Control+c quit"), "shadowed builtin must not be listed: {footer}");
    pty.text(b"\x03", "program Ctrl+C override", &["fixture:overrode-quit"], &[]).await?;
    pty.text(b"\x1bOP", "program F1 override", &["fixture:overrode-help"], &["┌keys"]).await?;
    let output = pty.finished(b"q", 0).await?;
    assert_eq!(records(&output)?, [(Cow::Borrowed("held-session-record"), None)]);
    Ok(())
}

// --- [HISTORY]

#[tokio::test]
async fn history_retains_the_most_recent_records_in_order() -> io::Result<()> {
    let count = 300;
    let capacity = 256;
    let output = Pty::started(100, &["--history-count", &count.to_string()]).await?.finished(b"q", 0).await?;
    let expected = (count + 1 - capacity..count).map(|index| (Cow::Borrowed("history"), Some(index))).chain(iter::once((Cow::Borrowed("held-session-record"), None))).collect::<Vec<_>>();
    assert_eq!(records(&output)?, expected);
    Ok(())
}

#[tokio::test]
async fn log_paging_moves_into_history_then_returns_to_newest() -> io::Result<()> {
    let history_bounds = |text: &str| -> Option<(u16, u16)> {
        text.split_whitespace()
            .map_windows(|words| match words {
                ["history:", digits] => Some(*digits),
                _ => None,
            })
            .flatten()
            .flat_map(str::parse::<u16>)
            .map(|index| (index, index))
            .reduce(|(low, high), (index, _)| (low.min(index), high.max(index)))
    };
    let mut pty = Pty::started(160, &["--history-count", "40"]).await?;
    pty.text(b"\x1bOQ", "latest records initially visible", &["history: 39", "held-session-record"], &[]).await?;
    let newest = history_bounds(&pty.parser.screen().contents()).ok_or_else(|| io::Error::other("expected seeded history on screen"))?;
    let is_older = |screen: &Screen| {
        let text = screen.contents();
        history_bounds(&text).is_some_and(|(first, last)| first < newest.0 && last < newest.1) && !text.contains("held-session-record")
    };
    pty.send(b"\x1b[5;2~", "older page", is_older).await?;
    let older = history_bounds(&pty.parser.screen().contents()).ok_or_else(|| io::Error::other("expected older history on screen"))?;
    pty.send(b"\x1b[6;2~", "newer page", |screen| history_bounds(&screen.contents()).is_some_and(|(first, last)| first > older.0 && last > older.1)).await?;
    pty.send(b"\x1b[5;2~", "older page again", is_older).await?;
    pty.text(b"\x1b[1;2F", "newest page restored", &["held-session-record"], &[]).await?;
    pty.finished(b"q", 0).await?;
    Ok(())
}
