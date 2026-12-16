#![feature(error_reporter, integer_casts, iter_map_windows, try_blocks_heterogeneous)]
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
use std::os::fd::{AsFd, AsRawFd as _, OwnedFd};
#[cfg(unix)]
use std::os::unix::ffi::OsStringExt as _;
#[cfg(unix)]
use std::os::unix::net;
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
use std::{env, thread};

#[cfg(unix)]
use futures::FutureExt as _;
use futures::TryStreamExt as _;
#[cfg(target_vendor = "apple")]
use futures::future;
#[cfg(unix)]
use futures::future::{OptionFuture, maybe_done};
#[cfg(unix)]
use itertools::iproduct;
use memchr::memchr_iter;
#[cfg(unix)]
use nix::fcntl::{self, OFlag};
#[cfg(target_vendor = "apple")]
use nix::sys::event::{EvFlags, EventFilter, FilterFlag, KEvent, Kqueue};
#[cfg(unix)]
use nix::sys::signal::{SIGHUP, SIGINT, SIGTERM, SigSet, SigmaskHow, pthread_sigmask};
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
use socket2::{SockRef, Socket};
use thiserror::Error;
#[cfg(unix)]
use tokio::io::AsyncReadExt as _;
use tokio::io::{AsyncRead, AsyncWrite};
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
use tokio_util::io::ReaderStream;
#[cfg(windows)]
use windows::Win32::Foundation::{ERROR_INVALID_PARAMETER, HANDLE, INVALID_HANDLE_VALUE, WAIT_OBJECT_0, WAIT_TIMEOUT, WIN32_ERROR};
#[cfg(windows)]
use windows::Win32::Security::{TOKEN_DUPLICATE, TOKEN_QUERY};
#[cfg(windows)]
use windows::Win32::System::Environment::{CreateEnvironmentBlock, DestroyEnvironmentBlock};
#[cfg(windows)]
use windows::Win32::System::Threading::{
    GetCurrentProcess, INFINITE, OpenProcess, OpenProcessToken, PROCESS_SYNCHRONIZE, RegisterWaitForSingleObject, UnregisterWaitEx, WT_EXECUTEINWAITTHREAD, WT_EXECUTEONLYONCE, WaitForSingleObject,
};
#[cfg(windows)]
use windows::core::{Owned, PCWSTR};

// --- [CONSTANTS] -----------------------------------------------------------------------

pub const TARGET: &str = env!("CARGO_CRATE_NAME");

#[cfg(unix)]
#[expect(unsafe_code, reason = "Initializer section entry runs before main and _exit ends there, so an executable its owner starts as a process group leader serves that role in place of its program")]
#[used]
#[cfg_attr(target_vendor = "apple", unsafe(link_section = "__DATA,__mod_init_func,mod_init_funcs"))]
#[cfg_attr(not(target_vendor = "apple"), unsafe(link_section = ".init_array"))]
static LEADER: extern "C" fn() = {
    extern "C" fn lead() {
        env::vars_os().find_map(|(name, grace)| (name == TARGET).then_some(grace)).into_iter().for_each(|grace| {
            let pause = match (grace.to_str().map(str::parse::<u64>), io::copy(&mut io::stdin(), &mut io::sink())) {
                (Some(Ok(nanos)), Ok(_)) => Duration::from_nanos(nanos),
                (Some(Err(_)) | None, _) | (_, Err(_)) => Duration::ZERO,
            };
            let status = [Signal::TERM, Signal::KILL]
                .map(|signal| {
                    thread::sleep(pause);
                    rustix::process::kill_current_process_group(signal)
                })
                .into_iter()
                .rev()
                .find_map(Result::err)
                .map_or(rustix::process::EXIT_SUCCESS, rustix::io::Errno::raw_os_error);
            unsafe { nix::libc::_exit(status) }
        });
    }
    lead
};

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
    fn end(&mut self) { self.start_kill().unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process group already released")); }
}

impl Drop for Group {
    fn drop(&mut self) { self.end(); }
}

#[cfg(unix)]
#[derive(Debug)]
struct OwnedGroup {
    child: Box<dyn ChildWrapper>,
    leader: Box<dyn ChildWrapper>,
    _parent: io::PipeWriter,
}

#[cfg(unix)]
impl ChildWrapper for OwnedGroup {
    fn inner(&self) -> &dyn ChildWrapper { self.child.as_ref() }

    fn inner_mut(&mut self) -> &mut dyn ChildWrapper { self.child.as_mut() }

