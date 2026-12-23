use core::num::NonZero;
use core::ops::{ControlFlow, Deref, DerefMut};
use core::pin::{Pin, pin};
use core::str;
use core::task::{Poll, ready};
use core::time::Duration;
use std::error::Report;
use std::ffi::OsString;
use std::io;
#[cfg(unix)]
use std::os::fd::OwnedFd;
#[cfg(unix)]
use std::os::unix::net;
#[cfg(unix)]
use std::path::Path;
use std::process::{ExitStatus, Stdio};
#[cfg(unix)]
use std::{env, thread};

use bstr::ByteSlice as _;
use futures::{StreamExt as _, stream};
#[cfg(unix)]
use nix::sys::signal::{SIGHUP, SIGINT, SIGTERM, SigSet, SigmaskHow, Signal, killpg, pthread_sigmask};
#[cfg(unix)]
use nix::unistd::Pid;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use process_wrap::tokio::ChildWrapper;
#[cfg(windows)]
use process_wrap::tokio::{CommandWrap, JobObject, KillOnDrop};
#[cfg(unix)]
use socket2::SockRef;
use thiserror::Error;
use tokio::io::{AsyncBufRead as _, AsyncRead, AsyncWrite, BufReader};
#[cfg(unix)]
use tokio::net::UnixStream;
#[cfg(unix)]
use tokio::process::Child;
use tokio::process::Command;
use tokio::time::error::Elapsed;
use tokio::time::timeout;

// --- [MODULES] -------------------------------------------------------------------------

pub mod environment;
#[cfg(any(target_vendor = "apple", target_os = "linux", windows))]
mod watch;

// --- [VALUES] --------------------------------------------------------------------------

pub const TARGET: &str = module_path!();

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Error)]
#[error("{} failed", program.display())]
pub struct ProgramError {
    pub program: OsString,
    pub source: io::Error,
}

#[derive(Debug)]
pub struct Group {
    #[cfg(unix)]
    inner: OwnedGroup,
    #[cfg(windows)]
    inner: Box<dyn ChildWrapper>,
}

impl Group {
    #[cfg_attr(unix, expect(unsafe_code, reason = "pre_exec blocks the leader's hangup, interrupt, and termination signals between fork and exec"))]
    #[cfg_attr(unix, expect(clippy::disallowed_methods, reason = "Dropping `Group` ends every process of the group"))]
    pub fn spawn(command: Command, grace: Duration) -> io::Result<Self> {
        cfg_select! {
            unix => {{
                fn named(path: &Path) -> std::path::Display<'_> { path.file_name().map_or_else(|| path.display(), |name| Path::new(name).display()) }
                let (watch, parent) = io::pipe()?;
                let owner = env::current_exe()?;
                let shielded = [SIGHUP, SIGINT, SIGTERM].into_iter().collect::<SigSet>();
                let mut keeper = Command::new(&owner);
                keeper
                    .arg0(format!("{}: {} process group", named(&owner), named(Path::new(command.as_std().get_program()))))
                    .env(TARGET, grace.as_nanos().saturating_cast::<u64>().to_string())
                    .stdin(watch)
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .process_group(0);
                _ = unsafe { keeper.pre_exec(move || pthread_sigmask(SigmaskHow::SIG_BLOCK, Some(&shielded), None).map_err(io::Error::from)) };
                let leader = keeper.spawn()?;
                let group = leader.id().and_then(|id| i32::try_from(id).ok()).ok_or(io::ErrorKind::NotFound)?;
                let mut command = command;
                let child = command.process_group(group).kill_on_drop(true).spawn()?;
                Ok(Self { inner: OwnedGroup { child, leader, group: Pid::from_raw(group), parent: Some(parent) } })
            }}
            windows => {{
                let _: Duration = grace;
                CommandWrap::from(command).wrap(KillOnDrop).wrap(JobObject).spawn().map(|inner| Self { inner })
            }}
        }
    }

