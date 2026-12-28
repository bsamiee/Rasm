use core::fmt;
use core::iter;
#[cfg(feature = "stream")]
use core::num::NonZero;
use std::error::Report;
use std::sync::LazyLock;
use std::sync::nonpoison::Mutex;

use ecow::{EcoString, EcoVec, eco_format};
use opentelemetry_semantic_conventions::attribute::{EXCEPTION_MESSAGE, OTEL_STATUS_CODE};
use rustc_hash::FxHashMap;
use serde_core::Serialize;
use serde_core::de::DeserializeOwned;
use tracing::field::{self, Empty};
use typst::comemo::Track as _;
use typst::engine::Sink;
use typst::foundations::{Bytes, Content, Context, Dict, LocatableSelector, Output, Scope, Selector, StyleChain, Target, TargetElem, Value};
use typst::introspection::{DocumentPosition, EmptyIntrospector, Introspector, Location, MetadataElem};
use typst::routines::SpanMode;
use typst::World;
use typst_kit::diagnostics::DiagnosticWorld;
use typst_library::diag::{At as _, SourceResult, Warned};
use typst_syntax::{FileId, RangeMapper, RootedPath, Span, SyntaxMode};
use validated::Validated;

use crate::diagnostics::{Diagnostic, locations, typst_error};
use crate::{Project, Sources, TypstError};

// --- [VALUES] --------------------------------------------------------------------------

const TYPST_WARNINGS: &str = "typst.warnings";

static EXPRESSION_IDS: LazyLock<Mutex<FxHashMap<RootedPath, FileId>>> = LazyLock::new(Mutex::default);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Evaluation {
    pub value: Value,
    pub warnings: Vec<Diagnostic>,
}

pub struct Expression<'text> {
    pub text: &'text str,
    pub mode: SyntaxMode = SyntaxMode::Code,
    pub scope: Option<Scope> = None,
    pub spans: Option<SpanMode<'text>> = None,
}

impl fmt::Debug for Expression<'_> {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("Expression").field("text", &self.text).field("mode", &self.mode).field("scope", &self.scope).finish_non_exhaustive()
    }
}

impl<'text> From<&'text str> for Expression<'text> {
    fn from(text: &'text str) -> Self { Self { text, .. } }
}

#[cfg(feature = "stream")]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Delivery {
    Ordered(NonZero<usize>),
    Ready(NonZero<usize>),
}

// --- [COMPILATION] ---------------------------------------------------------------------

pub fn compile<T>(world: &dyn DiagnosticWorld) -> Result<Warned<T>, TypstError>
where T: Output {
    let span = tracing::info_span!(
        "compile",
        typst.entry = %world.name(world.main()),
        typst.target = ?T::target(),
        { TYPST_WARNINGS } = Empty,
        { OTEL_STATUS_CODE } = Empty,
        { EXCEPTION_MESSAGE } = Empty
    );
    let result = span.in_scope(|| typst::compile::<T>(world));
    span.record(TYPST_WARNINGS, result.warnings.len());
    with_diagnostics(world, result).inspect_err(|error| {
        span.record(OTEL_STATUS_CODE, "error").record(EXCEPTION_MESSAGE, field::display(Report::new(error)));
    })
}

// --- [EVALUATION] ----------------------------------------------------------------------

pub fn selector(world: &dyn DiagnosticWorld, text: &str) -> Result<Selector, TypstError> {
    let Warned { output, warnings } = evaluate(world, text)?;
    output
        .cast::<LocatableSelector>()
        .at(Span::detached())
        .map(|LocatableSelector(selector)| selector)
        .map_err(|errors| typst_error(world, iter::chain(&errors, &warnings)))
}

pub fn evaluate<'text>(world: &dyn DiagnosticWorld, expression: impl Into<Expression<'text>>) -> Result<Warned<Value>, TypstError> {
    run(world, expression.into(), &Context::none(), &EmptyIntrospector)
}

pub(crate) fn evaluate_layout<T>(world: &Project<Sources>, output: &T, expression: Expression<'_>, context: Context<'_>) -> Result<Evaluation, TypstError>
where T: Output {
    let introspector = output.introspector();
    let target = match T::target() {
        Target::Bundle => match context.location.and_then(|location| introspector.position(location)) {
            Some(DocumentPosition::Paged(_)) => Target::Paged,
            Some(DocumentPosition::Html(_)) => Target::Html,
            None => Target::Bundle,
        },
        target => target,
    };
    let target_style = TargetElem::target.set(target).wrap();
    let base = context.styles.unwrap_or_else(|| StyleChain::new(&world.library().styles));
    let context = Context { styles: Some(base.chain(&target_style)), ..context };
    let evaluate = |world: &dyn DiagnosticWorld, expression: Expression<'_>| {
        run(world, expression, &context, introspector)
            .map(|Warned { output: value, warnings }| Evaluation { value, warnings: locations(world, &warnings) })
    };
    match expression.spans {
        Some(_) => evaluate(world, expression),
        None => {
            let mapper = RangeMapper::new(iter::once(0..expression.text.len()));
            let mapped = expression_id(world.main).and_then(|id| mapper.map(|mapper| (id, mapper)));
            let (id, mapper) = mapped.at(Span::detached()).map_err(|errors| typst_error(world, &errors))?;
            let mut world = world.editor();
            world.set_file(id, Bytes::from_string(expression.text.to_owned()));
            evaluate(&world, Expression { spans: Some(SpanMode::Mapped { id, mapper: &mapper, mapper_error_span: Span::detached() }), ..expression })
        }
    }
}