    fn into_inner(self: Box<Self>) -> Box<dyn ChildWrapper> { self.child }

    fn start_kill(&mut self) -> io::Result<()> { self.leader.start_kill() }

    fn signal(&self, sig: i32) -> io::Result<()> { self.leader.signal(sig) }
}

#[cfg(windows)]
struct Waiting {
    registration: HANDLE,
    held: ManuallyDrop<(OwnedHandle, Arc<Notify>)>,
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
        Ok(Self { registration, held: ManuallyDrop::new((process, exit)) })
    }
}

#[cfg(windows)]
#[expect(unsafe_code, reason = "Win32 UnregisterWaitEx releases the wait registration before dropping owned handles")]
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
#[expect(unsafe_code, reason = "TIOCNOTTY ioctl releases the controlling terminal through FFI")]
pub fn detach() -> io::Result<()> {
    nix::ioctl_none_bad!(tiocnotty, nix::libc::TIOCNOTTY);
    match fcntl::open("/dev/tty", OFlag::O_RDWR | OFlag::O_NOCTTY | OFlag::O_CLOEXEC, Mode::empty()) {
        Err(nix::errno::Errno::ENXIO) => Ok(()),
        opened => unsafe { tiocnotty(opened?.as_raw_fd()) }.map(drop).map_err(io::Error::from),
    }
}

#[cfg_attr(unix, expect(unsafe_code, reason = "pre_exec blocks the leader's hangup, interrupt, and termination signals between fork and exec"))]
pub fn grouped(command: Command, grace: Duration) -> io::Result<Group> {
    cfg_select! {
        unix => {{
            fn named(path: &Path) -> std::path::Display<'_> { path.file_name().map_or_else(|| path.display(), |name| Path::new(name).display()) }
            let (watch, parent) = io::pipe()?;
            let owner = env::current_exe()?;
            let shielded = [SIGHUP, SIGINT, SIGTERM].into_iter().collect::<SigSet>();
            let leader = CommandWrap::with_new(&owner, |keeper| {
                _ = keeper
                    .arg0(format!("{}: {} process group", named(&owner), named(Path::new(command.as_std().get_program()))))
                    .env(TARGET, grace.as_nanos().saturating_cast::<u64>().to_string())
                    .stdin(watch)
                    .stdout(Stdio::null())
                    .stderr(Stdio::null());
                _ = unsafe { keeper.pre_exec(move || pthread_sigmask(SigmaskHow::SIG_BLOCK, Some(&shielded), None).map_err(io::Error::from)) };
            })
            .wrap(ProcessGroup::leader())
            .spawn()?;
            let group = leader.id().ok_or(io::ErrorKind::NotFound)?;
            let child = CommandWrap::from(command).wrap(KillOnDrop).wrap(ProcessGroup::attach_to(group)).spawn()?.into_inner();
            Ok(Group { inner: Box::new(OwnedGroup { child, leader, _parent: parent }) })
        }}
        windows => {{
            let _: Duration = grace;
            CommandWrap::from(command).wrap(KillOnDrop).wrap(JobObject).spawn().map(|inner| Group { inner })
        }}
    }
}

pub fn spawn(mut command: Command, buffer: NonZero<usize>, grace: Duration) -> Result<(Group, impl AsyncRead + Send + Unpin + 'static, impl AsyncWrite + Send + Unpin + 'static), ProcessError> {
    let program = command.as_std().get_program().to_owned();
    cfg_select! {
        unix =>
            try bikeshed io::Result<_> {
                let (near, far) = net::UnixStream::pair()?;
                iproduct!([&near, &far], [Socket::set_send_buffer_size as fn(&Socket, usize) -> io::Result<()>, Socket::set_recv_buffer_size])
                    .try_for_each(|(socket, size)| size(&SockRef::from(socket), buffer.get()))?;
                near.set_nonblocking(true)?;
                let (reader, writer) = UnixStream::from_std(near)?.into_split();
                command.stdin(OwnedFd::from(far.try_clone()?)).stdout(OwnedFd::from(far));
                (grouped(command, grace)?, reader, writer)
            },
        windows =>
            try bikeshed io::Result<_> {
                let _: NonZero<usize> = buffer;
                command.stdin(Stdio::piped()).stdout(Stdio::piped());
                let mut child = grouped(command, grace)?;
                let (reader, writer) = child.stdout().take().zip(child.stdin().take()).ok_or(io::ErrorKind::BrokenPipe)?;
                (child, reader, writer)
            },
    }
    .map_err(|source| ProcessError { program, source })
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
    let (status, read) = tokio::select! {
        status = &mut ended => (status, timeout(grace, reading).await.ok()),
        read = &mut reading => (ended.await, Some(read)),
    };
    Ok((status?, read))
}

