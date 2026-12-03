#![feature(error_reporter)]
#![cfg_attr(unix, feature(exit_status_error))]

use core::error::Error;
#[cfg(windows)]
use core::ffi::c_void;
#[cfg(unix)]
use core::hash::BuildHasher as _;
#[cfg(windows)]
use core::mem::ManuallyDrop;
use core::num::NonZero;
use core::pin::{Pin, pin};
#[cfg(windows)]
use core::ptr;
#[cfg(windows)]
use core::slice;
use core::time::Duration;
use core::{fmt, iter};
use std::collections::VecDeque;
use std::error::Report;
use std::ffi::{OsStr, OsString};
#[cfg(unix)]
use std::fs::File;
#[cfg(unix)]
use std::hash::RandomState;
use std::io;
#[cfg(unix)]
use std::os::fd::{AsFd, AsRawFd as _, OwnedFd};
#[cfg(unix)]
use std::os::unix::ffi::OsStrExt as _;
#[cfg(unix)]
use std::os::unix::fs::FileTypeExt as _;
#[cfg(unix)]
use std::os::unix::net::UnixStream as Socket;
#[cfg(windows)]
use std::os::windows::ffi::OsStringExt as _;
#[cfg(windows)]
use std::os::windows::io::{AsRawHandle as _, FromRawHandle as _, OwnedHandle};
use std::path::Path;
#[cfg(unix)]
use std::process;
use std::process::{ExitStatus, Stdio};
#[cfg(windows)]
use std::sync::Arc;

use itertools::Itertools as _;
#[cfg(unix)]
use nix::fcntl::{self, OFlag};
#[cfg(target_vendor = "apple")]
use nix::sys::event::{EvFlags, EventFilter, FilterFlag, KEvent, Kqueue};
#[cfg(unix)]
use nix::sys::stat::Mode;
#[cfg(unix)]
use nix::unistd::{Uid, User};
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
#[cfg(windows)]
use process_wrap::tokio::JobObject;
use process_wrap::tokio::{ChildWrapper, CommandWrap, KillOnDrop};
#[cfg(unix)]
use process_wrap::tokio::{CommandWrapper, ProcessGroup};
#[cfg(unix)]
use rustix::{io::Errno, process::Signal};
#[cfg(unix)]
use socket2::SockRef;
use thiserror::Error;
use tokio::io::{AsyncBufReadExt as _, AsyncRead, AsyncReadExt as _, AsyncWrite, BufReader};
#[cfg(any(target_vendor = "apple", target_os = "linux"))]
use tokio::io::{Interest, unix::AsyncFd};
#[cfg(unix)]
use tokio::net::UnixStream;
#[cfg(unix)]
use tokio::net::unix::pipe;
use tokio::process::ChildStderr;
#[cfg(windows)]
use tokio::sync::Notify;
#[cfg(windows)]
use tokio::task;
use tokio::time::{Instant, sleep_until, timeout};
#[cfg(unix)]
use tokio_util::either::Either;
use tokio_util::sync::CancellationToken;
#[cfg(windows)]
use windows::Win32::Foundation::{ERROR_INVALID_PARAMETER, HANDLE, INVALID_HANDLE_VALUE, WIN32_ERROR};
#[cfg(windows)]
use windows::Win32::Security::{TOKEN_DUPLICATE, TOKEN_QUERY};
#[cfg(windows)]
use windows::Win32::System::Environment::{CreateEnvironmentBlock, DestroyEnvironmentBlock};
#[cfg(windows)]
use windows::Win32::System::Threading::{
    GetCurrentProcess, INFINITE, OpenProcess, OpenProcessToken, PROCESS_SYNCHRONIZE, RegisterWaitForSingleObject, UnregisterWaitEx, WT_EXECUTEINWAITTHREAD, WT_EXECUTEONLYONCE,
};
#[cfg(windows)]
use windows::core::{Owned, PCWSTR};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum ProcessOperation {
    #[display("start the process")]
    Start,
    #[display("observe the process exit")]
    Wait,
    #[display("attach process streams")]
    Attach,
    #[display("release the process group or job")]
    Release,
    #[display("read the login environment")]
    Login,
}

