use core::iter;
use core::num::NonZero;
use core::time::Duration;
use std::fs::File;
use std::io::{self, Read as _, Write as _};
use std::os::fd::{AsFd as _, OwnedFd};
use std::process::{Output, Stdio};

use nix::poll::{PollFd, PollFlags, PollTimeout, poll};
use nix::pty::{Winsize, openpty};
use nix::sys::termios::{LocalFlags, SetArg, Termios, tcgetattr, tcsetattr};
use rstest::rstest;
use serde_json::Value;
use tokio::process::{Child, Command};
use tokio::time::{Instant, timeout};
use vt100::{Parser, Screen};

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIMIT: Duration = Duration::from_secs(8);
const ROWS: NonZero<u16> = NonZero::new(48).unwrap();

// --- [SERVICES] ------------------------------------------------------------------------

struct Pty {
    child: Child,
    master: File,
    slave: OwnedFd,
    cooked: Termios,
    parser: Parser,
    transcript: Vec<u8>,
}

impl Pty {
    fn started(columns: u16, args: &[&str]) -> io::Result<Self> {
        let terminal = openpty(&Winsize { ws_row: ROWS.get(), ws_col: columns, ws_xpixel: 0, ws_ypixel: 0 }, None)?;
        let mut cooked = tcgetattr(&terminal.slave)?;
        cooked.local_flags.insert(LocalFlags::ECHO | LocalFlags::ICANON);
        tcsetattr(&terminal.slave, SetArg::TCSANOW, &cooked)?;
        let child = fixture().args(args).stdin(Stdio::from(terminal.slave.try_clone()?)).stdout(Stdio::from(terminal.slave.try_clone()?)).stderr(Stdio::piped()).spawn()?;
        Ok(Self {
            child,
            master: File::from(terminal.master),
            slave: terminal.slave,
            cooked,
            parser: Parser::new(ROWS, NonZero::try_from(columns).map_err(io::Error::other)?, 0),
            transcript: Vec::new(),
        })
    }

    fn screen(&self) -> String { self.parser.screen().contents() }

    fn awaited(&mut self, description: &str, reached: impl Fn(&Screen) -> bool) -> io::Result<()> {
        let deadline = Instant::now() + LIMIT;
        let stalled = |kind, screen: String| io::Error::new(kind, format!("waiting for {description}; screen:\n{screen}"));
        iter::from_fn(|| {
            (!reached(self.parser.screen())).then(|| -> io::Result<()> {
                let wait = deadline.saturating_duration_since(Instant::now());
                (!wait.is_zero()).ok_or_else(|| stalled(io::ErrorKind::TimedOut, self.screen()))?;
                let mut descriptors = [PollFd::new(self.master.as_fd(), PollFlags::POLLIN)];
                if poll(&mut descriptors, PollTimeout::try_from(wait).map_err(io::Error::other)?)? == 0 {
                    Ok(())
                } else {
                    let mut bytes = [0; 4096];
                    match self.master.read(&mut bytes)? {
                        0 => Err(stalled(io::ErrorKind::UnexpectedEof, self.screen())),
                        size => {
                            self.transcript.extend_from_slice(&bytes[..size]);
                            self.parser.process(&bytes[..size]);
                            Ok(())
                        }
                    }
                }
            })
        })
        .collect()
    }

    fn ready(&mut self) -> io::Result<()> {
        self.awaited("first complete frame", |screen| screen.alternate_screen() && screen.contents().contains("fixture:ready") && screen.contents().contains("F2 logs"))?;
        let raw = tcgetattr(&self.slave)?;
        assert_eq!(raw.local_flags.intersection(LocalFlags::ECHO | LocalFlags::ICANON), LocalFlags::empty());
        let stderr = self.child.stderr.as_ref().ok_or_else(|| io::Error::other("fixture stderr not piped"))?;
        let mut descriptors = [PollFd::new(stderr.as_fd(), PollFlags::POLLIN)];
        assert_eq!(poll(&mut descriptors, PollTimeout::ZERO)?, 0, "held telemetry must not reach stderr while alternate screen is active");
        Ok(())
    }

    fn send(&mut self, input: &[u8]) -> io::Result<()> { self.master.write_all(input) }

