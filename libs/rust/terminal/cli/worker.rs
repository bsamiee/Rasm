use std::panic;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) async fn blocking<T>(effect: impl FnOnce() -> T + Send + 'static) -> T
where T: Send + 'static {
    tokio::task::spawn_blocking(effect).await.unwrap_or_else(|failure| panic::resume_unwind(failure.into_panic()))
}
