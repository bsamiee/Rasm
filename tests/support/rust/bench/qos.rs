#[cfg(target_os = "macos")]
use core::cell::Cell;
#[cfg(target_os = "macos")]
use core::ffi::c_void;
#[cfg(target_os = "macos")]
use core::mem::DropGuard;
#[cfg(target_os = "macos")]
use core::ptr::NonNull;
#[cfg(target_os = "macos")]
use std::io;

use crate::BenchError;

// --- [TYPES] ---------------------------------------------------------------------------

#[cfg(target_os = "macos")]
enum Scheduling {
    Requested(libc::qos_class_t, libc::c_int),
    Override(NonNull<c_void>),
}

#[cfg(target_os = "macos")]
impl Scheduling {
    #[expect(unsafe_code, reason = "Restores the calling thread or ends its owned temporary override")]
    fn restore(self) -> io::Result<()> {
        status(match self {
            Self::Requested(class, priority) => unsafe { libc::pthread_set_qos_class_self_np(class, priority) },
            Self::Override(handle) => unsafe { pthread_override_qos_class_end_np(handle.as_ptr()) },
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[cfg(target_os = "macos")]
#[expect(unsafe_code, reason = "The calling thread supplies valid out-parameters to its QoS query and owns any returned override handle")]
pub(crate) fn raised<T>(run: impl FnOnce() -> Result<T, BenchError>) -> Result<T, BenchError> {
    use libc::{QOS_CLASS_UNSPECIFIED, QOS_CLASS_USER_INTERACTIVE};

    let worker = unsafe { libc::pthread_self() };
    let mut class = QOS_CLASS_UNSPECIFIED;
    let mut priority = 0;
    status(unsafe { libc::pthread_get_qos_class_np(worker, &raw mut class, &raw mut priority) })?;
    let saved = match class {
        QOS_CLASS_UNSPECIFIED => {
            let handle = NonNull::new(unsafe { pthread_override_qos_class_start_np(worker, QOS_CLASS_USER_INTERACTIVE, 0) })
                .ok_or_else(|| io::Error::other("could not acquire a benchmark thread QoS override"))?;
            Scheduling::Override(handle)
        }
        requested => {
            status(unsafe { libc::pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) })?;
            Scheduling::Requested(requested, priority)
        }
    };

    let restored = Cell::new(None);
    let scope = DropGuard::new(saved, |context| restored.set(context.restore().err()));
    let result = run();
    drop(scope);
    result.and_then(|value| restored.into_inner().map_or(Ok(value), |error| Err(error.into())))
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn raised<T>(run: impl FnOnce() -> Result<T, BenchError>) -> Result<T, BenchError> { run() }

#[cfg(target_os = "macos")]
fn status(errno: libc::c_int) -> io::Result<()> {
    match errno {
        0 => Ok(()),
        errno => Err(io::Error::from_raw_os_error(errno)),
    }
}

#[cfg(target_os = "macos")]
#[expect(unsafe_code, reason = "The SDK's pthread override handle is opaque and its lifetime is limited to the calling benchmark")]
unsafe extern "C" {
    fn pthread_override_qos_class_start_np(thread: libc::pthread_t, class: libc::qos_class_t, priority: libc::c_int) -> *mut c_void;
    fn pthread_override_qos_class_end_np(handle: *mut c_void) -> libc::c_int;
}