    pub fn connected(mut command: Command, buffer: NonZero<usize>, grace: Duration) -> Result<(Self, impl AsyncRead + Send + Unpin + 'static, impl AsyncWrite + Send + Unpin + 'static), ProgramError> {
        let program = command.as_std().get_program().to_owned();
        cfg_select! {
            unix =>
                try bikeshed io::Result<_> {
                    let (near, far) = net::UnixStream::pair()?;
                    [&near, &far].into_iter().try_for_each(|socket| {
                        let socket = SockRef::from(socket);
                        socket.set_send_buffer_size(buffer.get())?;
                        socket.set_recv_buffer_size(buffer.get())
                    })?;
                    near.set_nonblocking(true)?;
                    let (reader, writer) = UnixStream::from_std(near)?.into_split();
                    command.stdin(OwnedFd::from(far.try_clone()?)).stdout(OwnedFd::from(far));
                    (Self::spawn(command, grace)?, reader, writer)
                },
            windows =>
                try bikeshed io::Result<_> {
                    let _: NonZero<usize> = buffer;
                    command.stdin(Stdio::piped()).stdout(Stdio::piped());
                    let mut child = Self::spawn(command, grace)?;
                    let (reader, writer) = child.stdout().take().zip(child.stdin().take()).ok_or(io::ErrorKind::BrokenPipe)?;
                    (child, reader, writer)
                },
        }
        .map_err(|source| ProgramError { program, source })
    }

    pub async fn reap<T>(mut self, grace: Duration, stopping: impl Future<Output = Duration>, reading: impl Future<Output = T>) -> io::Result<(ExitStatus, Option<T>)> {
        let mut reading = pin!(reading);
        let mut ended = pin!(async {
            let child = cfg_select! {
                unix => &mut self.inner.child,
                windows => self.inner.as_mut(),
            };
            let exited = tokio::select! {
                biased;
                exited = child.wait() => Ok(exited),
                limit = stopping => timeout(limit, child.wait()).await,
            };
            #[cfg(unix)]
            let exited = match exited {
                Err(Elapsed { .. }) => {
                    self.signal(rustix::process::Signal::TERM.as_raw())?;
                    timeout(grace, self.inner.child.wait()).await
                }
                exited => exited,
            };
            reported(self.start_kill());
            let terminated = cfg_select! {
                unix => &mut self.inner.child,
                windows => self.inner.as_mut(),
            };
            let status = async {
                match exited {
                    Ok(status) => status,
                    Err(Elapsed { .. }) => timeout(grace, terminated.wait()).await?,
                }
            };
            cfg_select! {
                unix => {{
                    let (status, leader) = tokio::join!(status, timeout(grace, self.inner.leader.wait()));
                    status.and_then(|status| leader?.map(|_| status))
                }}
                windows => status.await,
            }
        });

        let (status, read) = tokio::select! {
            status = &mut ended => (status, timeout(grace, reading).await.ok()),
            read = &mut reading => (ended.await, Some(read)),
        };
        Ok((status?, read))
    }
}

impl Deref for Group {
    type Target = dyn ChildWrapper;

    fn deref(&self) -> &Self::Target {
        cfg_select! {
            unix => &self.inner,
            windows => self.inner.as_ref(),
        }
    }
}

impl DerefMut for Group {
    fn deref_mut(&mut self) -> &mut Self::Target {
        cfg_select! {
            unix => &mut self.inner,
            windows => self.inner.as_mut(),
        }
    }
}

impl Drop for Group {
    fn drop(&mut self) { reported(self.start_kill()); }
}

#[cfg(unix)]
#[derive(Debug)]
struct OwnedGroup {
    child: Child,
    leader: Child,
    group: Pid,
    parent: Option<io::PipeWriter>,
}

#[cfg(unix)]
impl ChildWrapper for OwnedGroup {
    fn inner(&self) -> &dyn ChildWrapper { &self.child }

    fn inner_mut(&mut self) -> &mut dyn ChildWrapper { &mut self.child }

    fn wait(&mut self) -> Pin<Box<dyn Future<Output = io::Result<ExitStatus>> + Send + '_>> { Box::pin(self.child.wait()) }

    fn start_kill(&mut self) -> io::Result<()> {
        match self.parent.take() {
            Some(_parent) => killpg(self.group, Signal::SIGKILL).map_err(io::Error::from),
            None => Ok(()),
        }
    }

    fn signal(&self, sig: i32) -> io::Result<()> { killpg(self.group, Signal::try_from(sig)?).map_err(io::Error::from) }