    async fn finished(mut self) -> io::Result<Output> {
        self.awaited("alternate screen release", |screen| !screen.alternate_screen())?;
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

fn fixture() -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_tui-fixture"));
    command.env_clear().env("TERM", "xterm-256color").args(["--log-target", "stderr", "--sdk-disabled", "true", "--color", "never"]).kill_on_drop(true);
    command
}

fn bodies(output: &Output) -> io::Result<Vec<String>> {
    String::from_utf8_lossy(&output.stderr)
        .lines()
        .filter(|line| line.starts_with('{'))
        .map(|line| {
            let mut decoder = serde_json::Deserializer::from_str(line);
            let value: Value = serde_path_to_error::deserialize(&mut decoder).map_err(io::Error::other)?;
            decoder.end()?;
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
    let output = timeout(LIMIT, fixture().output()).await.map_err(io::Error::other)??;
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
    pty.ready()?;
    let rows = pty.parser.screen().rows(0, columns).collect::<Vec<_>>();
    assert_eq!(rows.first().map(String::as_str), Some(format!("fixture:ready | level:info | body:{body}").as_str()));
    assert_eq!(rows[usize::from(body)..], footer);
    pty.send(b"\x03")?;
    let output = pty.finished().await?;
    assert_eq!(output.status.code(), Some(0));
    assert_eq!(bodies(&output)?, ["held-session-record"]);
    Ok(())
}

#[tokio::test]
async fn builtin_panes_toggle_and_log_actions_only_apply_in_logs() -> io::Result<()> {
    let mut pty = Pty::started(160, &[])?;
    pty.ready()?;
    pty.send(b"\x1b[1;2A")?;
    pty.awaited("Shift+Up forwarded with no pane", |screen| screen.contents().contains("fixture:unbound-up | level:info"))?;

    pty.send(b"\x1bOP")?;
    pty.awaited("key pane and key table", |screen| {
        let contents = screen.contents();
        contents.contains("┌keys") && contents.contains("verbose") && contents.contains("newest")
    })?;
    pty.send(b"\x1b[1;2B")?;
    pty.awaited("Shift+Down forwarded in keys pane", |screen| screen.contents().contains("fixture:unbound-down | level:info"))?;

    pty.send(b"\x1bOQ")?;
    pty.awaited("log pane", |screen| {
        let contents = screen.contents();
        contents.contains("┌logs") && contents.contains("held-session-record") && !contents.contains("┌keys")
    })?;
    pty.send(b"\x1b[1;2A")?;
    pty.awaited("verbose level and active log shortcuts", |screen| {
        let contents = screen.contents();
        contents.contains("fixture:unbound-down | level:debug") && contents.contains("Shift+Up verbose")
    })?;
    pty.send(b"m")?;
    pty.awaited("new diagnostic rendered and program action", |screen| {
        let contents = screen.contents();
        contents.contains("fixture:marked | level:debug") && contents.contains("debug-session-record")
    })?;
    pty.send(b"\x1b[1;2B")?;
    pty.awaited("quiet level", |screen| screen.contents().contains("fixture:marked | level:info"))?;

    pty.send(b"\x1bOQ")?;
    pty.awaited("same pane toggles closed", |screen| {
        let contents = screen.contents();
        contents.contains("fixture:marked | level:info | body:47") && !contents.contains("┌logs") && !contents.contains("Shift+Up verbose")
    })?;
    pty.send(b"\x1b[5;2~")?;
    pty.awaited("Shift+PageUp forwarded after closing logs", |screen| screen.contents().contains("fixture:unbound-older | level:info"))?;
    pty.send(b"\x1b[6;2~")?;
    pty.awaited("Shift+PageDown forwarded after closing logs", |screen| screen.contents().contains("fixture:unbound-newer | level:info"))?;
    pty.send(b"\x1b[1;2F")?;
    pty.awaited("Shift+End forwarded after closing logs", |screen| screen.contents().contains("fixture:unbound-newest | level:info"))?;
    pty.send(b"\x03")?;
    let output = pty.finished().await?;
    assert_eq!(output.status.code(), Some(0));
    assert_eq!(bodies(&output)?, ["held-session-record", "debug-session-record"]);
    Ok(())
}

#[tokio::test]
async fn program_overrides_shadow_default_quit_and_keys_actions() -> io::Result<()> {
    let mut pty = Pty::started(100, &["--override-bindings"])?;
    pty.ready()?;
    assert!(pty.screen().contains("Control+c override-quit"), "override must be listed in the footer: {}", pty.screen());
    assert!(!pty.screen().contains("Control+c quit"), "shadowed builtin must not be listed: {}", pty.screen());
    pty.send(b"\x03")?;
    pty.awaited("program Ctrl+C override", |screen| screen.contents().contains("fixture:overrode-quit"))?;
    pty.send(b"\x1bOP")?;
    pty.awaited("program F1 override", |screen| {
        let contents = screen.contents();
        contents.contains("fixture:overrode-help") && !contents.contains("┌keys")
    })?;
    pty.send(b"q")?;
    let output = pty.finished().await?;
    assert_eq!(output.status.code(), Some(0));
    assert_eq!(bodies(&output)?, ["held-session-record"]);
    Ok(())
}

#[tokio::test]
async fn update_panic_restores_terminal_and_flushes_held_telemetry_once() -> io::Result<()> {
    let mut pty = Pty::started(100, &[])?;
    pty.ready()?;
    pty.send(b"p")?;
    let output = pty.finished().await?;
    assert_eq!(output.status.code(), Some(101));
    assert_eq!(bodies(&output)?.iter().filter(|body| *body == "held-session-record").count(), 1);
    assert!(String::from_utf8_lossy(&output.stderr).contains("fixture deliberate panic"), "panic must originate in Program::update");
    Ok(())
}

#[tokio::test]
async fn log_paging_moves_into_history_then_returns_to_newest() -> io::Result<()> {
    let history_bounds = |screen: &Screen| -> Option<(u16, u16)> {
        let records = screen.contents();
        let words = records.split_whitespace().collect::<Vec<_>>();
        words
            .array_windows::<2>()
            .filter(|[label, _]| *label == "history:")
            .map(|[_, digits]| digits)
            .flat_map(|digits| digits.parse::<u16>())
            .map(|index| (index, index))
            .reduce(|(low, high), (index, _)| (low.min(index), high.max(index)))
    };
    let mut pty = Pty::started(160, &["--history-count", "40"])?;
    pty.ready()?;
    pty.send(b"\x1bOQ")?;
    pty.awaited("latest records initially visible", |screen| {
        let contents = screen.contents();
        contents.contains("history: 39") && contents.contains("held-session-record")
    })?;
    let newest = history_bounds(pty.parser.screen()).ok_or_else(|| io::Error::other("expected seeded history on screen"))?;
    let is_older = |screen: &Screen| history_bounds(screen).is_some_and(|(first, last)| first < newest.0 && last < newest.1) && !screen.contents().contains("held-session-record");
    pty.send(b"\x1b[5;2~")?;
    pty.awaited("older page", is_older)?;
    let older = history_bounds(pty.parser.screen()).ok_or_else(|| io::Error::other("expected older history on screen"))?;
    pty.send(b"\x1b[6;2~")?;
    pty.awaited("newer page", |screen| history_bounds(screen).is_some_and(|(first, last)| first > older.0 && last > older.1))?;
    pty.send(b"\x1b[5;2~")?;
    pty.awaited("older page again", is_older)?;
    pty.send(b"\x1b[1;2F")?;
    pty.awaited("newest page restored", |screen| screen.contents().contains("held-session-record"))?;
    pty.send(b"q")?;
    assert_eq!(pty.finished().await?.status.code(), Some(0));
    Ok(())
}

#[tokio::test]
async fn history_retains_the_most_recent_records_in_order() -> io::Result<()> {
    let mut pty = Pty::started(100, &["--history-count", "300"])?;
    pty.ready()?;
    pty.send(b"q")?;
    let output = pty.finished().await?;
    assert_eq!(output.status.code(), Some(0));
    let expected = (45..300).map(|index| format!("history-{index:03}")).chain(iter::once("held-session-record".to_owned())).collect::<Vec<_>>();
    assert_eq!(bodies(&output)?, expected);
    Ok(())
}
