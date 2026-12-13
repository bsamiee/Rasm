#![feature(
    error_reporter,
    integer_casts,
    iter_map_windows,
    try_blocks_heterogeneous
)]
#![cfg_attr(unix, feature(exit_status_error))]

#[cfg(windows)]
use core::ffi::c_void;
use core::iter;
#[cfg(windows)]
use core::mem::ManuallyDrop;
use core::num::NonZero;
use core::pin::pin;
use core::time::Duration;
#[cfg(windows)]
use core::{ptr, slice};
use std::error::Report;
use std::ffi::OsString;
use std::io;
#[cfg(unix)]
use std::io::Read as _;
#[cfg(unix)]
use std::os::fd::{AsFd, AsRawFd as _, OwnedFd};
#[cfg(unix)]
use std::os::unix::ffi::OsStringExt as _;
#[cfg(unix)]
use std::os::unix::net::UnixStream as Socket;
#[cfg(windows)]
use std::os::windows::ffi::OsStringExt as _;
#[cfg(windows)]
use std::os::windows::io::{AsRawHandle as _, FromRawHandle as _, OwnedHandle};
#[cfg(windows)]
use std::panic;
use std::path::Path;
use std::process::{ExitStatus, Stdio};
#[cfg(windows)]
use std::sync::Arc;

#[cfg(unix)]
use futures::FutureExt as _;
#[cfg(unix)]
use futures::future::maybe_done;
use futures::{TryStreamExt as _, stream};
use memchr::memchr_iter;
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
#[cfg(unix)]
use tokio::io::AsyncReadExt as _;
use tokio::io::{AsyncBufReadExt as _, AsyncRead, AsyncWrite, BufReader};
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
#[cfg(unix)]
use tokio::time::sleep;
use tokio::time::timeout;
#[cfg(unix)]
use tokio_util::either::Either;
#[cfg(windows)]
use windows::Win32::Foundation::{
    ERROR_INVALID_PARAMETER, HANDLE, INVALID_HANDLE_VALUE, WIN32_ERROR,
};
#[cfg(windows)]
use windows::Win32::Security::{TOKEN_DUPLICATE, TOKEN_QUERY};
#[cfg(windows)]
use windows::Win32::System::Environment::{CreateEnvironmentBlock, DestroyEnvironmentBlock};
#[cfg(windows)]
use windows::Win32::System::Threading::{
    GetCurrentProcess, INFINITE, OpenProcess, OpenProcessToken, PROCESS_SYNCHRONIZE,
    RegisterWaitForSingleObject, UnregisterWaitEx, WT_EXECUTEINWAITTHREAD, WT_EXECUTEONLYONCE,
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
}

impl Group {
    fn end(&mut self) {
        self.start_kill().unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process group already released"));
    }
}

impl Drop for Group {
    fn drop(&mut self) {
        self.end();
    }
}

#[cfg(unix)]
#[derive(Debug)]
struct OwnedGroup {
    child: Box<dyn ChildWrapper>,
    watcher: Box<dyn ChildWrapper>,
    _parent: io::PipeWriter,
}

#[cfg(unix)]
impl ChildWrapper for OwnedGroup {
    fn inner(&self) -> &dyn ChildWrapper {
        self.child.as_ref()
    }

    fn inner_mut(&mut self) -> &mut dyn ChildWrapper {
        self.child.as_mut()
    }

    fn into_inner(self: Box<Self>) -> Box<dyn ChildWrapper> {
        self.child
    }

    fn start_kill(&mut self) -> io::Result<()> {
        self.watcher.start_kill()
    }

    fn signal(&self, sig: i32) -> io::Result<()> {
        self.watcher.signal(sig)
    }
}

