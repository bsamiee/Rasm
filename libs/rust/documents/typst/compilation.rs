use core::iter;
use std::error::Report;

use opentelemetry_semantic_conventions::attribute::{EXCEPTION_MESSAGE, OTEL_STATUS_CODE};
use serde_core::Serialize;
use serde_core::de::DeserializeOwned;
use tracing::field::{self, Empty};
use typst::comemo::Track as _;
use typst::engine::Sink;
use typst::foundations::{Context, LocatableSelector, Output, Scope, Selector};
use typst::introspection::{self, EmptyIntrospector, MetadataElem};
use typst::routines::SpanMode;
use typst::{World, syntax};
use typst_kit::diagnostics::DiagnosticWorld;
use typst_library::diag::{At as _, Warned};
use typst_syntax::SyntaxMode;
use validated::Validated;

use crate::TypstError;
use crate::diagnostics::typst_error;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TYPST_WARNINGS: &str = "typst.warnings";

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    let Warned { output, warnings } = span.in_scope(|| typst::compile::<T>(world));
    span.record(TYPST_WARNINGS, warnings.len());
    output
        .map_err(|errors| typst_error(world, iter::chain(&errors, &warnings)))
        .inspect_err(|error| {
            span.record(OTEL_STATUS_CODE, "error").record(EXCEPTION_MESSAGE, field::display(Report::new(error)));
        })
        .map(|output| Warned { output, warnings })
}

pub fn selector(world: &dyn DiagnosticWorld, text: &str) -> Result<Selector, TypstError> {
    let mut sink = Sink::new();
    let compiler_world: &dyn World = world;
    (world.library().routines.eval_string)(
        compiler_world.track(),
        world.library(),
        sink.track_mut(),
        EmptyIntrospector.track(),
        Context::none().track(),
        text,
        SpanMode::Uniform(syntax::Span::detached()),
        SyntaxMode::Code,
        Scope::new(),
    )
    .and_then(|value| value.cast::<LocatableSelector>().at(syntax::Span::detached()))
    .map(|LocatableSelector(selector)| selector)
    .map_err(|diagnostics| typst_error(world, &diagnostics))
}

#[must_use]
pub fn query<T, R>(output: &T, selector: &Selector) -> Validated<Vec<(Option<introspection::Location>, R)>, TypstError>
where
    T: Output,
    R: DeserializeOwned,
{
    query_iter(output, selector).collect()
}

pub fn query_iter<T, R>(output: &T, selector: &Selector) -> impl ExactSizeIterator<Item = Result<(Option<introspection::Location>, R), TypstError>> + use<T, R>
where
    T: Output,
    R: DeserializeOwned,
{
    let matches = output.introspector().query(selector);
    let mut encoded = Vec::new();
    (0..matches.len()).map(move |index| {
        let content = &matches[index];
        let decoded = match content.to_packed::<MetadataElem>() {
            Some(metadata) => transfer(&metadata.value, &mut encoded, Some(index)),
            None => transfer(content, &mut encoded, Some(index)),
        };
        decoded.map(|element| (content.location(), element))
    })
}

pub(crate) fn transfer<I, O>(value: &I, buffer: &mut Vec<u8>, element: Option<usize>) -> Result<O, TypstError>
where
    I: Serialize + ?Sized,
    O: DeserializeOwned,
{
    buffer.clear();
    let mut encoder = rmp_serde::Serializer::new(&mut *buffer);
    match element {
        Some(_) => serde_path_to_error::serialize(value, &mut encoder),
        None => serde_path_to_error::serialize(value, &mut encoder.with_struct_map().with_human_readable()),
    }
    .map_err(|source| TypstError::Serialize { element, source })?;
    serde_path_to_error::deserialize(&mut rmp_serde::Deserializer::from_read_ref(buffer).with_human_readable()).map_err(|source| TypstError::Deserialize { element, source })
}
