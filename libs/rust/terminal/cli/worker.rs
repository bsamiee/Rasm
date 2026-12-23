use core::mem::DropGuard;
use std::panic;

use tokio::task::{self, JoinError};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) async fn blocking<T>(effect: impl FnOnce() -> T + Send + 'static) -> Result<T, JoinError>
where T: Send + 'static {
    let task = task::spawn_blocking(effect);
    let _abort = DropGuard::new(task.abort_handle(), |handle| handle.abort());
    task.await.or_else(|failure| match failure.try_into_panic() {
        Ok(payload) => panic::resume_unwind(payload),
        Err(cancelled) => Err(cancelled),
    })
}