#[cfg(windows)]
struct Waiting {
    registration: HANDLE,
    held: ManuallyDrop<(OwnedHandle, Arc<Notify>)>,
}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Win32 wait registration handle crosses threads with its owned process and signal"
)]
unsafe impl Send for Waiting {}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Win32 RegisterWaitForSingleObject registers a callback over the process handle"
)]
impl Waiting {
    fn register(process: OwnedHandle) -> io::Result<Self> {
        unsafe extern "system" fn signalled(exit: *mut c_void, _timed_out: u8) {
            unsafe { &*exit.cast_const().cast::<Notify>() }.notify_one();
        }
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
        Ok(Self {
            registration,
            held: ManuallyDrop::new((process, exit)),
        })
    }
}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Win32 UnregisterWaitEx releases the wait registration before dropping owned handles"
)]
impl Drop for Waiting {
    fn drop(&mut self) {
        match unsafe { UnregisterWaitEx(self.registration, Some(INVALID_HANDLE_VALUE)) } {
            Ok(()) => unsafe { ManuallyDrop::drop(&mut self.held) },
            Err(error) => {
                tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process exit wait stays registered, so its process handle and signal stay held")
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[cfg(unix)]
#[expect(
    unsafe_code,
    reason = "TIOCNOTTY ioctl releases the controlling terminal through FFI"
)]
pub fn detach() -> io::Result<()> {
    nix::ioctl_none_bad!(tiocnotty, nix::libc::TIOCNOTTY);
    match fcntl::open(
        "/dev/tty",
        OFlag::O_RDWR | OFlag::O_NOCTTY | OFlag::O_CLOEXEC,
        Mode::empty(),
    ) {
        Err(nix::errno::Errno::ENXIO) => Ok(()),
        opened => unsafe { tiocnotty(opened?.as_raw_fd()) }
            .map(drop)
            .map_err(io::Error::from),
    }
}

pub fn grouped(command: Command, grace: Duration) -> io::Result<Group> {
    cfg_select! {
        unix => {{
            let (watch, parent) = io::pipe()?;
            let (ready, started) = io::pipe()?;
            let script = format!(
                "trap '' HUP INT TERM; printf .; read -r line; /bin/sleep {grace}; kill -s TERM 0; /bin/sleep {grace}; kill -s KILL 0",
                grace = grace.as_secs_f64()
            );
            let watcher = CommandWrap::with_new("/bin/sh", |shell| {
                _ = shell
                    .args(["-c", &script])
                    .env_clear()
                    .stdin(watch)
                    .stdout(started)
                    .stderr(Stdio::null())
            })
            .wrap(ProcessGroup::leader())
            .spawn()?;
            (&ready).read_exact(&mut [0])?;
            let leader = watcher.id().ok_or(io::ErrorKind::NotFound)?;
            let child = CommandWrap::from(command)
                .wrap(KillOnDrop)
                .wrap(ProcessGroup::attach_to(leader))
                .spawn()?
                .into_inner();
            Ok(Group {
                inner: Box::new(OwnedGroup {
                    child,
                    watcher,
                    _parent: parent,
                }),
            })
        }}
        windows => {{
            let _: Duration = grace;
            CommandWrap::from(command)
                .wrap(KillOnDrop)
                .wrap(JobObject)
                .spawn()
                .map(|inner| Group { inner })
        }}
    }
}

pub fn spawn(
    mut command: Command,
    buffer: NonZero<usize>,
    grace: Duration,
) -> Result<
    (
        Group,
        impl AsyncRead + Send + Unpin + 'static,
        impl AsyncWrite + Send + Unpin + 'static,
    ),
    ProcessError,
> {
    let program = command.as_std().get_program().to_owned();
    let spawned = try bikeshed io::Result<_> {
        cfg_select! {
            unix => {{
                let (near, far) = Socket::pair()?;
                [&near, &far]
                    .into_iter()
                    .map(SockRef::from)
                    .try_for_each(|socket| {
                        socket.set_send_buffer_size(buffer.get())?;
                        socket.set_recv_buffer_size(buffer.get())
                    })?;
                near.set_nonblocking(true)?;
                let (reader, writer) = UnixStream::from_std(near)?.into_split();
                command
                    .stdin(OwnedFd::from(far.try_clone()?))
                    .stdout(OwnedFd::from(far));
                (grouped(command, grace)?, reader, writer)
            }}
            windows => {{
                let _: NonZero<usize> = buffer;
                command.stdin(Stdio::piped()).stdout(Stdio::piped());
                let mut child = grouped(command, grace)?;
                let (reader, writer) = child
                    .stdout()
                    .take()
                    .zip(child.stdin().take())
                    .ok_or(io::ErrorKind::BrokenPipe)?;
                (child, reader, writer)
            }}
        }
    };
    spawned.map_err(|source| ProcessError { program, source })
}

pub async fn reap<T>(
    mut child: Group,
    grace: Duration,
    stopping: impl Future<Output = Duration>,
    reading: impl Future<Output = T>,
) -> io::Result<(ExitStatus, Option<T>)> {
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
    let (status, read) = tokio::select! {
        status = &mut ended => (status, timeout(grace, reading).await.ok()),
        read = &mut reading => (ended.await, Some(read)),
    };
    Ok((status?, read))
}

pub async fn lines<R>(reader: R, limit: u64, mut each: impl FnMut(&str))
where
    R: AsyncRead + Unpin,
{
    let budget = limit.saturating_cast::<usize>();
    let kept = budget
        .checked_sub(1)
        .map_or(0, |last| last.saturating_add(char::MAX_LEN_UTF8));
    let deliver = move |bytes: &[u8]| {
        let bounded = &bytes[..bytes.len().min(kept)];
        (!bounded.is_empty()).then(|| {
            let text = String::from_utf8_lossy(
                bounded
                    .strip_suffix(b"\n")
                    .map_or(bounded, |text| text.strip_suffix(b"\r").unwrap_or(text)),
            );
            each(text.split_at(text.floor_char_boundary(budget)).0);
        });
    };
    stream::try_unfold((BufReader::new(reader), Vec::new(), deliver), async |(mut buffered, mut line, mut emit)| {
        let chunk = buffered.fill_buf().await?;
        let consumed = chunk.len();
        if chunk.is_empty() {
            emit(&line);
            Ok::<_, io::Error>(None)
        } else {
            iter::chain([0], memchr_iter(b'\n', chunk).map(|newline| newline + 1))
                .chain([consumed])
                .map_windows(|&[start, end]| &chunk[start..end])
                .for_each(|part| match (line.is_empty(), part.last()) {
                    (true, Some(b'\n')) => emit(part),
                    (_, ending) => {
                        line.extend_from_slice(&part[..part.len().min(kept.saturating_sub(line.len()))]);
                        (ending == Some(&b'\n')).then(|| {
                            emit(&line);
                            line.clear();
                        });
                    }
                });
            buffered.consume(consumed);
            Ok(Some(((), (buffered, line, emit))))
        }
    })
    .try_collect::<()>()
    .await
    .unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process output unreadable"));
}

#[cfg(unix)]
pub fn standard() -> io::Result<(
    impl AsyncRead + Send + Unpin + 'static,
    impl AsyncWrite + Send + Unpin + 'static,
)> {
    fn attached<P, B>(
        descriptor: impl AsFd,
        piped: impl FnOnce(OwnedFd) -> io::Result<P>,
        blocking: B,
    ) -> io::Result<Either<UnixStream, Either<P, B>>> {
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
    Ok((
        attached(
            io::stdin(),
            pipe::Receiver::from_owned_fd,
            tokio::io::stdin(),
        )?,
        attached(
            io::stdout(),
            pipe::Sender::from_owned_fd,
            tokio::io::stdout(),
        )?,
    ))
}

#[cfg(any(target_vendor = "apple", target_os = "linux", windows))]
#[expect(
    unsafe_code,
    reason = "OS process-exit wait registers an owned kqueue/pidfd with tokio AsyncFd or opens a Win32 process handle"
)]
pub async fn exited(pid: NonZero<u32>) -> io::Result<()> {
    cfg_select! {
        windows => {{
            match unsafe { OpenProcess(PROCESS_SYNCHRONIZE, false, pid.get()) } {
                Err(error) if WIN32_ERROR::from_error(&error) == Some(ERROR_INVALID_PARAMETER) => {
                    Ok(())
                }
                opened => {
                    try bikeshed io::Result<()> {
                        Waiting::register(unsafe { OwnedHandle::from_raw_handle(opened?.0) })?
                            .held
                            .1
                            .notified()
                            .await
                    }
                }
            }
        }}
        _ => {{
            let watched = cfg_select! {
                target_vendor = "apple" => {{
                    let queue = Kqueue::new()?;
                    let change = KEvent::new(
                        pid.get().try_into().map_err(io::Error::other)?,
                        EventFilter::EVFILT_PROC,
                        EvFlags::EV_ADD | EvFlags::EV_ONESHOT,
                        FilterFlag::NOTE_EXIT,
                        0,
                        0,
                    );
                    match queue.kevent(&[change], &mut [], None) {
                        Err(nix::errno::Errno::ESRCH) => None,
                        registered => registered.map(|_| Some(OwnedFd::from(queue)))?,
                    }
                }}
                _ => {{
                    let target = rustix::process::Pid::from_raw(pid.get().cast_signed())
                        .ok_or(io::ErrorKind::InvalidInput)?;
                    match rustix::process::pidfd_open(target, rustix::process::PidfdFlags::empty())
                    {
                        Err(rustix::io::Errno::SRCH) => None,
                        opened => Some(opened?),
                    }
                }}
            };
            match watched {
                Some(watched) => {
                    unsafe { AsyncFd::register_with_interest(watched, Interest::READABLE) }?
                        .readable()
                        .await
                        .map(drop)
                }
                None => Ok(()),
            }
        }}
    }
}

#[cfg_attr(
    windows,
    expect(
        unsafe_code,
        reason = "Win32 OpenProcessToken and CreateEnvironmentBlock return raw handles and UTF-16 environment blocks"
    )
)]
pub async fn login(
    directory: &Path,
    limit: Duration,
    grace: Duration,
) -> Result<Vec<(OsString, OsString)>, ProcessError> {
    cfg_select! {
        unix => {{
            let user = Uid::effective();
            let account = try bikeshed io::Result<User> {
                User::from_uid(user)?.ok_or(io::ErrorKind::NotFound)?
            }
            .map_err(|source| ProcessError {
                program: format!("user {user}").into(),
                source,
            })?;
            let session = cfg_select! {
                target_vendor = "apple" => {{
                    let printed = async |program: &str, arguments: &[&str]| {
                        let refused = |source| ProcessError {
                            program: program.into(),
                            source,
                        };
                        let output = Command::new(program)
                            .args(arguments)
                            .env_clear()
                            .stdin(Stdio::null())
                            .kill_on_drop(true)
                            .output()
                            .await
                            .map_err(refused)?;
                        output
                            .status
                            .exit_ok()
                            .map_err(io::Error::other)
                            .map_err(refused)?;
                        Ok::<_, ProcessError>(String::from_utf8_lossy_owned(output.stdout))
                    };
                    let domain = ["print", &format!("gui/{user}")];
                    let (launchd, temporary) = tokio::join!(
                        printed("/bin/launchctl", &domain),
                        printed("/usr/bin/getconf", &["DARWIN_USER_TEMP_DIR"])
                    );
                    launchd?
                        .lines()
                        .map(str::trim)
                        .skip_while(|line| *line != "environment = {")
                        .skip(1)
                        .take_while(|line| *line != "}")
                        .filter_map(|line| line.split_once(" => "))
                        .chain([("TMPDIR", temporary?.trim_end())])
                        .map(|(name, value)| (name.to_owned(), value.to_owned()))
                        .collect::<Vec<_>>()
                }}
                _ => {{ Vec::new() }}
            };
            let mut shell = Command::new(&account.shell);
            shell
                .args(["-i", "-l", "-c", "printf '\\0'; exec /usr/bin/env -0"])
                .current_dir(directory)
                .env_clear()
                .envs(session)
                .envs([("HOME", &account.dir), ("SHELL", &account.shell)])
                .envs([("USER", &account.name), ("LOGNAME", &account.name)])
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::null());
            let read = try bikeshed io::Result<Vec<(OsString, OsString)>> {
                let mut child = grouped(shell, grace)?;
                let mut stdout = child.stdout().take().ok_or(io::ErrorKind::BrokenPipe)?;
                let mut printed = Vec::new();
                let mut expiry = pin!(maybe_done(sleep(limit)));
                let reaped = reap(
                    child,
                    grace,
                    expiry.as_mut().map(|()| Duration::ZERO),
                    stdout.read_to_end(&mut printed),
                )
                .await;
                expiry
                    .take_output()
                    .is_none()
                    .ok_or(io::ErrorKind::TimedOut)?;
                let (status, read) = reaped?;
                read.ok_or(io::ErrorKind::TimedOut)??;
                status.exit_ok().map_err(io::Error::other)?;
                let (_, environment) = printed
                    .split_once(|byte| *byte == 0)
                    .ok_or(io::ErrorKind::InvalidData)?;
                environment
                    .split(|byte| *byte == 0)
                    .filter_map(|entry| entry.split_once(|byte| *byte == b'='))
                    .map(|entry| {
                        <[_; 2]>::from(entry)
                            .map(|text| OsString::from_vec(text.to_vec()))
                            .into()
                    })
                    .collect()
            };
            read.map_err(|source| ProcessError {
                program: account.shell.into(),
                source,
            })
        }}
        windows => {{
            let _: (&Path, Duration) = (directory, grace);
            let read = task::spawn_blocking(|| {
                let (mut token, mut block) = (HANDLE::default(), ptr::null_mut());
                unsafe {
                    OpenProcessToken(
                        GetCurrentProcess(),
                        TOKEN_QUERY | TOKEN_DUPLICATE,
                        &raw mut token,
                    )
                }?;
                let token = unsafe { Owned::new(token) };
                unsafe { CreateEnvironmentBlock(&raw mut block, Some(*token), false) }?;
                let at = |start: *const u16| unsafe {
                    slice::from_raw_parts(start, PCWSTR(start).len())
                };
                let variables = iter::successors(Some(at(block.cast_const().cast())), |held| {
                    (!held.is_empty()).then(|| at(unsafe { held.as_ptr_range().end.add(1) }))
                })
                .filter_map(|entry| entry.split_once(|unit| *unit == u16::from(b'=')))
                .map(|entry| <[_; 2]>::from(entry).map(OsString::from_wide).into())
                .collect();
                unsafe { DestroyEnvironmentBlock(block) }?;
                Ok::<_, io::Error>(variables)
            });
            timeout(limit, read)
                .await
                .map(|joined| {
                    joined.unwrap_or_else(|failure| panic::resume_unwind(failure.into_panic()))
                })
                .map_err(io::Error::from)
                .flatten()
                .map_err(|source| ProcessError {
                    program: "user".into(),
                    source,
                })
        }}
    }
}
