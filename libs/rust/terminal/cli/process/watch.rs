#[cfg(windows)]
use core::ffi::c_void;
#[cfg(windows)]
use core::mem::ManuallyDrop;
use core::num::NonZero;
#[cfg(windows)]
use std::error::Report;
use std::io;
#[cfg(unix)]
use std::os::fd::AsFd as _;
#[cfg(target_vendor = "apple")]
use std::os::fd::OwnedFd;
#[cfg(windows)]
use std::os::windows::io::{AsRawHandle as _, FromRawHandle as _, OwnedHandle};
#[cfg(windows)]
use std::sync::Arc;

#[cfg(unix)]
use futures::future::OptionFuture;
#[cfg(unix)]
use nix::poll::{PollFd, PollFlags, PollTimeout, poll};
#[cfg(target_vendor = "apple")]
use nix::sys::event::{EvFlags, EventFilter, FilterFlag, KEvent, Kqueue};
#[cfg(windows)]
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
#[cfg(unix)]
use tokio::io::{Interest, unix::AsyncFd};
#[cfg(windows)]
use tokio::sync::Notify;
#[cfg(windows)]
use windows::Win32::Foundation::{ERROR_INVALID_PARAMETER, HANDLE, INVALID_HANDLE_VALUE, WAIT_OBJECT_0, WAIT_TIMEOUT, WIN32_ERROR};
#[cfg(windows)]
use windows::Win32::System::Threading::{INFINITE, OpenProcess, PROCESS_SYNCHRONIZE, RegisterWaitForSingleObject, UnregisterWaitEx, WT_EXECUTEINWAITTHREAD, WT_EXECUTEONLYONCE, WaitForSingleObject};

// --- [TYPES] ---------------------------------------------------------------------------

#[cfg(windows)]
struct Waiting {
    registration: HANDLE,
    held: ManuallyDrop<(OwnedHandle, Arc<Notify>)>,
}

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
#[expect(unsafe_code, reason = "Win32 wait registration handle crosses threads with its owned process and signal")]
unsafe impl Send for Waiting {}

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

#[expect(unsafe_code, reason = "OS process-exit wait registers an owned kqueue/pidfd with tokio AsyncFd or opens a Win32 process handle")]
pub async fn exited(pid: NonZero<u32>) -> io::Result<()> {
    cfg_select! {
        windows => {{
            match unsafe { OpenProcess(PROCESS_SYNCHRONIZE, false, pid.get()) } {
                Err(error) if WIN32_ERROR::from_error(&error) == Some(ERROR_INVALID_PARAMETER) => Ok(()),
                Err(error) => Err(error.into()),
                Ok(handle) => {
                    let process = unsafe { OwnedHandle::from_raw_handle(handle.0) };
                    match unsafe { WaitForSingleObject(HANDLE(process.as_raw_handle()), 0) } {
                        WAIT_OBJECT_0 => Ok(()),
                        WAIT_TIMEOUT => {
                            let wait = Waiting::register(process)?;
                            wait.held.1.notified().await;
                            Ok(())
                        }
                        _ => Err(io::Error::last_os_error()),
                    }
                }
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
                _ => match rustix::process::pidfd_open(
                    rustix::process::Pid::from_raw(pid.get().try_into().map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?).ok_or(io::ErrorKind::InvalidInput)?,
                    rustix::process::PidfdFlags::empty(),
                ) {
                    Err(rustix::io::Errno::SRCH) => None,
                    opened => Some(opened?),
                },
            };
            let registered = watched.map(|watched| unsafe { AsyncFd::register_with_interest(watched, Interest::READABLE) }).transpose()?;

            OptionFuture::from(registered.as_ref().map(async |ready| {
                ready
                    .async_io(Interest::READABLE, |fd| {
                        let mut state = [PollFd::new(fd.as_fd(), PollFlags::POLLIN)];
                        poll(&mut state, PollTimeout::ZERO)?;
                        match state[0].revents() {
                            Some(events) if events.intersects(PollFlags::POLLIN | PollFlags::POLLHUP) => Ok(()),
                            Some(events) if !events.is_empty() => Err(io::ErrorKind::InvalidInput.into()),
                            _ => Err(io::ErrorKind::WouldBlock.into()),
                        }
                    })
                    .await
            }))
            .await
            .transpose()
            .map(drop)
        }}
    }
}