    fn into_inner(mut self: Box<Self>) -> Box<dyn ChildWrapper> {
        reported(self.start_kill());
        Box::new(self.child)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub async fn lines(input: impl AsyncRead + Unpin, limit: u64, mut each: impl FnMut(&str)) {
    _ = visit_lines(input, limit, |line| {
        each(line);
        ControlFlow::<()>::Continue(())
    })
    .await
    .unwrap_or_else(|error| {
        tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process output unreadable");
        None
    });
}

pub async fn visit_lines<B>(input: impl AsyncRead + Unpin, limit: u64, mut each: impl FnMut(&str) -> ControlFlow<B>) -> io::Result<Option<B>> {
    let budget = limit.saturating_cast::<usize>();
    let kept = budget.checked_sub(1).map_or(0, |last| last.saturating_add(char::MAX_LEN_UTF8));
    let (mut reader, mut carried, mut lossy) = (BufReader::new(input), Vec::new(), String::new());
    let mut emit = |line: &[u8]| match line {
        [] => ControlFlow::Continue(()),
        _ => {
            let bytes = line.strip_suffix(b"\n").map_or(line, |text| text.strip_suffix(b"\r").unwrap_or(text));
            let text = match str::from_utf8(bytes) {
                Ok(text) => text,
                Err(_) => {
                    lossy.clear();
                    bytes.to_str_lossy_into(&mut lossy);
                    &lossy
                }
            };
            each(text.split_at(text.floor_char_boundary(budget)).0)
        }
    };

    stream::poll_fn(|context| match ready!(Pin::new(&mut reader).poll_fill_buf(context)) {
        Err(source) => Poll::Ready(Some(Err(source))),
        Ok([]) => Poll::Ready(emit(&carried).break_value().map(|value| Ok(Some(value)))),
        Ok(chunk) => {
            let result = scan_chunk(chunk, kept, &mut carried, &mut emit);
            let count = chunk.len();
            Pin::new(&mut reader).consume(count);
            Poll::Ready(Some(Ok(result.break_value())))
        }
    })
    .filter_map(|line| core::future::ready(line.transpose()))
    .next()
    .await
    .transpose()
}

fn scan_chunk<B>(chunk: &[u8], kept: usize, carried: &mut Vec<u8>, mut emit: impl FnMut(&[u8]) -> ControlFlow<B>) -> ControlFlow<B> {
    chunk.lines_with_terminator().try_for_each(|part| {
        let bounded = &part[..part.len().min(kept.saturating_sub(carried.len()))];
        match part {
            [.., b'\n'] if carried.is_empty() => emit(bounded),
            [.., b'\n'] => {
                carried.extend_from_slice(bounded);
                let result = emit(carried);
                carried.clear();
                result
            }
            _ => {
                carried.extend_from_slice(bounded);
                ControlFlow::Continue(())
            }
        }
    })
}

fn reported(outcome: io::Result<()>) { outcome.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "cannot release process group")); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#[cfg(unix)]
#[expect(unsafe_code, reason = "Initializer section entry runs before main and _exit ends there, so an executable its owner starts as a process group leader serves that role in place of its program")]
#[used]
#[cfg_attr(target_vendor = "apple", unsafe(link_section = "__DATA,__mod_init_func,mod_init_funcs"))]
#[cfg_attr(not(target_vendor = "apple"), unsafe(link_section = ".init_array"))]
static LEADER: extern "C" fn() = {
    extern "C" fn lead() {
        #[expect(clippy::disallowed_methods, reason = "Runs before `main`, where no argument parser holds the variable")]
        env::var_os(TARGET).into_iter().for_each(|grace| {
            let pause = match (grace.to_str().map(str::parse::<u64>), io::copy(&mut io::stdin(), &mut io::sink())) {
                (Some(Ok(nanos)), Ok(_)) => Duration::from_nanos(nanos),
                (Some(Err(_)) | None, _) | (_, Err(_)) => Duration::ZERO,
            };
            let signal = |signal| {
                thread::sleep(pause);
                rustix::process::kill_current_process_group(signal)
            };
            let terminated = signal(rustix::process::Signal::TERM);
            let status = signal(rustix::process::Signal::KILL).and(terminated).err().map_or(rustix::process::EXIT_SUCCESS, rustix::io::Errno::raw_os_error);
            unsafe { nix::libc::_exit(status) }
        });
    }
    lead
};

// --- [EXPORTS] -------------------------------------------------------------------------

#[cfg(any(target_vendor = "apple", target_os = "linux", windows))]
pub use watch::exited;
