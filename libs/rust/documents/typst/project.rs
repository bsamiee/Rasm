use core::ops::{Deref, DerefMut};
use std::error::Report;
use std::sync::Arc;

use jiff::tz::Offset;
use jiff::{SignedDuration, ZonedDateTime};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rayon::iter::{IntoParallelIterator, ParallelIterator as _};
use serde_core::Serialize;
use typst::foundations::{Binding, Bytes, Datetime, Dict, Duration, Output, sys};
use typst::text::{Font, FontBook};
use typst::{Features, Library, LibraryExt as _, World};
use typst_kit::diagnostics::DiagnosticWorld;
use typst_kit::files::{FileLoader, FileStore};
use typst_kit::fonts::FontStore;
use typst_library::diag::{FileResult, Warned};
use typst_syntax::{FileId, RootedPath, Source, VirtualPath, VirtualRoot};
use typst_utils::LazyHash;

use crate::TypstError;
use crate::compilation::{compile, transfer};
use crate::files::Files;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(derive_more::Debug)]
pub struct Project<F = Box<FileStore<Files>>> {
    library: LazyHash<Library>,
    #[debug(skip)]
    pub fonts: Arc<FontStore>,

    #[debug(skip)]
    pub files: F,
    pub main: FileId,

    pub now: ZonedDateTime,
}

impl<L> Project<Box<FileStore<L>>>
where L: FileLoader
{
    pub fn new<I>(inputs: &I, features: Features, fonts: Arc<FontStore>, files: L, main: VirtualPath, now: ZonedDateTime) -> Result<Self, TypstError>
    where I: Serialize + ?Sized {
        let library = Library::builder().with_inputs(transfer(inputs, &mut Vec::new(), None)?).with_features(features).build();
        Ok(Self::from_library(library, fonts, files, RootedPath::new(VirtualRoot::Project, main).intern(), now))
    }

    #[must_use]
    pub fn from_library(library: Library, fonts: Arc<FontStore>, files: L, main: FileId, now: ZonedDateTime) -> Self {
        Self { library: LazyHash::new(library), fonts, files: Box::new(FileStore::new(files)), main, now }
    }
}

impl<F> Project<F> {
    pub fn revise_files<L>(&mut self, edit: impl FnOnce(&mut L))
    where
        F: DerefMut<Target = FileStore<L>>,
        L: FileLoader,
    {
        edit(self.files.loader_mut());
        self.files.reset();
    }

    pub fn set_inputs<I>(&mut self, inputs: &I) -> Result<(), TypstError>
    where I: Serialize + ?Sized {
        transfer(inputs, &mut Vec::new(), None).map(|inputs| set_inputs(&mut self.library, inputs))
    }
}

impl<F, L> Project<F>
where
    F: Deref<Target = FileStore<L>> + Send + Sync,
    L: FileLoader + Sync,
{
    #[must_use]
    pub fn with_inputs(&self, inputs: Dict) -> Project<&FileStore<L>> {
        let mut project = self.borrowed();
        set_inputs(&mut project.library, inputs);
        project
    }

    fn borrowed(&self) -> Project<&FileStore<L>> { Project { library: self.library.clone(), fonts: self.fonts.clone(), files: &self.files, main: self.main, now: self.now.clone() } }

    pub fn compile_records<T, I>(&self, records: I) -> Vec<Result<Warned<T>, TypstError>>
    where
        T: Output + Send,
        I: IntoParallelIterator<Item: Serialize>,
    {
        records
            .into_par_iter()
            .map_init(
                || (Vec::new(), self.borrowed()),
                |(encoded, world), record| {
                    set_inputs(&mut world.library, transfer(&record, encoded, None)?);
                    compile(world)
                },
            )
            .collect()
    }
}

impl<F, L> World for Project<F>
where
    F: Deref<Target = FileStore<L>> + Send + Sync,
    L: FileLoader,
{
    fn library(&self) -> &LazyHash<Library> { &self.library }

    fn book(&self) -> &LazyHash<FontBook> { self.fonts.book() }

    fn main(&self) -> FileId { self.main }

    fn source(&self, id: FileId) -> FileResult<Source> { self.files.source(id) }

    fn file(&self, id: FileId) -> FileResult<Bytes> { self.files.file(id) }

    fn font(&self, index: usize) -> Option<Font> { self.fonts.font(index) }

    fn today(&self, offset: Option<Duration>) -> Option<Datetime> {
        offset
            .map_or(Ok(self.now.date()), |shift| {
                SignedDuration::try_from_secs_f64(shift.seconds()).and_then(|span| self.now.timestamp().checked_add(span)).map(|instant| Offset::UTC.to_datetime(instant).date())
            })
            .inspect_err(|error| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), "today offset refused"))
            .ok()
            .and_then(|date| Datetime::from_ymd(i32::from(date.year()), date.month().cast_unsigned(), date.day().cast_unsigned()))
    }
}

impl<F, L> DiagnosticWorld for Project<F>
where
    F: Deref<Target = FileStore<L>> + Send + Sync,
    L: FileLoader,
{
    fn name(&self, id: FileId) -> String {
        match id.root() {
            VirtualRoot::Project => id.vpath().get_without_slash().to_owned(),
            VirtualRoot::Package(spec) => format!("{spec}{}", id.vpath().get_with_slash()),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn set_inputs(library: &mut Library, inputs: Dict) {
    let system = sys::module(inputs.clone());
    match system.name().cloned() {
        Some(name) => {
            library.global.scope_mut().bind(name, Binding::detached(system));
            library.std = Binding::detached(library.global.clone());
        }
        None => *library = Library::builder().with_inputs(inputs).with_features(library.features.clone()).build(),
    }
}
