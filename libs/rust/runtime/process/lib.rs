#![feature(error_reporter, try_blocks_heterogeneous)]
#![cfg_attr(unix, feature(exit_status_error))]

#[cfg(windows)]
use core::ffi::c_void;
#[cfg(unix)]
use core::future::pending;
#[cfg(windows)]
use core::mem::ManuallyDrop;
use core::num::NonZero;
use core::pin::pin;
use core::time::Duration;
#[cfg(windows)]
use core::{iter, ptr, slice};
use std::error::Report;
use std::ffi::{OsStr, OsString};
use std::io;
#[cfg(unix)]
use std::os::fd::{AsFd, AsRawFd as _, OwnedFd};
#[cfg(unix)]
use std::os::unix::ffi::OsStrExt as _;
#[cfg(unix)]
use std::os::unix::net::UnixStream as Socket;
#[cfg(windows)]
use std::os::windows::ffi::OsStringExt as _;
#[cfg(windows)]
use std::os::windows::io::{AsRawHandle as _, FromRawHandle as _, OwnedHandle};
use std::path::Path;
use std::process::{ExitStatus, Stdio};
#[cfg(windows)]
use std::sync::Arc;

#[cfg(unix)]
use nix::fcntl::{self, OFlag};
#[cfg(target_vendor = "apple")]
use nix::sys::event::{EvFlags, EventFilter, FilterFlag, KEvent, Kqueue};
#[cfg(unix)]
use nix::sys::stat::Mode;
#[cfg(unix)]
use nix::unistd::{Uid, User};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
#[cfg(windows)]
use process_wrap::tokio::JobObject;
#[cfg(unix)]
use process_wrap::tokio::ProcessGroup;
use process_wrap::tokio::{ChildWrapper, CommandWrap, KillOnDrop};
#[cfg(unix)]
use rustix::fs::{FileType, fstat};
#[cfg(unix)]
use rustix::process::Signal;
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
use tokio::process::Command;
#[cfg(windows)]
use tokio::sync::Notify;
#[cfg(windows)]
use tokio::task;
use tokio::time::error::Elapsed;
use tokio::time::{sleep, timeout};
#[cfg(unix)]
use tokio_util::either::Either;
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

// --- [CONSTANTS] -----------------------------------------------------------------------

pub const TARGET: &str = env!("CARGO_CRATE_NAME");

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Error)]
#[error("{} failed", program.display())]
pub struct ProcessError {
    pub program: OsString,
    pub source: io::Error,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, derive_more::Deref, derive_more::DerefMut)]
pub struct Group {
    #[deref]
    #[deref_mut]
    inner: Box<dyn ChildWrapper>,
    #[cfg(unix)]
    _parent: io::PipeWriter,
}

impl Group {
    fn end(&mut self) {
        if let Err(error) = self.start_kill() {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process group already released");
        }
    }
}

impl Drop for Group {
    fn drop(&mut self) { self.end(); }
}

#[cfg(windows)]
struct Waiting {
    registration: HANDLE,
    process: ManuallyDrop<OwnedHandle>,
    exit: ManuallyDrop<Arc<Notify>>,
}

#[cfg(windows)]
#[expect(unsafe_code, reason = "Win32 wait registration handle crosses threads with its owned process and signal")]
unsafe impl Send for Waiting {}

#[cfg(windows)]
#[expect(unsafe_code, reason = "Win32 RegisterWaitForSingleObject registers a callback over the process handle")]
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
#[expect(unsafe_code, reason = "Win32 UnregisterWaitEx releases the wait registration before dropping owned handles")]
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
#[expect(unsafe_code, reason = "TIOCNOTTY ioctl releases the controlling terminal through FFI")]
pub fn detach() -> io::Result<()> {
    nix::ioctl_none_bad!(tiocnotty, nix::libc::TIOCNOTTY);
    match fcntl::open("/dev/tty", OFlag::O_RDWR | OFlag::O_NOCTTY | OFlag::O_CLOEXEC, Mode::empty()) {
        Ok(terminal) => unsafe { tiocnotty(terminal.as_raw_fd()) }.map(drop).map_err(io::Error::from),
        Err(nix::errno::Errno::ENXIO) => Ok(()),
        Err(error) => Err(error.into()),
    }
}