pub type Input = Pin<Box<dyn AsyncWrite + Send>>;

pub type Output = Pin<Box<dyn AsyncRead + Send>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub const TARGET: &str = env!("CARGO_CRATE_NAME");

// --- [MODELS] --------------------------------------------------------------------------

#[derive(derive_more::Debug)]
pub struct Streams {
    pub id: NonZero<u32>,
    #[debug(skip)]
    pub stdin: Option<Input>,
    #[debug(skip)]
    pub stdout: Option<Output>,
    pub stderr: Option<ChildStderr>,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Error)]
pub enum Failure {
    #[error("process cancelled")]
    Cancelled,
    #[error("process deadline expired")]
    Deadline,
    #[error("cannot {operation}")]
    Io { operation: ProcessOperation, source: io::Error },
}

#[derive(Debug, Error)]
#[error(
    "{} {}failed: {}",
    Path::new(program).display(),
    fmt::from_fn(|formatter| match process {
        Some((pid, Some(status))) => write!(formatter, "({pid}, {status}) "),
        Some((pid, None)) => write!(formatter, "({pid}) "),
        None => Ok(()),
    }),
    failures.iter().format_with("; ", |failure, emit| emit(&iter::successors(Some(failure as &dyn Error), |&cause| cause.source()).format(": ")))
)]
pub struct ProcessError {
    pub program: OsString,
    pub process: Option<(NonZero<u32>, Option<ExitStatus>)>,
    pub failures: NEVec<Failure>,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[cfg(unix)]
#[derive(Debug)]
struct KillOnParentDeath {
    grace: Duration,
}

#[cfg(unix)]
impl CommandWrapper for KillOnParentDeath {
    fn wrap_child(&mut self, child: Box<dyn ChildWrapper>, _core: &CommandWrap) -> io::Result<Box<dyn ChildWrapper>> {
        let grace = self.grace.as_secs_f64();
        let script = format!("exec 3<&0; {{ trap '' HUP INT TERM; read -r line; sleep {grace}; kill -s TERM 0; sleep {grace}; kill -s KILL 0; }} <&3 3<&- &");
        let leader = child.id().ok_or_else(|| io::Error::other("spawned process has no PID"))?;
        let (watch, parent) = io::pipe()?;
        let mut watcher = tokio::process::Command::new("sh");
        watcher.args(["-c", &script]).stdin(watch).stdout(Stdio::null()).stderr(Stdio::null());
        drop(CommandWrap::from(watcher).wrap(ProcessGroup::attach_to(leader)).spawn()?);
        Ok(Box::new(KillOnParentDeathChild { inner: child, _parent: parent }))
    }
}

#[cfg(unix)]
#[derive(Debug)]
struct KillOnParentDeathChild {
    inner: Box<dyn ChildWrapper>,
    _parent: io::PipeWriter,
}

#[cfg(unix)]
impl ChildWrapper for KillOnParentDeathChild {
    fn inner(&self) -> &dyn ChildWrapper { self.inner.as_ref() }

    fn inner_mut(&mut self) -> &mut dyn ChildWrapper { self.inner.as_mut() }

