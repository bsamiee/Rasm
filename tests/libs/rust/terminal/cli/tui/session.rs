use core::iter;
use core::num::NonZero;
use core::time::Duration;
use std::fs::File;
use std::io::{self, Read as _, Write as _};
use std::os::fd::{AsFd as _, OwnedFd};
use std::path::Path;
use std::process::{Output, Stdio};

use futures::{TryStreamExt as _, stream};
use nix::fcntl::{FcntlArg, OFlag, fcntl};
use nix::poll::{PollFd, PollFlags, PollTimeout, poll};
use nix::pty::{Winsize, openpty};
use nix::sys::termios::{LocalFlags, SetArg, Termios, tcgetattr, tcsetattr};
use rstest::rstest;
use serde_json::Value;
use tempfile::TempDir;
use tokio::io::Interest;
use tokio::io::unix::AsyncFd;
use tokio::process::{Child, Command};
use tokio::time::timeout;
use vt100::{Parser, Screen};

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIMIT: Duration = Duration::from_secs(8);
const ROWS: NonZero<u16> = NonZero::new(48).unwrap();

// --- [SERVICES] ------------------------------------------------------------------------

struct Pty {
    child: Child,
    master: AsyncFd<File>,
    slave: OwnedFd,
    cooked: Termios,
    parser: Parser,
    transcript: Vec<u8>,
    _directory: TempDir,
}

impl Pty {
    #[expect(unsafe_code, reason = "the registered File owns the PTY master for the lifetime of AsyncFd")]
    fn started(columns: u16, args: &[&str]) -> io::Result<Self> {
        let terminal = openpty(&Winsize { ws_row: ROWS.get(), ws_col: columns, ws_xpixel: 0, ws_ypixel: 0 }, None)?;
        fcntl(&terminal.master, FcntlArg::F_SETFL(OFlag::O_NONBLOCK))?;
        let master = unsafe { AsyncFd::register(File::from(terminal.master)) }?;
        let mut cooked = tcgetattr(&terminal.slave)?;
        cooked.local_flags.insert(LocalFlags::ECHO | LocalFlags::ICANON);
        tcsetattr(&terminal.slave, SetArg::TCSANOW, &cooked)?;
        let directory = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR"))?;
        let child = fixture(directory.path()).args(args).stdin(Stdio::from(terminal.slave.try_clone()?)).stdout(Stdio::from(terminal.slave.try_clone()?)).stderr(Stdio::piped()).spawn()?;
        Ok(Self { child, master, slave: terminal.slave, cooked, parser: Parser::new(ROWS, NonZero::try_from(columns).map_err(io::Error::other)?, 0), transcript: Vec::new(), _directory: directory })
    }

    async fn awaited(&mut self, description: &str, reached: impl Fn(&Screen) -> bool) -> io::Result<()> {
        let stalled = |kind, screen: &Screen| io::Error::new(kind, format!("waiting for {description}; screen:\n{}", screen.contents()));
        let mut buffer = [0; 4096];
        let reached = &reached;
        let initial = (!reached(self.parser.screen())).then_some((&mut *self, &mut buffer[..]));
        let read = stream::try_unfold(initial, async |pending| match pending {
            None => Ok(None),
            Some((pty, bytes)) => {
                let size = pty.master.async_io(Interest::READABLE, |mut master| master.read(bytes)).await?;
                (size != 0).ok_or_else(|| stalled(io::ErrorKind::UnexpectedEof, pty.parser.screen()))?;
                pty.transcript.extend_from_slice(&bytes[..size]);
                pty.parser.process(&bytes[..size]);
                Ok(Some(((), (!reached(pty.parser.screen())).then_some((pty, bytes)))))
            }
        });
        timeout(LIMIT, read.try_collect::<()>()).await.map_err(|_| stalled(io::ErrorKind::TimedOut, self.parser.screen()))?
    }

    async fn ready(&mut self) -> io::Result<()> {
        self.awaited("first complete frame", |screen| {
            screen.alternate_screen() && {
                let contents = screen.contents();
                contents.contains("fixture:ready") && contents.contains("F2 logs")
            }
        })
        .await?;
        let raw = tcgetattr(&self.slave)?;
        assert_eq!(raw.local_flags.intersection(LocalFlags::ECHO | LocalFlags::ICANON), LocalFlags::empty());
        let stderr = self.child.stderr.as_ref().ok_or_else(|| io::Error::other("fixture stderr not piped"))?;
        let mut descriptors = [PollFd::new(stderr.as_fd(), PollFlags::POLLIN)];
        assert_eq!(poll(&mut descriptors, PollTimeout::ZERO)?, 0, "held telemetry must not reach stderr while alternate screen is active");
        Ok(())
    }

