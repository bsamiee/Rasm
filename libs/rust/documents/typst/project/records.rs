#[cfg(feature = "stream")]
use std::sync::Arc;

#[cfg(feature = "stream")]
use futures_core::Stream;
#[cfg(feature = "stream")]
use futures_util::StreamExt as _;
#[cfg(feature = "stream")]
use futures_util::future::Either;
use rayon::iter::{IndexedParallelIterator, IntoParallelIterator, ParallelIterator as _};
use serde_core::Serialize;
#[cfg(feature = "stream")]
use tokio::task::spawn_blocking;
#[cfg(feature = "stream")]
use tokio_util::task::AbortOnDropHandle;
use typst::diag::Warned;
use typst::foundations::{Dict, Output};

use super::sources::Observations;
#[cfg(feature = "stream")]
use crate::compilation::Delivery;
use crate::compilation::{compile, input_encoder};
use crate::files::Storage;
use crate::{Document, Project, Sources, TypstError};

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<F: Storage> Project<F> {
    pub fn compile<T: Output>(&self) -> Result<Document<T>, TypstError> {
        let (world, result) = self.observed();
        Document::new(world, result)
    }

    pub(crate) fn observed<T: Output>(&self) -> (Project<Sources>, Result<Warned<T>, TypstError>) {
        let observed = self.with_storage(Observations::new(&self.files));
        let result = compile(&observed);
        (observed.map_storage(Observations::finish), result)
    }

    // --- [RECORDS]

    pub fn compile_records<T, I>(&self, records: I) -> impl IndexedParallelIterator<Item = (I::Item, Result<Document<T>, TypstError>)>
    where
        T: Output + Send,
        I: IntoParallelIterator<Item: Serialize, Iter: IndexedParallelIterator>,
    {
        self.records(records.into_par_iter().map_init(input_encoder, |encode, record| {
            let inputs = encode(&record);
            (record, inputs)
        }))
    }

    pub fn compile_records_with<T, I>(
        &self, records: I, inputs: impl Fn(&I::Item) -> Result<Dict, TypstError> + Send + Sync,
    ) -> impl IndexedParallelIterator<Item = (I::Item, Result<Document<T>, TypstError>)>
    where
        T: Output + Send,
        I: IntoParallelIterator<Iter: IndexedParallelIterator>,
    {
        self.records(records.into_par_iter().map(move |record| {
            let inputs = inputs(&record);
            (record, inputs)
        }))
    }

    fn records<T, R>(
        &self, records: impl IndexedParallelIterator<Item = (R, Result<Dict, TypstError>)>,
    ) -> impl IndexedParallelIterator<Item = (R, Result<Document<T>, TypstError>)>
    where T: Output + Send, R: Send {
        records.map_init(|| self.borrowed(), |project, (record, inputs)| {
            (record, inputs.and_then(|inputs| {
                project.replace_inputs(inputs);
                project.compile()
            }))
        })
    }
}

// --- [STREAMING] -----------------------------------------------------------------------

#[cfg(feature = "stream")]
impl<F: Storage + 'static> Project<F> {
    pub async fn compile_async<T>(self: Arc<Self>, inputs: impl FnOnce() -> Result<Dict, TypstError> + Send + 'static) -> Result<Document<T>, TypstError>
    where T: Output + Send {
        let inputs = blocking(inputs).await?;
        blocking(move || self.with_inputs(inputs).compile()).await
    }

    pub fn stream<T, S>(self: &Arc<Self>, records: S, delivery: Delivery) -> impl Stream<Item = (S::Item, Result<Document<T>, TypstError>)> + use<F, T, S>
    where
        T: Output + Send,
        S: Stream<Item: Serialize>,
    {
        self.stream_with(records, delivery, input_encoder())
    }

    pub fn stream_with<T, S, P>(self: &Arc<Self>, records: S, delivery: Delivery, mut inputs: P) -> impl Stream<Item = (S::Item, Result<Document<T>, TypstError>)> + use<F, T, S, P>
    where
        T: Output + Send,
        S: Stream,
        P: FnMut(&S::Item) -> Result<Dict, TypstError>,
    {
        let project = self.clone();
        let jobs = records.map(move |record| {
            let work = inputs(&record).map(|inputs| {
                let project = project.clone();
                blocking(move || project.with_inputs(inputs).compile())
            });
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
}

#[cfg(feature = "stream")]
async fn blocking<T: Send + 'static>(work: impl FnOnce() -> Result<T, TypstError> + Send + 'static) -> Result<T, TypstError> {
    AbortOnDropHandle::new(spawn_blocking(work)).await?
}