pub async fn lines<R>(reader: R, limit: u64, mut each: impl FnMut(&str))
where R: AsyncRead + Unpin {
    let budget = limit.saturating_cast::<usize>();
    let kept = budget.checked_sub(1).map_or(0, |last| last.saturating_add(char::MAX_LEN_UTF8));
    let mut deliver = |bytes: &[u8]| {
        let bounded = &bytes[..bytes.len().min(kept)];
        (!bounded.is_empty()).then(|| {
            let text = String::from_utf8_lossy(bounded.strip_suffix(b"\n").map_or(bounded, |text| text.strip_suffix(b"\r").unwrap_or(text)));
            each(text.split_at(text.floor_char_boundary(budget)).0);
        });
    };
    ReaderStream::new(reader)
        .try_fold(Vec::new(), |mut line, chunk| {
            iter::chain([0], memchr_iter(b'\n', &chunk).map(|newline| newline + 1)).chain([chunk.len()]).map_windows(|&[start, end]| &chunk[start..end]).for_each(|part| {
                let bounded = &part[..part.len().min(kept.saturating_sub(line.len()))];
                match (line.is_empty(), part.last()) {
                    (true, Some(b'\n')) => deliver(part),
                    (_, Some(b'\n')) => {
                        line.extend_from_slice(bounded);
                        deliver(&line);
                        line.clear();
                    }
                    (..) => line.extend_from_slice(bounded),
                }
            });
            core::future::ready(Ok(line))
        })
        .await
        .map_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process output unreadable"), |line| deliver(&line));
}

#[cfg(unix)]
pub fn standard() -> io::Result<(impl AsyncRead + Send + Unpin + 'static, impl AsyncWrite + Send + Unpin + 'static)> {
    fn attached<P, B>(descriptor: impl AsFd, piped: impl FnOnce(OwnedFd) -> io::Result<P>, blocking: B) -> io::Result<Either<UnixStream, Either<P, B>>> {
        let held = descriptor.as_fd().try_clone_to_owned()?;
        match FileType::from_raw_mode(fstat(&held)?.st_mode) {
            FileType::Socket => {
                let socket = net::UnixStream::from(held);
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
            let opened = unsafe { OpenProcess(PROCESS_SYNCHRONIZE, false, pid.get()) }.map(|handle| unsafe { OwnedHandle::from_raw_handle(handle.0) });
            let state = opened.as_ref().ok().map(|process| unsafe { WaitForSingleObject(HANDLE(process.as_raw_handle()), 0) });
            match (opened, state) {
                (Err(error), _) if WIN32_ERROR::from_error(&error) == Some(ERROR_INVALID_PARAMETER) => Ok(()),
                (Err(error), _) => Err(error.into()),
                (Ok(_), Some(WAIT_OBJECT_0)) => Ok(()),
                (Ok(process), Some(WAIT_TIMEOUT)) => {
                    Waiting::register(process)?.held.1.notified().await;
                    Ok(())
                }
                (Ok(_), _) => Err(io::Error::last_os_error()),
            }
        }}
        _ => {{
            #[cfg(target_vendor = "apple")]
            let queue = Kqueue::new()?;
            let watched = cfg_select! {
                target_vendor = "apple" => match queue.kevent(
                    &[KEvent::new(pid.get().try_into().map_err(io::Error::other)?, EventFilter::EVFILT_PROC, EvFlags::EV_ADD | EvFlags::EV_ONESHOT, FilterFlag::NOTE_EXIT, 0, 0)],
                    &mut [],
                    None,
                ) {
                    Err(nix::errno::Errno::ESRCH) => None,
                    registered => {
                        registered?;
                        Some(OwnedFd::from(queue))
                    }
                },
                _ => match rustix::process::pidfd_open(rustix::process::Pid::from_raw(pid.get().cast_signed()).ok_or(io::ErrorKind::InvalidInput)?, rustix::process::PidfdFlags::empty()) {
                    Err(rustix::io::Errno::SRCH) => None,
                    opened => Some(opened?),
                },
            };
            let registered = watched.map(|watched| unsafe { AsyncFd::register_with_interest(watched, Interest::READABLE) }).transpose()?;
            OptionFuture::from(registered.as_ref().map(AsyncFd::readable)).await.transpose().map(drop)
        }}
    }
}

