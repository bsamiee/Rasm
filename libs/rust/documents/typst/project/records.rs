use core::num::NonZero;
use std::sync::Arc;

use futures_core::stream::{FusedStream, Stream};
use futures_util::StreamExt as _;
use futures_util::future::Either;
use tokio::task::spawn_blocking;
use tokio_util::task::AbortOnDropHandle;
use typst::foundations::Output;

use crate::files::Storage;
use crate::{Document, Editor, Project, TypstError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Delivery {
    Ordered(NonZero<usize>),
    Ready(NonZero<usize>),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<F: Storage + 'static> Project<F> {
    pub async fn compile_async<T>(self: Arc<Self>, configure: impl FnOnce(&mut Project<Editor<&F>>) -> Result<(), TypstError> + Send + 'static) -> Result<Document<T>, TypstError>
    where T: Output + Send {
        blocking(move || self.configured(configure).map(|project| self.job(project))).await?.await
    }

    pub fn stream<T, S, P>(self: &Arc<Self>, records: S, delivery: Delivery, mut configure: P) -> impl FusedStream<Item = (S::Item, Result<Document<T>, TypstError>)> + use<F, T, S, P>
    where
        T: Output + Send,
        S: Stream,
        P: FnMut(&mut Project<Editor<&F>>, &S::Item) -> Result<(), TypstError>,
    {
        let base = self.clone();
        let jobs = records.map(move |record| {
            let work = base.configured(|project| configure(project, &record)).map(|project| base.job(project));
            async move {
                let result = match work {
                    Ok(compile) => compile.await,
                    Err(error) => Err(error),
                };
                (record, result)
            }
        });
        match delivery {
            Delivery::Ordered(limit) => Either::Left(jobs.buffered(limit.get())),
            Delivery::Ready(limit) => Either::Right(jobs.buffer_unordered(limit.get())),
        }
    }

    fn job<T>(self: &Arc<Self>, project: Project<Editor<&F>>) -> impl Future<Output = Result<Document<T>, TypstError>> + use<F, T>
    where T: Output + Send {
        let project = project.map_storage(|editor| editor.with_base(()));
        let base = self.clone();
        blocking(move || project.map_storage(|editor| editor.with_base(&base.files)).compile())
    }
}

async fn blocking<T>(work: impl FnOnce() -> Result<T, TypstError> + Send + 'static) -> Result<T, TypstError>
where T: Send + 'static {
    AbortOnDropHandle::new(spawn_blocking(work)).await?
}