fn expression_id(main: FileId) -> Result<FileId, EcoString> {
    let path = main.vpath();
    let base = path.parent().unwrap_or_else(|| path.clone());
    let path = base.join("<expression>").map_err(|error| eco_format!("{error}"))?;
    let path = RootedPath::new(main.root().clone(), path);
    Ok(*EXPRESSION_IDS.lock().entry(path).or_insert_with_key(|path| FileId::unique(path.clone())))
}

fn run(world: &dyn DiagnosticWorld, expression: Expression<'_>, context: &Context<'_>, introspector: &dyn Introspector) -> Result<Warned<Value>, TypstError> {
    let mut sink = Sink::new();
    let compiler_world: &dyn World = world;
    let library = world.library();
    let output = (library.routines.eval_string)(
        compiler_world.track(),
        library,
        sink.track_mut(),
        introspector.track(),
        context.track(),
        expression.text,
        expression.spans.unwrap_or(SpanMode::Uniform(Span::detached())),
        expression.mode,
        expression.scope.unwrap_or_default(),
    );
    with_diagnostics(world, Warned { output, warnings: sink.warnings() })
}

fn with_diagnostics<T>(world: &dyn DiagnosticWorld, Warned { output, warnings }: Warned<SourceResult<T>>) -> Result<Warned<T>, TypstError> {
    let output = output.map_err(|errors| typst_error(world, iter::chain(&errors, &warnings)))?;
    Ok(Warned { output, warnings })
}

// --- [QUERIES] -------------------------------------------------------------------------

#[must_use]
pub fn query<T, R>(output: &T, selector: &Selector) -> Validated<Vec<(Option<Location>, R)>, TypstError>
where
    T: Output + ?Sized,
    R: DeserializeOwned,
{
    query_iter(output, selector).collect()
}

pub fn query_iter<T, R>(output: &T, selector: &Selector) -> impl ExactSizeIterator<Item = Result<(Option<Location>, R), TypstError>> + use<T, R>
where
    T: Output + ?Sized,
    R: DeserializeOwned,
{
    decode_matches(output.introspector().query(selector), |content, value| (content.location(), value))
}

pub(crate) fn decode_matches<R, P>(matches: EcoVec<Content>, mut project: impl FnMut(&Content, R) -> P) -> impl ExactSizeIterator<Item = Result<P, TypstError>>
where R: DeserializeOwned {
    let mut encoded = Vec::new();
    (0..matches.len()).map(move |index| {
        let content = &matches[index];
        let element = Some(index);
        encoded.clear();
        let mut encoder = rmp_serde::Serializer::new(&mut encoded);
        match content.to_packed::<MetadataElem>() {
            Some(metadata) => serde_path_to_error::serialize(&metadata.value, &mut encoder),
            None => serde_path_to_error::serialize(content, &mut encoder),
        }
        .map_err(|source| TypstError::Serialize { element, source })?;
        decode(&encoded, element).map(|value| project(content, value))
    })
}

// --- [SERDE] ---------------------------------------------------------------------------

pub fn inputs<I>(record: &I) -> Result<Dict, TypstError>
where I: Serialize + ?Sized {
    input_encoder()(record)
}

pub(crate) fn input_encoder<I>() -> impl FnMut(&I) -> Result<Dict, TypstError>
where I: Serialize + ?Sized {
    let mut encoded = Vec::new();
    move |record| {
        encoded.clear();
        let mut encoder = rmp_serde::Serializer::new(&mut encoded).with_struct_map().with_human_readable();
        serde_path_to_error::serialize(record, &mut encoder).map_err(|source| TypstError::Serialize { element: None, source })?;
        decode(&encoded, None)
    }
}

fn decode<R: DeserializeOwned>(encoded: &[u8], element: Option<usize>) -> Result<R, TypstError> {
    let mut decoder = rmp_serde::Deserializer::from_read_ref(encoded).with_human_readable();
    serde_path_to_error::deserialize(&mut decoder).map_err(|source| TypstError::Deserialize { element, source })
}