#[cfg_attr(windows, expect(unsafe_code, reason = "Win32 OpenProcessToken and CreateEnvironmentBlock return raw handles and UTF-16 environment blocks"))]
pub async fn login(directory: &Path, limit: Duration, grace: Duration) -> Result<Vec<(OsString, OsString)>, ProcessError> {
    cfg_select! {
        unix => {{
            let user = Uid::effective();
            let account =
                User::from_uid(user).transpose().unwrap_or(Err(nix::errno::Errno::ENOENT)).map_err(|source| ProcessError { program: format!("user {user}").into(), source: source.into() })?;
            #[cfg(target_vendor = "apple")]
            let printed = async |program: &'static str, arguments: &[&str]| (program, Command::new(program).args(arguments).env_clear().stdin(Stdio::null()).kill_on_drop(true).output().await);
            #[cfg(target_vendor = "apple")]
            let [launchd, temporary] =
                <[_; 2]>::from(future::join(printed("/bin/launchctl", &["print", &format!("gui/{user}")]), printed("/usr/bin/getconf", &["DARWIN_USER_TEMP_DIR"])).await).map(|(program, output)| {
                    output
                        .and_then(|output| output.exit_ok().map_err(io::Error::other))
                        .map(|output| String::from_utf8_lossy_owned(output.stdout))
                        .map_err(|source| ProcessError { program: program.into(), source })
                });
            let session: Vec<(String, String)> = cfg_select! {
                target_vendor = "apple" => launchd?
                    .lines()
                    .map(str::trim)
                    .skip_while(|&line| line != "environment = {")
                    .skip(1)
                    .take_while(|&line| line != "}")
                    .filter_map(|line| line.split_once(" => "))
                    .chain([("TMPDIR", temporary?.trim_end())])
                    .map(|(name, value)| (name.to_owned(), value.to_owned()))
                    .collect(),
                _ => Vec::new(),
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
            let captured = try bikeshed io::Result<Vec<u8>> {
                let mut child = grouped(shell, grace)?;
                let mut stdout = child.stdout().take().ok_or(io::ErrorKind::BrokenPipe)?;
                let mut bytes = Vec::new();
                let mut expiry = pin!(maybe_done(sleep(limit)));
                let reaped = reap(child, grace, expiry.as_mut().map(|()| Duration::ZERO), stdout.read_to_end(&mut bytes)).await;
                expiry.take_output().is_none().ok_or(io::ErrorKind::TimedOut)?;
                let (status, read) = reaped?;
                read.ok_or(io::ErrorKind::TimedOut).map_err(io::Error::from).flatten()?;
                status.exit_ok().map_err(io::Error::other)?;
                bytes.contains(&0).ok_or(io::ErrorKind::InvalidData)?;
                bytes
            }
            .map_err(|source| ProcessError { program: account.shell.into(), source })?;
            Ok(captured
                .split(|&byte| byte == 0)
                .skip(1)
                .filter_map(|entry| entry.split_once(|&byte| byte == b'='))
                .map(|entry| <[_; 2]>::from(entry).map(|text| OsString::from_vec(text.to_vec())).into())
                .collect())
        }}
        windows => {{
            let _: (&Path, Duration) = (directory, grace);
            let read = task::spawn_blocking(|| {
                let (mut token, mut block) = (HANDLE::default(), ptr::null_mut());
                unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY | TOKEN_DUPLICATE, &raw mut token) }?;
                let token = unsafe { Owned::new(token) };
                unsafe { CreateEnvironmentBlock(&raw mut block, Some(*token), false) }?;
                let at = |start: *const u16| unsafe { slice::from_raw_parts(start, PCWSTR(start).len()) };
                let variables = iter::successors(Some(at(block.cast_const().cast())), |held| (!held.is_empty()).then(|| at(unsafe { held.as_ptr_range().end.add(1) })))
                    .filter_map(|entry| entry.split_once(|&unit| unit == u16::from(b'=')))
                    .map(|entry| <[_; 2]>::from(entry).map(OsString::from_wide).into())
                    .collect();
                unsafe { DestroyEnvironmentBlock(block) }?;
                Ok::<_, io::Error>(variables)
            });
            timeout(limit, read)
                .await
                .map(|joined| joined.unwrap_or_else(|failure| panic::resume_unwind(failure.into_panic())))
                .map_err(io::Error::from)
                .flatten()
                .map_err(|source| ProcessError { program: "user".into(), source })
        }}
    }
}
