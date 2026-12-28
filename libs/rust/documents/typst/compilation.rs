use core::fmt;
use core::iter;
use std::error::Report;
use std::sync::LazyLock;
use std::sync::nonpoison::Mutex;

use ecow::{EcoString, eco_format};
use opentelemetry_semantic_conventions::attribute::{EXCEPTION_MESSAGE, OTEL_STATUS_CODE};
use rustc_hash::FxHashMap;
use serde_core::Serialize;
use serde_core::de::DeserializeOwned;
use tracing::field::{self, Empty};
use typst::comemo::{Track as _, Tracked};
use typst::engine::{Engine, Sink};
use typst::foundations::{Args, Bytes, Content, Context, ContextElem, Dict, Func, IntoArgs, LocatableSelector, NativeElement as _, NativeFunc as _, Output, Scope, Selector, Str, StyleChain, Target, TargetElem, Value, func};
use typst::introspection::{DocumentPosition, EmptyIntrospector, Introspector, MetadataElem};
use typst::routines::SpanMode;
use typst::World;
use typst_kit::diagnostics::DiagnosticWorld;
use typst_library::diag::{At as _, SourceResult, Warned};
use typst_syntax::{FileId, RangeMapper, RootedPath, Span, SyntaxMode};

use crate::diagnostics::{Diagnostic, locations, typst_error};
use crate::{Change, Match, Project, Sources, TypstError};

mod transfer;

// --- [VALUES] --------------------------------------------------------------------------

const TYPST_WARNINGS: &str = "typst.warnings";

static VIRTUAL_FILES: LazyLock<Mutex<FxHashMap<RootedPath, FileId>>> = LazyLock::new(Mutex::default);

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

#[must_use]
pub fn call(module: impl Into<Str>, name: impl Into<Str>, arguments: impl IntoArgs) -> Content {
    let mut args = arguments.into_args(Span::detached());
    args.insert(0, args.span, Value::Str(module.into()));
    args.insert(1, args.span, Value::Str(name.into()));
    ContextElem::new(invoke::func().with(&mut args)).pack()
}

#[func(contextual)]
fn invoke(engine: &mut Engine<'_>, context: Tracked<'_, Context<'_>>, args: &mut Args, module: Str, name: Str) -> SourceResult<Value> {
    let span = match args.span.id() {
        Some(_) => args.span,
        None => engine.world.source(engine.world.main()).at(args.span)?.root().span(),
    };
    let module = typst_eval::import(engine, &module, span)?;
    let function = module.field(&name, (&mut *engine, span)).at(span)?.clone().cast::<Func>().at(span)?;
    function.call(engine, context, args.take())
}

pub fn selector(world: &dyn DiagnosticWorld, text: &str) -> Result<Selector, TypstError> {
    let selection = evaluate(world, text)?.map(|value| value.cast::<LocatableSelector>().at(Span::detached()));
    let LocatableSelector(selector) = with_diagnostics(world, selection)?.output;
    Ok(selector)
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
            .map(|Warned { output: value, warnings }| Evaluation { value, warnings: locations(world, &warnings).collect() })
    };
    match expression.spans {
        Some(_) => evaluate(world, expression),
        None => {
            let mapper = RangeMapper::new(iter::once(0..expression.text.len()));
            let mapped = virtual_file(world.main, "<expression>").and_then(|id| mapper.map(|mapper| (id, mapper)));
            let (id, mapper) = mapped.at(Span::detached()).map_err(|errors| typst_error(Some(world), &errors))?;
            let mut world = world.editor();
            world.revise([Change::Write { file: id, bytes: Some(Bytes::from_string(expression.text.to_owned())) }])?;
            evaluate(&world, Expression { spans: Some(SpanMode::Mapped { id, mapper: &mapper, mapper_error_span: Span::detached() }), ..expression })
        }
    }
}

pub(crate) fn virtual_file(main: FileId, name: &str) -> Result<FileId, EcoString> {
    let path = main.vpath();
    let base = path.parent().unwrap_or_else(|| path.clone());
    let path = base.join(name).map_err(|error| eco_format!("{error}"))?;
    let path = RootedPath::new(main.root().clone(), path);
    Ok(*VIRTUAL_FILES.lock().entry(path).or_insert_with_key(|path| FileId::unique(path.clone())))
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

pub(crate) fn with_diagnostics<T>(world: &dyn DiagnosticWorld, Warned { output, warnings }: Warned<SourceResult<T>>) -> Result<Warned<T>, TypstError> {
    let output = output.map_err(|errors| typst_error(Some(world), iter::chain(&errors, &warnings)))?;
    Ok(Warned { output, warnings })
}

// --- [QUERIES] -------------------------------------------------------------------------

pub fn query<'output, R>(output: &'output dyn Output, selector: &Selector) -> impl ExactSizeIterator<Item = Result<Match<R>, TypstError>> + use<'output, R>
where R: DeserializeOwned {
    let layout = output.introspector();
    let matches = layout.query(selector);
    (0..matches.len()).map(move |index| {
        let content = &matches[index];
        match content.to_packed::<MetadataElem>() {
            Some(metadata) => serde_path_to_error::deserialize(transfer::Native(&metadata.value)),
            None => serde_path_to_error::deserialize(transfer::Native(&Value::Content(content.clone()))),
        }
        .map(|value| Match::from_content(layout, content, value))
        .map_err(|source| TypstError::Deserialize { element: Box::new(Match::from_content(layout, content, index)), source })
    })
}

// --- [SERDE] ---------------------------------------------------------------------------

pub fn inputs<I>(record: &I) -> Result<Dict, TypstError>
where I: Serialize + ?Sized {
    serde_path_to_error::serialize(record, serde_content::Serializer::new())
        .map_err(|source| TypstError::Serialize { source })
        .and_then(transfer::input)
}
