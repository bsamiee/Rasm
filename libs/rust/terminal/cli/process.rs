use core::num::NonZero;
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
use futures::{TryStreamExt as _, stream};
#[cfg(unix)]
use nix::sys::signal::{SIGHUP, SIGINT, SIGTERM, SigSet, SigmaskHow, pthread_sigmask};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
#[cfg(windows)]
use process_wrap::tokio::JobObject;
#[cfg(unix)]
use process_wrap::tokio::ProcessGroup;
use process_wrap::tokio::{ChildWrapper, CommandWrap, KillOnDrop};
#[cfg(unix)]
use rustix::process::Signal;
#[cfg(unix)]
use socket2::SockRef;
use thiserror::Error;
use tokio::io::{AsyncBufRead as _, AsyncRead, AsyncWrite, BufReader};
#[cfg(unix)]
use tokio::net::UnixStream;
use tokio::process::Command;
use tokio::time::error::Elapsed;
use tokio::time::timeout;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub const TARGET: &str = module_path!();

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
            let signal = |signal| {
                thread::sleep(pause);
                rustix::process::kill_current_process_group(signal)
            };
            let terminated = signal(Signal::TERM);
            let status = signal(Signal::KILL).and(terminated).err().map_or(rustix::process::EXIT_SUCCESS, rustix::io::Errno::raw_os_error);
            unsafe { nix::libc::_exit(status) }
        });
    }
    lead
};

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Error)]
#[error("{} failed", program.display())]
pub struct ProgramError {
    pub program: OsString,
    pub source: io::Error,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, derive_more::Deref, derive_more::DerefMut)]
pub struct Group {
    inner: Box<dyn ChildWrapper>,
}

impl Group {
    #[cfg_attr(unix, expect(unsafe_code, reason = "pre_exec blocks the leader's hangup, interrupt, and termination signals between fork and exec"))]
    pub fn spawn(command: Command, grace: Duration) -> io::Result<Self> {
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
                Ok(Self { inner: Box::new(OwnedGroup { child, leader, _parent: parent }) })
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
            let exited = tokio::select! {
                biased;
                exited = self.inner_mut().wait() => Ok(exited),
                limit = stopping => timeout(limit, self.inner_mut().wait()).await,
            };
            #[cfg(unix)]
            let exited = match exited {
                Err(Elapsed { .. }) => {
                    self.signal(Signal::TERM.as_raw())?;
                    timeout(grace, self.inner_mut().wait()).await
                }
                exited => exited,
            };
            self.end();
            match exited {
                Ok(status) => status,
                Err(Elapsed { .. }) => timeout(grace, self.inner_mut().wait()).await?,
            }
        });
        let (status, read) = tokio::select! {
            status = &mut ended => (status, timeout(grace, reading).await.ok()),
            read = &mut reading => (ended.await, Some(read)),
        };
        Ok((status?, read))
    }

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

// --- [OPERATIONS] ----------------------------------------------------------------------

pub async fn lines<R>(input: R, limit: u64, mut each: impl FnMut(&str))
where R: AsyncRead + Unpin {
    let budget = limit.saturating_cast::<usize>();
    let kept = budget.checked_sub(1).map_or(0, |last| last.saturating_add(char::MAX_LEN_UTF8));
    let (mut reader, mut carried, mut lossy) = (BufReader::new(input), Vec::new(), String::new());
    let mut emit = |line: &[u8]| {
        (!line.is_empty()).then(|| {
            let bytes = line.strip_suffix(b"\n").map_or(line, |text| text.strip_suffix(b"\r").unwrap_or(text));
            let text = match str::from_utf8(bytes) {
                Ok(text) => text,
                Err(_) => {
                    lossy.clear();
                    bytes.to_str_lossy_into(&mut lossy);
                    &lossy
                }
            };
            each(text.split_at(text.floor_char_boundary(budget)).0);
        });
    };
    let mut scanned = |chunk: &[u8]| {
        chunk.lines_with_terminator().chain(chunk.is_empty().then_some(&[][..])).for_each(|part| {
            let bounded = &part[..part.len().min(kept.saturating_sub(carried.len()))];
            match part {
                [] | [.., b'\n'] if carried.is_empty() => emit(bounded),
                [] | [.., b'\n'] => {
                    carried.extend_from_slice(bounded);
                    emit(&carried);
                    carried.clear();
                }
                _ => carried.extend_from_slice(bounded),
            }
        });
    };
    stream::poll_fn(|context| {
        let chunk = ready!(Pin::new(&mut reader).poll_fill_buf(context))?;
        scanned(chunk);
        let count = chunk.len();
        Pin::new(&mut reader).consume(count);
        Poll::Ready((count != 0).then_some(Ok::<_, io::Error>(())))
    })
    .try_collect::<()>()
    .await
    .unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process output unreadable"));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod environment;
#[cfg(any(target_vendor = "apple", target_os = "linux", windows))]
mod watch;

// --- [EXPORTS] -------------------------------------------------------------------------

#[cfg(any(target_vendor = "apple", target_os = "linux", windows))]
pub use watch::exited;