pub fn grouped(command: Command, grace: Duration) -> io::Result<Group> {
    let mut command = CommandWrap::from(command);
    command.wrap(KillOnDrop);
    cfg_select! {
        unix => {{
            let (watch, parent) = io::pipe()?;
            let group = Group { inner: command.wrap(ProcessGroup::leader()).spawn()?, _parent: parent };
            let leader = group.id().ok_or(io::ErrorKind::NotFound)?;
            let grace = grace.as_secs_f64();
            let script = format!("exec 3<&0; {{ trap '' HUP INT TERM; read -r line; sleep {grace}; kill -s TERM 0; sleep {grace}; kill -s KILL 0; }} <&3 3<&- &");
            let mut watcher = Command::new("sh");
            watcher.args(["-c", &script]).stdin(watch).stdout(Stdio::null()).stderr(Stdio::null());
            drop(CommandWrap::from(watcher).wrap(ProcessGroup::attach_to(leader)).spawn()?);
            Ok(group)
        }}
        windows => {{
            let _: Duration = grace;
            command.wrap(JobObject).spawn().map(|inner| Group { inner })
        }}
    }
}

pub fn spawn(mut command: Command, buffer: usize, grace: Duration) -> Result<(Group, impl AsyncRead + Send + Unpin + 'static, impl AsyncWrite + Send + Unpin + 'static), ProcessError> {
    let program = command.as_std().get_program().to_owned();
    let spawned = try bikeshed io::Result<_> {
        cfg_select! {
            unix => {{
                let (near, far) = Socket::pair()?;
                [&near, &far].into_iter().map(SockRef::from).try_for_each(|socket| {
                    socket.set_send_buffer_size(buffer)?;
                    socket.set_recv_buffer_size(buffer)
                })?;
                near.set_nonblocking(true)?;
                let (reader, writer) = UnixStream::from_std(near)?.into_split();
                command.stdin(OwnedFd::from(far.try_clone()?)).stdout(OwnedFd::from(far));
                (grouped(command, grace)?, reader, writer)
            }}
            windows => {{
                let _: usize = buffer;
                command.stdin(Stdio::piped()).stdout(Stdio::piped());
                let mut child = grouped(command, grace)?;
                let (reader, writer) = child.stdout().take().zip(child.stdin().take()).ok_or(io::ErrorKind::BrokenPipe)?;
                (child, reader, writer)
            }}
        }
    };
    spawned.map_err(|source| ProcessError { program, source })
}

pub async fn reap<T>(mut child: Group, grace: Duration, stopping: impl Future<Output = Duration>, reading: impl Future<Output = T>) -> io::Result<(ExitStatus, Option<T>)> {
    let mut reading = pin!(reading);
    let mut ended = pin!(async {
        let exited = tokio::select! {
            biased;
            exited = child.inner_mut().wait() => Ok(exited),
            limit = stopping => timeout(limit, child.inner_mut().wait()).await,
        };
        #[cfg(unix)]
        let exited = match exited {
            Err(Elapsed { .. }) => {
                child.signal(Signal::TERM.as_raw())?;
                timeout(grace, child.inner_mut().wait()).await
            }
            exited => exited,
        };
        child.end();
        match exited {
            Ok(status) => status,
            Err(Elapsed { .. }) => timeout(grace, child.inner_mut().wait()).await?,
        }
    });
    tokio::select! {
        status = &mut ended => {
            let read = tokio::select! {
                read = reading => Some(read),
                () = sleep(grace) => None,
            };
            Ok((status?, read))
        }
        read = &mut reading => Ok((ended.await?, Some(read))),
    }
}

pub async fn lines<R>(reader: R, limit: u64, mut each: impl FnMut(&str))
where R: AsyncRead + Unpin {
    let (mut reader, mut line) = (BufReader::new(reader), Vec::new());
    loop {
        line.clear();
        match (&mut reader).take(limit).read_until(b'\n', &mut line).await {
            Ok(0) => break,
            Ok(_) => each(String::from_utf8_lossy(&line).trim_end()),
            Err(error) => {
                tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process output unreadable");
                break;
            }
        }
    }
}

