#![feature(
    control_flow_into_value,
    default_field_values,
    error_reporter,
    fn_delegation,
    lock_value_accessors,
    nonpoison_mutex,
    sync_nonpoison
)]
#![cfg_attr(
    feature = "app",
    feature(associated_type_defaults, deref_patterns, integer_casts, once_cell_try)
)]

use core::future::{Ready, ready};

use futures::stream::{self, PollNext};
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, TryStreamExt as _, future};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::model::ProgressNotificationParam;
use rmcp::service::RequestContext;
use rmcp::{RoleServer, Service};
use tokio::sync::watch;
use tokio_stream::wrappers::WatchStream;
use tokio_util::sync::CancellationToken;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait HubService: Service<RoleServer> {
    fn subscribe(&self, uri: &str) -> Result<impl Future<Output = ()> + Send + 'static, McpError> {
        Err::<Ready<()>, _>(McpError::ResourceNotFound {
            uri: uri.to_owned(),
        })
    }

    fn drain(&self) -> impl Future<Output = ()> + Send {
        ready(())
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

pub const TARGET: &str = env!("CARGO_CRATE_NAME");

#[macro_export]
macro_rules! implementation {
    () => {
        ::rmcp::model::Implementation::new(env!("CARGO_PKG_NAME"), env!("CARGO_PKG_VERSION"))
            .with_description(env!("CARGO_PKG_DESCRIPTION"))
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
        self.0.send_if_modified(|latest| {
            (progress.is_finite() && latest.as_ref().is_none_or(|held| progress > held.progress))
                .then(|| {
                    latest.replace(Update {
                        progress,
                        total,
                        message,
                    })
                })
                .is_some()
        });
    }

    pub fn relay<F>(
        &self,
        context: &RequestContext<RoleServer>,
        call: F,
    ) -> impl Future<Output = F::Output> + Send
    where
        F: Future<Output: Send> + Send,
    {
        let (peer, token, finished) = (
            context.peer.clone(),
            context.meta.get_progress_token(),
            CancellationToken::new(),
        );
        let ending = stream::once(finished.clone().cancelled_owned()).map(|()| None);
        let updates = stream::select_with_strategy(
            WatchStream::new(self.0.subscribe()).map(Some),
            ending,
            |(): &mut ()| PollNext::Left,
        )
        .take_while(|latest| ready(latest.is_some()));
        let notices = updates
            .filter_map(move |latest| ready(latest.flatten().zip(token.clone())))
            .map(
                |(
                    Update {
                        progress,
                        total,
                        message,
                    },
                    token,
                )| {
                    let notice = total.into_iter().fold(
                        ProgressNotificationParam::new(token, progress),
                        ProgressNotificationParam::with_total,
                    );
                    message
                        .into_iter()
                        .fold(notice, ProgressNotificationParam::with_message)
                },
            );
        let sent = notices.map(Ok).try_for_each(move |notice| {
            let peer = peer.clone();
            async move { peer.notify_progress(notice).await }
        });
        let sent = sent.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %std::error::Report::new(error), "progress relay failed"));
        future::join(
            call.inspect(move |_| finished.cancel()),
            context.ct.clone().run_until_cancelled_owned(sent),
        )
        .map(|(output, _)| output)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn uses_legacy_lifecycle(context: &RequestContext<RoleServer>) -> bool {
    context
        .protocol_version()
        .is_none_or(|version| version.has_initialize())
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[cfg(feature = "app")]
mod app;
mod error;
mod handles;
mod report;
mod shared;
mod telemetry;

// --- [EXPORTS] -------------------------------------------------------------------------

#[cfg(feature = "app")]
pub use app::{
    CompletionRouter, DeclarationError, Router, RouterError, Routers, Server, Settings,
    resources::{IntoResourceContents, ResourceRouter},
    tools::{Elicitation, Violation},
};
#[cfg(feature = "stdio")]
pub use error::{Attachment, StdioError};
pub use error::{McpError, Next, Remedy, ToolError, fail, refuse};
pub use handles::{Ending, Handle, HandleError, Handles};
pub use report::{Call, Report, Row};
pub use shared::{Connection, Hub, resync};
