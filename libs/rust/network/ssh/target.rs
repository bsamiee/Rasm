use core::net::SocketAddr;
use core::time::Duration;
use core::{fmt, iter};
use std::ffi::OsStr;
use std::io::{self, Write as _};
use std::os::unix::fs::{FileTypeExt as _, MetadataExt as _};
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};

use rasm_files::{Publication, write_atomic};
use rasm_processes::capture;
use rustix::process::{Pid, Signal, kill_process};

use crate::forward::Forward;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum HostKeys {
    #[default]
    Default,
    Ephemeral,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Configuration<'host> {
    pub address: SocketAddr,
    pub user: &'host str,
    pub identity: &'host Path,
    pub host_keys: HostKeys,
    pub persist: Duration,
    pub keepalive: Option<(Duration, u32)>,
    pub connect_timeout: Option<Duration>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Multiplexing {
    Configured,
    Shared,
    Dedicated,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum ForwardAction {
    #[display("forward")]
    Open,
    #[display("cancel")]
    Cancel,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Target {
    alias: String,
    config: PathBuf,
    socket: PathBuf,
    control_timeout: Duration,
    probe_timeout: Duration,
}

impl Target {
    #[must_use]
    pub const fn new(alias: String, config: PathBuf, socket: PathBuf, control_timeout: Duration, probe_timeout: Duration) -> Self { Self { alias, config, socket, control_timeout, probe_timeout } }

    #[must_use]
    pub fn alias(&self) -> &str { &self.alias }

    #[must_use]
    pub fn config(&self) -> &Path { &self.config }

    pub fn configure(&self, options: Configuration<'_>) -> io::Result<()> {
        let Configuration { address, user, identity, host_keys, persist, keepalive, connect_timeout } = options;
        let host_keys = match host_keys {
            HostKeys::Default => "",
            HostKeys::Ephemeral => "  UserKnownHostsFile /dev/null\n  GlobalKnownHostsFile /dev/null\n  StrictHostKeyChecking no\n",
        };
        let keepalive = fmt::from_fn(|formatter| keepalive.map_or(Ok(()), |(period, misses)| write!(formatter, "  ServerAliveInterval {}\n  ServerAliveCountMax {misses}\n", period.as_secs())));
        let timeout = fmt::from_fn(|formatter| connect_timeout.map_or(Ok(()), |limit| writeln!(formatter, "  ConnectTimeout {}", limit.as_secs())));
        let config = format!(
            "Host {}
  HostName {}
  Port {}
  User {user}
  IdentityFile {}
  IdentitiesOnly yes
  IdentityAgent none
{host_keys}  BatchMode yes
  ControlMaster auto
  ControlPath {}
  ControlPersist {}
{keepalive}{timeout}  Compression no
  LogLevel ERROR
",
            self.alias,
            address.ip(),
            address.port(),
            quoted(identity)?,
            quoted(&self.socket)?,
            persist.as_secs(),
        );
        self.socket.parent().filter(|directory| !directory.is_empty()).map_or(Ok(()), fs_err::create_dir_all)?;
        write_atomic(&self.config, Publication::Replace, |file| file.write_all(config.as_bytes()))
    }

    #[must_use]
    pub fn command(&self, multiplexing: Multiplexing, arguments: impl IntoIterator<Item = impl AsRef<OsStr>>) -> Command {
        let options: &[&str] = match multiplexing {
            Multiplexing::Configured => &[],
            Multiplexing::Shared => &["ControlMaster=no"],
            Multiplexing::Dedicated => &["ControlMaster=no", "ControlPath=none", "ExitOnForwardFailure=yes"],
        };
        let mut command = Command::new("ssh");
        command.arg("-F").arg(&self.config).args(options.iter().flat_map(|&option| ["-o", option])).args(arguments).arg(&self.alias);
        command
    }

    #[must_use]
    pub fn script(&self, multiplexing: Multiplexing, script: &str) -> Command {
        let mut command = self.command(multiplexing, ["-T"]);
        command.arg(script);
        command
    }

    #[must_use]
    pub fn tunnel<'forward>(&self, forwards: impl IntoIterator<Item = &'forward Forward>) -> Command {
        self.command(Multiplexing::Dedicated, forwards.into_iter().flat_map(Forward::ssh_args).chain(["-T".to_owned()]))
    }

    #[must_use]
    pub fn forward_command(&self, action: ForwardAction, forward: &Forward) -> Command {
        self.command(Multiplexing::Shared, iter::chain(["-O".to_owned(), action.to_string()], forward.ssh_args()))
    }

    #[must_use]
    pub fn reachable(&self) -> bool { matches!(self.control("check"), Ok(Some(_))) }

    #[must_use]
    pub fn close_master(&self) -> bool { self.control("exit").is_ok_and(|reply| reply.is_some()) }

    #[must_use]
    pub fn repair_master(&self) -> bool {
        let identity = || fs_err::symlink_metadata(&self.socket).map(|meta| meta.file_type().is_socket().then(|| (meta.dev(), meta.ino())));
        _ = identity().map(|held| held.into_iter().for_each(|held| {
            let unchanged = || identity().is_ok_and(|socket| socket == Some(held));
            let master = self.control("check");
            _ = unchanged().then(|| self.close_master());
            _ = master.map(|reply| reply.and_then(|answer| master_pid(&answer.stderr)).filter(|_| unchanged()).map(|pid| kill_process(pid, Signal::TERM)));
            drop(unchanged().then(|| fs_err::remove_file(&self.socket)));
        }));
        self.answers()
    }

    #[must_use]
    pub fn answers(&self) -> bool {
        capture(self.script(Multiplexing::Configured, "true"), Stdio::piped(), &[], self.probe_timeout).is_ok_and(|answer| answer.is_some_and(|answer| answer.status.success()))
    }

    #[must_use]
    pub fn remove_files(&self) -> bool { fs_err::remove_file(&self.config).is_ok() }

    fn control(&self, action: &str) -> io::Result<Option<Output>> {
        fs_err::exists(&self.config)?
            .then(|| capture(self.command(Multiplexing::Configured, ["-O", action]), Stdio::piped(), &[], self.control_timeout))
            .transpose()
            .map(|reply| reply.flatten().filter(|answer| answer.status.success()))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn quoted(path: &Path) -> io::Result<impl fmt::Display> {
    let text = path.to_str().ok_or(io::ErrorKind::InvalidInput)?;
    Ok(fmt::from_fn(move |formatter| write!(formatter, "\"{}\"", text.replace('%', "%%").replace('\\', r"\\").replace('"', r#"\""#))))
}

fn master_pid(stderr: &[u8]) -> Option<Pid> {
    let text = String::from_utf8_lossy(stderr);
    let number = text.trim().strip_prefix("Master running (pid=")?.strip_suffix(')')?;
    match number.parse() {
        Ok(raw @ 1..) => Pid::from_raw(raw),
        Ok(..=0) | Err(core::num::ParseIntError { .. }) => None,
    }
}