#[cfg(unix)]
pub fn standard() -> io::Result<(impl AsyncRead + Send + Unpin + 'static, impl AsyncWrite + Send + Unpin + 'static)> {
    fn attached<P, B>(descriptor: impl AsFd, piped: impl FnOnce(OwnedFd) -> io::Result<P>, blocking: B) -> io::Result<Either<UnixStream, Either<P, B>>> {
        let held = descriptor.as_fd().try_clone_to_owned()?;
        match FileType::from_raw_mode(fstat(&held)?.st_mode) {
            FileType::Socket => {
                let socket = Socket::from(held);
                socket.set_nonblocking(true)?;
                UnixStream::from_std(socket).map(Either::Left)
            }
            FileType::Fifo => piped(held).map(|pipe| Either::Right(Either::Left(pipe))),
            _ => Ok(Either::Right(Either::Right(blocking))),
        }
    }
    Ok((attached(io::stdin(), pipe::Receiver::from_owned_fd, tokio::io::stdin())?, attached(io::stdout(), pipe::Sender::from_owned_fd, tokio::io::stdout())?))
}

#[cfg(any(target_vendor = "apple", target_os = "linux", windows))]
#[expect(unsafe_code, reason = "OS process-exit wait registers an owned kqueue/pidfd with tokio AsyncFd or opens a Win32 process handle")]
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
                        Err(rustix::io::Errno::SRCH) => return Ok(()),
                        opened => opened?,
                    }
                }}
            };
            let registered = unsafe { AsyncFd::register_with_interest(watched, Interest::READABLE) }?;
            registered.readable().await.map(drop)
        }}
    }
}

#[cfg_attr(windows, expect(unsafe_code, reason = "Win32 OpenProcessToken and CreateEnvironmentBlock return raw handles and UTF-16 environment blocks"))]
pub async fn login(directory: &Path, limit: Duration, grace: Duration) -> Result<Vec<(OsString, OsString)>, ProcessError> {
    let refused = |program: &OsStr, source| ProcessError { program: program.to_owned(), source };
    cfg_select! {
        unix => {{
            let user = Uid::effective();
            let found = User::from_uid(user).map_err(io::Error::from).and_then(|account| account.ok_or_else(|| io::ErrorKind::NotFound.into()));
            let account = found.map_err(|source| refused(OsStr::new(&format!("user {user}")), source))?;
            let mut shell = Command::new(&account.shell);
            shell.args(["-i", "-l", "-c", "printf '\\0'; exec /usr/bin/env -0"]).current_dir(directory).env_clear();
            #[cfg(target_vendor = "apple")]
            {
                let printed = async |program: &str, arguments: &[&str]| {
                    let mut command = Command::new(program);
                    command.args(arguments).env_clear().stdin(Stdio::null()).stderr(Stdio::null()).kill_on_drop(true);
                    command.output().await.map(|output| String::from_utf8_lossy_owned(output.stdout)).map_err(|source| refused(OsStr::new(program), source))
                };
                let launchd = printed("/bin/launchctl", &["print", format!("gui/{user}").as_str()]).await?;
                let temporary = printed("/usr/bin/getconf", &["DARWIN_USER_TEMP_DIR"]).await?;
                let block = launchd.lines().map(str::trim).skip_while(|line| *line != "environment = {").skip(1).take_while(|line| *line != "}");
                shell.envs(block.filter_map(|line| line.split_once(" => "))).env("TMPDIR", temporary.trim_end())
            };
            shell.envs([("HOME", account.dir.as_os_str()), ("USER", OsStr::new(&account.name)), ("LOGNAME", OsStr::new(&account.name)), ("SHELL", account.shell.as_os_str())]);
            shell.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
            let read = try bikeshed io::Result<Vec<(OsString, OsString)>> {
                let mut child = grouped(shell, grace)?;
                let mut stdout = child.stdout().take().ok_or(io::ErrorKind::BrokenPipe)?;
                let mut printed = Vec::new();
                let (status, read) = timeout(limit, reap(child, grace, pending(), stdout.read_to_end(&mut printed))).await??;
                read.transpose()?;
                status.exit_ok().map_err(io::Error::other)?;
                let (_, environment) = printed.split_once(|byte| *byte == 0).ok_or(io::ErrorKind::InvalidData)?;
                let entries = environment.split(|byte| *byte == 0).filter_map(|entry| entry.split_once(|byte| *byte == b'='));
                entries.map(|(name, value)| (OsStr::from_bytes(name).to_owned(), OsStr::from_bytes(value).to_owned())).collect()
            };
            read.map_err(|source| refused(account.shell.as_os_str(), source))
        }}
        windows => {{
            let _: (&Path, Duration, Duration) = (directory, limit, grace);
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