    async fn send(&mut self, input: &[u8], description: &str, reached: impl Fn(&Screen) -> bool) -> io::Result<()> {
        let writes = stream::try_unfold(input, async |rest| match rest {
            [] => Ok::<_, io::Error>(None),
            _ => {
                let sent = self.master.async_io(Interest::WRITABLE, |mut master| master.write(rest)).await?;
                (sent != 0).ok_or(io::ErrorKind::WriteZero)?;
                Ok(Some(((), &rest[sent..])))
            }
        });
        timeout(LIMIT, writes.try_collect::<()>()).await.map_err(io::Error::other)??;
        self.awaited(description, reached).await
    }

    async fn finished(mut self, input: &[u8]) -> io::Result<Output> {
        self.send(input, "alternate screen release", |screen| !screen.alternate_screen()).await?;
        let output = timeout(LIMIT, self.child.wait_with_output()).await.map_err(io::Error::other)??;
        assert_eq!(tcgetattr(&self.slave)?, self.cooked, "terminal must regain its original cooked attributes");
        let transcript = String::from_utf8_lossy(&self.transcript);
        assert_eq!(
            ["\x1b[?1049h", "\x1b[?2004h", "\x1b[?1004h", "\x1b[?1000h", "\x1b[?1000l", "\x1b[?1004l", "\x1b[?2004l", "\x1b[?1049l"].map(|sequence| transcript.matches(sequence).count()),
            [1; 8],
            "alternate screen, paste, focus and mouse modes must be entered and left once"
        );
        assert!(!self.parser.screen().hide_cursor(), "terminal cursor must be restored");
        Ok(output)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn fixture(directory: &Path) -> Command {
    let mut command = rasm_testing::isolated(env!("CARGO_BIN_EXE_tui-fixture"), directory);
    command.env("TERM", "xterm-256color").args(["--log-target", "stderr", "--sdk-disabled", "true", "--color", "never"]);
    command
}

fn bodies(output: &Output) -> io::Result<Vec<String>> {
    String::from_utf8_lossy(&output.stderr)
        .lines()
        .filter(|line| line.starts_with('{'))
        .map(|line| {
            let value = serde_json::from_str::<Value>(line)?;
            let body = value["body"].as_str().ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "missing log body"))?;
            Ok(match value["attributes"]["history"].as_u64() {
                Some(index) => format!("{body}-{index:03}"),
                None => body.to_owned(),
            })
        })
        .collect()
}

#[tokio::test]
async fn detached_stdout_refuses_to_enter_terminal() -> io::Result<()> {
    let directory = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR"))?;
    let output = timeout(LIMIT, fixture(directory.path()).output()).await.map_err(io::Error::other)??;
    assert_eq!(output.status.code(), Some(64));
    assert_eq!(output.stdout, Vec::<u8>::new());
    Ok(())
}

#[rstest]
#[case::wide(100, 47, vec!["m mark  p fail  q stop  Control+c quit  Control+z suspend  F1 keys  F2 logs"])]
#[case::narrow(45, 46, vec!["m mark  p fail  q stop  Control+c quit", "Control+z suspend  F1 keys  F2 logs"])]
#[tokio::test]
async fn footer_coalesces_hints_without_losing_actions(#[case] columns: u16, #[case] body: u16, #[case] footer: Vec<&str>) -> io::Result<()> {
    let mut pty = Pty::started(columns, &[])?;
    pty.ready().await?;
    let rows = pty.parser.screen().rows(0, columns).collect::<Vec<_>>();
    assert_eq!(rows.first().map(String::as_str), Some(format!("fixture:ready | level:info | body:{body}").as_str()));
    assert_eq!(rows[usize::from(body)..], footer);
    let output = pty.finished(b"\x03").await?;
    assert_eq!(output.status.code(), Some(0));
    assert_eq!(bodies(&output)?, ["held-session-record"]);
    Ok(())
}

#[tokio::test]
async fn builtin_panes_toggle_and_log_actions_only_apply_in_logs() -> io::Result<()> {
    let mut pty = Pty::started(160, &[])?;
    pty.ready().await?;
    pty.send(b"\x1b[1;2A", "Shift+Up forwarded with no pane", |screen| screen.contents().contains("fixture:unbound-up | level:info")).await?;

    pty.send(b"\x1bOP", "key pane and key table", |screen| {
        let contents = screen.contents();
        contents.contains("┌keys") && contents.contains("verbose") && contents.contains("newest")
    })
    .await?;
    pty.send(b"\x1b[1;2B", "Shift+Down forwarded in keys pane", |screen| screen.contents().contains("fixture:unbound-down | level:info")).await?;

    pty.send(b"\x1bOQ", "log pane", |screen| {
        let contents = screen.contents();
        contents.contains("┌logs") && contents.contains("held-session-record") && !contents.contains("┌keys")
    })
    .await?;
    pty.send(b"\x1b[1;2A", "verbose level and active log shortcuts", |screen| {
        let contents = screen.contents();
        contents.contains("fixture:unbound-down | level:debug") && contents.contains("Shift+Up verbose")
    })
    .await?;
    pty.send(b"m", "new diagnostic rendered and program action", |screen| {
        let contents = screen.contents();
        contents.contains("fixture:marked | level:debug") && contents.contains("debug-session-record")
    })
    .await?;
    pty.send(b"\x1b[1;2B", "quiet level", |screen| screen.contents().contains("fixture:marked | level:info")).await?;

    pty.send(b"\x1bOQ", "same pane toggles closed", |screen| {
        let contents = screen.contents();
        contents.contains("fixture:marked | level:info | body:47") && !contents.contains("┌logs") && !contents.contains("Shift+Up verbose")
    })
    .await?;
    pty.send(b"\x1b[5;2~", "Shift+PageUp forwarded after closing logs", |screen| screen.contents().contains("fixture:unbound-older | level:info")).await?;
    pty.send(b"\x1b[6;2~", "Shift+PageDown forwarded after closing logs", |screen| screen.contents().contains("fixture:unbound-newer | level:info")).await?;
    pty.send(b"\x1b[1;2F", "Shift+End forwarded after closing logs", |screen| screen.contents().contains("fixture:unbound-newest | level:info")).await?;
    let output = pty.finished(b"\x03").await?;
    assert_eq!(output.status.code(), Some(0));
    assert_eq!(bodies(&output)?, ["held-session-record", "debug-session-record"]);
    Ok(())
}

