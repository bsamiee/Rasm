#![feature(control_flow_into_value, default_field_values, error_reporter, fn_delegation, lock_value_accessors, nonpoison_mutex, sync_nonpoison)]
#![cfg_attr(feature = "routing", feature(associated_type_defaults, deref_patterns, integer_casts))]

use core::future::{Ready, ready};
use core::pin::pin;
use core::time::Duration;

use futures::future::Either;
use futures::stream::{self, PollNext};
use futures::{StreamExt as _, TryFutureExt as _, TryStreamExt as _};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::model::{ProgressNotificationParam, ProgressToken};
use rmcp::service::RequestContext;
use rmcp::{RoleServer, Service};
use tokio::sync::watch;
use tokio::time;
use tokio_stream::wrappers::WatchStream;
use tokio_util::sync::CancellationToken;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait HubService: Service<RoleServer> {
    fn subscribe(&self, uri: &str) -> Result<impl Future<Output = ()> + Send + 'static, McpError> { Err::<Ready<()>, _>(McpError::ResourceNotFound { uri: uri.to_owned() }) }

    fn drain(&self) -> impl Future<Output = ()> + Send { ready(()) }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

pub const TARGET: &str = env!("CARGO_CRATE_NAME");

#[macro_export]
macro_rules! implementation {
    () => {
        ::rmcp::model::Implementation::new(env!("CARGO_PKG_NAME"), env!("CARGO_PKG_VERSION")).with_description(env!("CARGO_PKG_DESCRIPTION"))
    };
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Debug)]
struct Update {
    progress: f64,
    total: Option<f64>,
    message: Option<String>,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Clone, Debug, Default)]
pub struct Progress(watch::Sender<Option<Update>>);

impl Progress {
    pub fn report(&self, progress: f64, total: Option<f64>, message: Option<String>) {
        self.0.send_if_modified(|latest| (progress.is_finite() && latest.as_ref().is_none_or(|held| progress > held.progress)).then(|| latest.replace(Update { progress, total, message })).is_some());
    }

    pub fn relay<F>(&self, context: &RequestContext<RoleServer>, call: F) -> impl Future<Output = F::Output> + Send
    where F: Future<Output: Send> + Send {
        let deliver = |token: ProgressToken, operation: F| {
            let (peer, finished) = (context.peer.clone(), CancellationToken::new());
            let ending = stream::once(finished.clone().cancelled_owned()).map(|()| None);
            let updates = WatchStream::new(self.0.subscribe()).filter_map(ready).map(Some);
            let notices = stream::select_with_strategy(updates, ending, |(): &mut ()| PollNext::Left).take_while(|latest| ready(latest.is_some())).filter_map(ready);
            let notify = move |Update { progress, total, message }| {
                let mut notice = ProgressNotificationParam::new(token.clone(), progress);
                (notice.total, notice.message) = (total, message);
                let peer = peer.clone();
                async move { peer.notify_progress(notice).await }
            };
            let notifications = notices.map(Ok).try_for_each(notify).unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %std::error::Report::new(error), "progress relay failed"));
            let cancelled = context.ct.clone();
            async move {
                let mut operation = pin!(operation);
                let mut sending = pin!(cancelled.run_until_cancelled_owned(notifications));
                tokio::select! {
                    biased;
                    output = &mut operation => {
                        finished.cancel();
                        time::timeout(Duration::from_secs(1), sending).await.map_or_else(
                            |error| tracing::debug!({ EXCEPTION_MESSAGE } = %std::error::Report::new(error), "progress relay flush expired"),
                            drop,
                        );
                        output
                    }
                    _ = &mut sending => operation.await,
                }
            }
        };
        match context.meta.get_progress_token() {
            Some(token) => Either::Right(deliver(token, call)),
            None => Either::Left(call),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn uses_legacy_lifecycle(context: &RequestContext<RoleServer>) -> bool { context.protocol_version().is_none_or(|version| version.has_initialize()) }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod errors;
pub mod handles;
#[cfg(feature = "http")]
pub mod http;
mod hub;
pub mod report;
#[cfg(feature = "routing")]
pub mod routing;
mod telemetry;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::McpError;
pub use hub::{Connection, Hub, resync};