    fn into_inner(self: Box<Self>) -> Box<dyn ChildWrapper> { self.inner }
}

#[derive(Debug)]
struct Released(Box<dyn ChildWrapper>);

impl Drop for Released {
    fn drop(&mut self) {
        if let Err(error) = self.0.start_kill() {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process group already released");
        }
    }
}

#[cfg(windows)]
struct Waiting {
    registration: HANDLE,
    process: ManuallyDrop<OwnedHandle>,
    exit: ManuallyDrop<Arc<Notify>>,
}

#[cfg(windows)]
unsafe impl Send for Waiting {}

#[cfg(windows)]
impl Waiting {
    fn register(process: OwnedHandle) -> io::Result<Self> {
        unsafe extern "system" fn signalled(exit: *mut c_void, _timed_out: u8) { unsafe { &*exit.cast_const().cast::<Notify>() }.notify_one(); }
        let exit = Arc::new(Notify::new());
        let mut registration = HANDLE::default();
        unsafe {
            RegisterWaitForSingleObject(
                &raw mut registration,
                HANDLE(process.as_raw_handle()),
                Some(signalled),
                Some(Arc::as_ptr(&exit).cast::<c_void>()),
                INFINITE,
                WT_EXECUTEINWAITTHREAD | WT_EXECUTEONLYONCE,
            )
        }?;
        Ok(Self { registration, process: ManuallyDrop::new(process), exit: ManuallyDrop::new(exit) })
    }
}

#[cfg(windows)]
impl Drop for Waiting {
    fn drop(&mut self) {
        match unsafe { UnregisterWaitEx(self.registration, Some(INVALID_HANDLE_VALUE)) } {
            Ok(()) => unsafe {
                ManuallyDrop::drop(&mut self.process);
                ManuallyDrop::drop(&mut self.exit);
            },
            Err(error) => tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process exit wait stays registered, so its process handle and signal stay held"),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[cfg(unix)]
pub fn detach() -> io::Result<()> {
    nix::ioctl_none_bad!(tiocnotty, nix::libc::TIOCNOTTY);
    match fcntl::open("/dev/tty", OFlag::O_RDWR | OFlag::O_NOCTTY | OFlag::O_CLOEXEC, Mode::empty()) {
        Ok(terminal) => unsafe { tiocnotty(terminal.as_raw_fd()) }.map(drop).map_err(io::Error::from),
        Err(nix::errno::Errno::ENXIO) => Ok(()),
        Err(error) => Err(error.into()),
    }
}

#[must_use]
pub fn grouped(command: impl Into<CommandWrap>, grace: Duration) -> CommandWrap {
    let mut command = command.into();
    cfg_select! {
        unix => command.wrap(ProcessGroup::leader()).wrap(KillOnParentDeath { grace }),
        windows => {{
            let _: Duration = grace;
            command.wrap(JobObject)
        }}
    };
    command.wrap(KillOnDrop);
    command
}

#[cfg(unix)]
fn sized(socket: &Socket, buffer: usize) -> io::Result<()> {
    let options = SockRef::from(socket);
    options.set_send_buffer_size(buffer)?;
    options.set_recv_buffer_size(buffer)
}

#[cfg(unix)]
pub fn standard(buffer: Option<usize>) -> io::Result<(impl AsyncRead + Send + Unpin + 'static, impl AsyncWrite + Send + Unpin + 'static)> {
    fn attached<P, B>(descriptor: impl AsFd, buffer: Option<usize>, piped: impl FnOnce(OwnedFd) -> io::Result<P>, blocking: B) -> io::Result<Either<UnixStream, Either<P, B>>> {
        let file = File::from(descriptor.as_fd().try_clone_to_owned()?);
        let kind = file.metadata()?.file_type();
        match (kind.is_socket(), kind.is_fifo()) {
            (true, _) => {
                let socket = Socket::from(OwnedFd::from(file));
                buffer.map(|buffer| sized(&socket, buffer)).transpose()?;
                socket.set_nonblocking(true)?;
                UnixStream::from_std(socket).map(Either::Left)
            }
            (false, true) => piped(OwnedFd::from(file)).map(|pipe| Either::Right(Either::Left(pipe))),
            (false, false) => Ok(Either::Right(Either::Right(blocking))),
        }
    }
    Ok((attached(io::stdin(), buffer, pipe::Receiver::from_owned_fd, tokio::io::stdin())?, attached(io::stdout(), buffer, pipe::Sender::from_owned_fd, tokio::io::stdout())?))
}

#[cfg(any(target_vendor = "apple", target_os = "linux", windows))]
pub async fn exited(pid: NonZero<u32>) -> io::Result<()> {
    cfg_select! {
        windows => {{
            let process = match unsafe { OpenProcess(PROCESS_SYNCHRONIZE, false, pid.get()) } {
                Err(error) if WIN32_ERROR::from_error(&error) == Some(ERROR_INVALID_PARAMETER) => return Ok(()),
                opened => unsafe { OwnedHandle::from_raw_handle(opened?.0) },
            };
            let waiting = Waiting::register(process)?;
            waiting.exit.notified().await;
            Ok(())
        }}
        _ => {{
            let watched = cfg_select! {
                target_vendor = "apple" => {{
                    let queue = Kqueue::new()?;
                    let change = KEvent::new(pid.get().try_into().map_err(io::Error::other)?, EventFilter::EVFILT_PROC, EvFlags::EV_ADD | EvFlags::EV_ONESHOT, FilterFlag::NOTE_EXIT, 0, 0);
                    match queue.kevent(&[change], &mut [], None) {
                        Err(nix::errno::Errno::ESRCH) => return Ok(()),
                        registered => registered.map(|_| OwnedFd::from(queue))?,
                    }
                }}
                _ => {{
                    let target = rustix::process::Pid::from_raw(pid.get().cast_signed()).ok_or(io::ErrorKind::InvalidInput)?;
                    match rustix::process::pidfd_open(target, rustix::process::PidfdFlags::empty()) {
                        Err(Errno::SRCH) => return Ok(()),
                        opened => opened?,
                    }
                }}
            };
            let registered = unsafe { AsyncFd::register_with_interest(watched, Interest::READABLE) }?;
            registered.readable().await.map(drop)
        }}
    }
}

pub async fn tail<R>(reader: R, kept: usize, limit: u64, mut each: impl FnMut(&str)) -> VecDeque<String>
where R: AsyncRead + Unpin {
    let (mut reader, mut line, mut tail) = (BufReader::new(reader), Vec::new(), VecDeque::with_capacity(kept));
    loop {
        line.clear();
        match (&mut reader).take(limit).read_until(b'\n', &mut line).await {
            Ok(0) => break tail,
            Ok(_) => {
                let text = String::from_utf8_lossy(&line);
                each(text.trim_end());
                tail.push_back(text.trim_end().to_owned());
                tail.retain_back(kept);
            }
            Err(error) => {
                tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process output unreadable");
                break tail;
            }
        }
    }
}

pub async fn run(
    command: impl Into<CommandWrap>,
    streams: Option<usize>,
    deadline: Option<Instant>,
    grace: Duration,
    stopping: &CancellationToken,
    attach: impl AsyncFnOnce(Streams) -> io::Result<()>,
) -> Result<ExitStatus, ProcessError> {
    let failed = |operation| move |source| Failure::Io { operation, source };
    let mut command = grouped(command, grace);
    let program = command.command().as_std().get_program().to_owned();
    let refused = |failure| ProcessError { program: program.clone(), process: None, failures: NEVec::new(failure) };
    if stopping.is_cancelled() {
        return Err(refused(Failure::Cancelled));
    }
    if deadline.is_some_and(|deadline| Instant::now() >= deadline) {
        return Err(refused(Failure::Deadline));
    }

    #[cfg(unix)]
    let linked = streams.map(|buffer| {
        let (near, far) = Socket::pair()?;
        sized(&near, buffer)?;
        sized(&far, buffer)?;
        near.set_nonblocking(true)?;
        command.command_mut().stdin(OwnedFd::from(far.try_clone()?)).stdout(OwnedFd::from(far));
        UnixStream::from_std(near).map(UnixStream::into_split)
    });
    #[cfg(unix)]
    let linked = linked.transpose().map_err(|source| refused(failed(ProcessOperation::Start)(source)))?;
    #[cfg(windows)]
    if streams.is_some() {
        command.command_mut().stdin(Stdio::piped()).stdout(Stdio::piped());
    }
    let mut child = Released(command.spawn().map_err(|source| refused(failed(ProcessOperation::Start)(source)))?);
    drop(command);
    let pid = child.0.id().and_then(NonZero::new).ok_or_else(|| refused(failed(ProcessOperation::Start)(io::Error::other("spawned process has no PID"))))?;
    let (stdout, stdin) = (child.0.stdout().take().map(|pipe| Box::pin(pipe) as Output), child.0.stdin().take().map(|pipe| Box::pin(pipe) as Input));
    #[cfg(unix)]
    let (stdout, stdin) = linked.map_or((stdout, stdin), |(reader, writer)| (Some(Box::pin(reader) as Output), Some(Box::pin(writer) as Input)));
    let mut attach = pin!(attach(Streams { id: pid, stdin, stdout, stderr: child.0.stderr().take() }));
    let (ended, attached) = {
        let exited = cfg_select! {
            unix => child.0.wait(),
            windows => child.0.inner_mut().wait(),
        };
        let mut ending = pin!(async {
            tokio::select! {
                biased;
                status = exited => status.map(drop).map_err(failed(ProcessOperation::Wait)),
                Some(()) = async {
                    sleep_until(deadline?).await;
                    Some(())
                } => Err(Failure::Deadline),
                () = stopping.cancelled() => Err(Failure::Cancelled),
            }
        });
        tokio::select! {
            biased;
            ended = &mut ending => (ended, None),
            attached = &mut attach => match attached {
                Ok(()) => (ending.await, Some(Ok(()))),
                Err(error) => (Ok(()), Some(Err(error))),
            },
        }
    };

    let exited = timeout(grace, child.0.wait()).await;
    #[cfg(unix)]
    let exited = if let Err(tokio::time::error::Elapsed { .. }) = &exited {
        if let Err(error) = child.0.signal(Signal::TERM.as_raw()) {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process group ended before its terminate signal");
        }
        timeout(grace, child.0.wait()).await
    } else {
        exited
    };
    let released = match child.0.start_kill() {
        Ok(()) => Ok(()),
        #[cfg(unix)]
        Err(error) if Errno::from_io_error(&error) == Some(Errno::SRCH) => Ok(()),
        Err(error) => Err(error),
    };
    let (reaped, attached) = tokio::join!(
        async {
            match exited {
                Ok(status) => status,
                Err(tokio::time::error::Elapsed { .. }) => timeout(grace, child.0.wait()).await?,
            }
        },
        async {
            match attached {
                Some(attached) => attached,
                None => timeout(grace, attach).await?,
            }
        }
    );
    let later = [ended.err(), released.err().map(failed(ProcessOperation::Release)), attached.err().map(failed(ProcessOperation::Attach))].into_iter().flatten().collect::<Vec<_>>();
    let error = |status, failures| ProcessError { program, process: Some((pid, status)), failures };
    match reaped {
        Ok(status) => NEVec::try_from_vec(later).map_or(Ok(status), |failures| Err(error(Some(status), failures))),
        Err(source) => Err(error(None, NEVec::from((failed(ProcessOperation::Wait)(source), later)))),
    }
}

pub async fn login(directory: &Path, deadline: Option<Instant>, grace: Duration, stopping: &CancellationToken) -> Result<Vec<(OsString, OsString)>, ProcessError> {
    let refused = |program: &OsStr, source| ProcessError { program: program.to_owned(), process: None, failures: NEVec::new(Failure::Io { operation: ProcessOperation::Login, source }) };
    cfg_select! {
        unix => {{
            let user = Uid::effective();
            let read = User::from_uid(user).map_err(io::Error::from).and_then(|account| account.ok_or_else(|| io::ErrorKind::NotFound.into()));
            let account = read.map_err(|source| refused(OsStr::new(&format!("user {user}")), source))?;
            let marker = format!("{}-{:016x}", env!("CARGO_PKG_NAME"), RandomState::new().hash_one(process::id()));
            let mut shell = tokio::process::Command::new(&account.shell);
            shell.args(["-i", "-l", "-c", &format!("printf '%s\\0' {marker}; exec /usr/bin/env -0")]).current_dir(directory).env_clear();
            #[cfg(target_vendor = "apple")]
            {
                let probed = async |program: &'static str, arguments: &[&str]| {
                    let mut command = tokio::process::Command::new(program);
                    command.args(arguments).env_clear().stdin(Stdio::null()).stderr(Stdio::null()).kill_on_drop(true);
                    command.output().await.map(|output| output.status.success().then_some(output.stdout)).map_err(|source| refused(OsStr::new(program), source))
                };
                let domain = format!("gui/{user}");
                let printing = ["print", domain.as_str()];
                let (launchd, temporary) = tokio::join!(probed("/bin/launchctl", &printing), probed("/usr/bin/getconf", &["DARWIN_USER_TEMP_DIR"]));
                let declared = launchd?.as_deref().map(String::from_utf8_lossy).map_or_default(|text| {
                    let block = text.lines().skip_while(|line| line.trim() != "environment = {").skip(1).take_while(|line| line.trim() != "}");
                    block.filter_map(|line| line.trim().split_once(" => ").map(|(name, value)| (OsString::from(name), OsString::from(value)))).collect_vec()
                });
                let folder = temporary?.map(|bytes| OsStr::from_bytes(bytes.trim_ascii()).to_owned()).filter(|folder| !folder.is_empty());
                shell.envs(iter::chain(declared, folder.map(|folder| (OsString::from("TMPDIR"), folder))))
            };
            shell.envs([("HOME", account.dir.as_os_str()), ("USER", OsStr::new(&account.name)), ("LOGNAME", OsStr::new(&account.name)), ("SHELL", account.shell.as_os_str())]);
            shell.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
            let mut printed = Vec::new();
            let attach = async |streams: Streams| match streams.stdout {
                Some(mut stdout) => stdout.read_to_end(&mut printed).await.map(drop),
                None => Err(io::ErrorKind::BrokenPipe.into()),
            };
            let status = run(shell, None, deadline, grace, stopping, attach).await?;
            let mut entries = printed.split(|byte| *byte == 0).skip_while(|entry| !entry.ends_with(marker.as_bytes()));
            let found = status.exit_ok().map_err(io::Error::other).and_then(|()| entries.next().map(drop).ok_or_else(|| io::ErrorKind::InvalidData.into()));
            found.map_err(|source| refused(account.shell.as_os_str(), source))?;
            Ok(entries.filter_map(|entry| entry.split_once(|byte| *byte == b'=')).map(|(name, value)| (OsStr::from_bytes(name).to_owned(), OsStr::from_bytes(value).to_owned())).collect())
        }}
        windows => {{
            let _: (&Path, Option<Instant>, Duration, &CancellationToken) = (directory, deadline, grace, stopping);
            let read = task::spawn_blocking(|| {
                let (mut token, mut block) = (HANDLE::default(), ptr::null_mut());
                unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY | TOKEN_DUPLICATE, &raw mut token) }?;
                let token = unsafe { Owned::new(token) };
                unsafe { CreateEnvironmentBlock(&raw mut block, Some(*token), false) }?;
                let mut next = block.cast_const().cast::<u16>();
                let entries = iter::from_fn(|| {
                    let entry = unsafe { slice::from_raw_parts(next, PCWSTR(next).len()) };
                    next = unsafe { entry.as_ptr_range().end.add(1) };
                    (!entry.is_empty()).then_some(entry)
                });
                let variables = entries.filter_map(|entry| entry.split_once(|unit| *unit == u16::from(b'='))).map(|(name, value)| (OsString::from_wide(name), OsString::from_wide(value))).collect();
                unsafe { DestroyEnvironmentBlock(block) }?;
                Ok::<_, io::Error>(variables)
            });
            read.await.map_err(io::Error::from).flatten().map_err(|source| refused(OsStr::new("user"), source))
        }}
    }
}