#[tokio::test]
async fn program_overrides_shadow_default_quit_and_keys_actions() -> io::Result<()> {
    let mut pty = Pty::started(100, &["--override-bindings"])?;
    pty.ready().await?;
    let footer = pty.parser.screen().contents();
    assert!(footer.contains("Control+c override-quit"), "override must be listed in the footer: {footer}");
    assert!(!footer.contains("Control+c quit"), "shadowed builtin must not be listed: {footer}");
    pty.send(b"\x03", "program Ctrl+C override", |screen| screen.contents().contains("fixture:overrode-quit")).await?;
    pty.send(b"\x1bOP", "program F1 override", |screen| {
        let contents = screen.contents();
        contents.contains("fixture:overrode-help") && !contents.contains("┌keys")
    })
    .await?;
    let output = pty.finished(b"q").await?;
    assert_eq!(output.status.code(), Some(0));
    assert_eq!(bodies(&output)?, ["held-session-record"]);
    Ok(())
}

#[tokio::test]
async fn update_panic_restores_terminal_and_flushes_held_telemetry_once() -> io::Result<()> {
    let mut pty = Pty::started(100, &[])?;
    pty.ready().await?;
    let output = pty.finished(b"p").await?;
    assert_eq!(output.status.code(), Some(101));
    assert_eq!(bodies(&output)?.iter().filter(|&body| body == "held-session-record").count(), 1);
    assert!(String::from_utf8_lossy(&output.stderr).contains("fixture deliberate panic"), "panic must originate in Program::update");
    Ok(())
}

#[tokio::test]
async fn log_paging_moves_into_history_then_returns_to_newest() -> io::Result<()> {
    let history_bounds = |screen: &Screen| -> Option<(u16, u16)> {
        let records = screen.contents();
        records
            .split_whitespace()
            .map_windows(|words| match words {
                ["history:", digits] => Some(*digits),
                _ => None,
            })
            .flatten()
            .flat_map(str::parse::<u16>)
            .map(|index| (index, index))
            .reduce(|(low, high), (index, _)| (low.min(index), high.max(index)))
    };
    let mut pty = Pty::started(160, &["--history-count", "40"])?;
    pty.ready().await?;
    pty.send(b"\x1bOQ", "latest records initially visible", |screen| {
        let contents = screen.contents();
        contents.contains("history: 39") && contents.contains("held-session-record")
    })
    .await?;
    let newest = history_bounds(pty.parser.screen()).ok_or_else(|| io::Error::other("expected seeded history on screen"))?;
    let is_older = |screen: &Screen| history_bounds(screen).is_some_and(|(first, last)| first < newest.0 && last < newest.1) && !screen.contents().contains("held-session-record");
    pty.send(b"\x1b[5;2~", "older page", is_older).await?;
    let older = history_bounds(pty.parser.screen()).ok_or_else(|| io::Error::other("expected older history on screen"))?;
    pty.send(b"\x1b[6;2~", "newer page", |screen| history_bounds(screen).is_some_and(|(first, last)| first > older.0 && last > older.1)).await?;
    pty.send(b"\x1b[5;2~", "older page again", is_older).await?;
    pty.send(b"\x1b[1;2F", "newest page restored", |screen| screen.contents().contains("held-session-record")).await?;
    assert_eq!(pty.finished(b"q").await?.status.code(), Some(0));
    Ok(())
}

#[tokio::test]
async fn history_retains_the_most_recent_records_in_order() -> io::Result<()> {
    let mut pty = Pty::started(100, &["--history-count", "300"])?;
    pty.ready().await?;
    let output = pty.finished(b"q").await?;
    assert_eq!(output.status.code(), Some(0));
    let expected = (45..300).map(|index| format!("history-{index:03}")).chain(iter::once("held-session-record".to_owned())).collect::<Vec<_>>();
    assert_eq!(bodies(&output)?, expected);
    Ok(())
}
