#[cfg(feature = "stream")]
use core::num::NonZero;
#[cfg(feature = "stream")]
use std::sync::Arc;

#[cfg(feature = "stream")]
use futures_core::stream::{FusedStream, Stream};
#[cfg(feature = "stream")]
use futures_util::StreamExt as _;
#[cfg(feature = "stream")]
use futures_util::future::Either;
#[cfg(feature = "stream")]
use tokio::task::spawn_blocking;
#[cfg(feature = "stream")]
use tokio_util::task::AbortOnDropHandle;
use typst::diag::{At as _, Warned};
use typst::foundations::{Bytes, Content, Output};
use typst_syntax::Span;

use super::sources::Observations;
use crate::compilation::{compile, virtual_file};
use crate::diagnostics::typst_error;
use crate::files::Storage;
use crate::{Change, Document, Project, Sources, TypstError};

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<F: Storage> Project<F> {
    pub fn compile<T: Output>(&self) -> Result<Document<T>, TypstError> {
        let (world, result) = self.observed();
        Document::new(world, result)
    }

    pub fn compose<T: Output>(&self, body: Content) -> Result<Document<T>, TypstError> {
        let file = virtual_file(self.main, "<document>").at(Span::detached()).map_err(|errors| typst_error(Some(self), &errors))?;
        let mut project = self.editor();
        project.main = file;
        project.set_system("body", body);
        project.revise([Change::Write { file, bytes: Some(Bytes::from_string("#sys.body")) }])?;
        project.compile()
    }

    pub(crate) fn observed<T: Output>(&self) -> (Project<Sources>, Result<Warned<T>, TypstError>) {
        let observed = self.with_storage(Observations::new(&self.files, self.main));
        let result = compile(&observed);
        (observed.map_storage(Observations::finish), result)
    }

    pub fn records<T: Output, R>(
        &self, mut configure: impl FnMut(&mut Project<&F>, &R) -> Result<(), TypstError>,
    ) -> impl FnMut(R) -> (R, Result<Document<T>, TypstError>) {
        move |record| {
            let result = self.configured(|project| configure(project, &record)).and_then(|project| project.compile());
            (record, result)
        }
    }

    fn configured(&self, configure: impl FnOnce(&mut Project<&F>) -> Result<(), TypstError>) -> Result<Project<&F>, TypstError> {
        let mut project = self.borrowed();
        configure(&mut project)?;
        Ok(project)
    }
}

// --- [STREAMING] -----------------------------------------------------------------------

#[cfg(feature = "stream")]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Delivery {
    Ordered(NonZero<usize>),
    Ready(NonZero<usize>),
}

#[cfg(feature = "stream")]
impl<F: Storage + 'static> Project<F> {
    pub async fn compile_async<T: Output + Send>(
        self: Arc<Self>, configure: impl FnOnce(&mut Project<&F>) -> Result<(), TypstError> + Send + 'static,
    ) -> Result<Document<T>, TypstError> {
        let (project, base) = blocking(move || {
            let project = self.configured(configure)?.map_storage(drop);
            Ok((project, self))
        }).await?;
        base.compile_owned(project).await
    }

    pub fn stream<T, S, P>(
        self: &Arc<Self>, records: S, delivery: Delivery, mut configure: P,
    ) -> impl FusedStream<Item = (S::Item, Result<Document<T>, TypstError>)> + use<F, T, S, P>
    where
        T: Output + Send,
        S: Stream,
        P: FnMut(&mut Project<&F>, &S::Item) -> Result<(), TypstError>,
    {
        let base = self.clone();
        let jobs = records.map(move |record| {
            let work = base.configured(|project| configure(project, &record)).map(|project| base.clone().compile_owned(project.map_storage(drop)));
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

    async fn compile_owned<T: Output + Send>(self: Arc<Self>, project: Project<()>) -> Result<Document<T>, TypstError> {
        blocking(move || project.map_storage(|()| &self.files).compile()).await
    }
}

#[cfg(feature = "stream")]
async fn blocking<T: Send + 'static>(work: impl FnOnce() -> Result<T, TypstError> + Send + 'static) -> Result<T, TypstError> {
    AbortOnDropHandle::new(spawn_blocking(work)).await?
}
