use core::num::NonZero;
use core::ops::{Deref, DerefMut};
use core::pin::{Pin, pin};
#[cfg(unix)]
use core::str;
use core::time::Duration;
use std::error::Report;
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

use futures::FutureExt as _;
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
use tokio::io::{AsyncRead, AsyncWrite};
#[cfg(unix)]
use tokio::net::UnixStream;
#[cfg(unix)]
use tokio::process::Child;
use tokio::process::{ChildStderr, ChildStdin, ChildStdout, Command};
use tokio::time::error::Elapsed;
use tokio::time::timeout;

use crate::ProgramError;

// --- [VALUES] --------------------------------------------------------------------------

#[cfg(unix)]
const LEADER_ENV: &str = module_path!();

// --- [TYPES] ---------------------------------------------------------------------------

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
                    .env(LEADER_ENV, grace.as_nanos().saturating_cast::<u64>().to_string())
                    .stdin(watch)
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .kill_on_drop(true)
                    .process_group(0);
                _ = unsafe { keeper.pre_exec(move || pthread_sigmask(SigmaskHow::SIG_BLOCK, Some(&shielded), None).map_err(io::Error::from)) };
                let leader = keeper.spawn()?;
                let group = leader.id().and_then(u32::checked_cast::<i32>).ok_or(io::ErrorKind::NotFound)?;
                let mut command = command;
                let child = command.process_group(group).kill_on_drop(true).spawn()?;
                Ok(Self { inner: OwnedGroup { child, leader, group: Pid::from_raw(group), parent: Some(parent) } })
            }}
            windows => {{
                _ = grace;
                CommandWrap::from(command).wrap(KillOnDrop).wrap(JobObject).spawn().map(|inner| Self { inner })
            }}
        }
    }

    pub fn piped(mut command: Command, grace: Duration) -> io::Result<(Self, ChildStdin, ChildStdout, ChildStderr)> {
        command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let mut child = Self::spawn(command, grace)?;
        let ((stdin, stdout), stderr) = child.stdin().take().zip(child.stdout().take()).zip(child.stderr().take()).ok_or(io::ErrorKind::BrokenPipe)?;
        Ok((child, stdin, stdout, stderr))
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
                    _ = buffer;
                    command.stdin(Stdio::piped()).stdout(Stdio::piped());
                    let mut child = Self::spawn(command, grace)?;
                    let (reader, writer) = child.stdout().take().zip(child.stdin().take()).ok_or(io::ErrorKind::BrokenPipe)?;
                    (child, reader, writer)
                },
        }
        .map_err(|source| ProgramError { program, source })
    }

    pub async fn reap_after(self, grace: Duration, reading: impl Future<Output = Duration>) -> io::Result<(ExitStatus, Option<Duration>)> {
        let reading = reading.shared();
        self.reap(grace, reading.clone(), reading).await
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
            status = &mut ended => (status, tokio::select! {
                biased;
                value = &mut reading => Some(value),
                () = tokio::time::sleep(grace) => None,
            }),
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

fn reported(outcome: io::Result<()>) { outcome.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "cannot release process group")); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#[cfg(unix)]
#[expect(unsafe_code, reason = "Initializer section entry runs before main and _exit ends there, so an executable its owner starts as a process group leader serves that role in place of its program")]
#[used]
#[cfg_attr(target_vendor = "apple", unsafe(link_section = "__DATA,__mod_init_func,mod_init_funcs"))]
#[cfg_attr(not(target_vendor = "apple"), unsafe(link_section = ".init_array"))]
static LEADER: extern "C" fn() = {
    extern "C" fn lead() {
        env::var_os(LEADER_ENV).into_iter().for_each(|grace| {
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
