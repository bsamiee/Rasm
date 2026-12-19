use core::future::ready;
use core::pin::pin;
use core::time::Duration;

use futures::future::Either;
use futures::stream::{self, PollNext};
use futures::{StreamExt as _, TryFutureExt as _, TryStreamExt as _};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::RoleServer;
use rmcp::model::{ProgressNotificationParam, ProgressToken};
use rmcp::service::RequestContext;
use tokio::sync::watch;
use tokio::time;
use tokio_stream::wrappers::WatchStream;
use tokio_util::sync::CancellationToken;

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
    #[cfg(feature = "routing")]
    pub(crate) fn messages(&self) -> impl futures::Stream<Item = String> + Send + 'static { WatchStream::new(self.0.subscribe()).filter_map(|latest| ready(latest.and_then(|update| update.message))) }

    pub fn report(&self, progress: f64, total: Option<f64>, message: Option<String>) {
        self.0.send_if_modified(|latest| match latest {
            Some(held) if held.progress >= progress => false,
            latest if progress.is_finite() => {
                *latest = Some(Update { progress, total, message });
                true
            }
            _ => false,
        });
    }

    pub fn relay<F>(&self, context: &RequestContext<RoleServer>, call: F) -> impl Future<Output = F::Output> + Send
    where F: Future<Output: Send> + Send {
        let deliver = |token: ProgressToken, operation: F| {
            let (peer, finished) = (context.peer.clone(), CancellationToken::new());
            let ending = stream::once(finished.clone().cancelled_owned()).map(|()| None);
            let updates = WatchStream::new(self.0.subscribe()).filter_map(ready).map(Some);
            let notices = stream::select_with_strategy(updates, ending, |(): &mut ()| PollNext::Left).take_while(|latest| ready(latest.is_some())).filter_map(ready);
            let notifications = async move {
                let notify = |Update { progress, total, message }| {
                    let mut notice = ProgressNotificationParam::new(token.clone(), progress);
                    (notice.total, notice.message) = (total, message);
                    peer.notify_progress(notice)
                };
                notices.map(Ok).try_for_each(notify).unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %std::error::Report::new(error), "progress relay failed")).await;
            };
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
