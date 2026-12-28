use ecow::{EcoString, EcoVec};
use serde_core::de::DeserializeOwned;
use typst::World as _;
use typst::diag::{At as _, SourceDiagnostic, Warned};
use typst::foundations::{Bytes, Content, Context, Output, Selector, StyleChain, Target, TargetElem};
use typst::introspection::{DocumentPosition, Introspector, Location};
use typst::routines::SpanMode;
use typst_kit::diagnostics::DiagnosticWorld;
use typst_syntax::{RangeMapper, Span, VirtualPath};
use validated::Validated;

use crate::compilation::{self, Evaluation, Expression, query, selector};
use crate::diagnostics::{locations, typst_error};
use crate::{Change, Project, Sources, TypstError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Document<T> {
    pub mut(self) output: T,
    pub mut(self) warnings: EcoVec<SourceDiagnostic>,
    pub mut(self) world: Project<Sources>,
}

impl<T> Document<T>
where T: Output
{
    pub(crate) fn new(world: Project<Sources>, result: Result<Warned<T>, TypstError>) -> Result<Self, TypstError> {
        match result {
            Ok(Warned { output, warnings }) => Ok(Self { output, warnings, world }),
            Err(TypstError::Diagnostics { diagnostics, report, .. }) => Err(TypstError::Diagnostics { diagnostics, report, world: Some(Box::new(world)) }),
            Err(error) => Err(error),
        }
    }

    // --- [EXPRESSIONS]

    pub fn evaluate<'text>(&self, expression: impl Into<Expression<'text>>) -> Result<Evaluation, TypstError> {
        let expression = expression.into();
        let context = &expression.context;
        let world = &self.world;
        let introspector = self.output.introspector();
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
        let context = Context::new(context.location, Some(base.chain(&target_style)));
        let evaluate = |host: &dyn DiagnosticWorld, input: Expression<'_>| {
            compilation::run(host, Expression { context, ..input }, introspector).map(|Warned { output: value, warnings }| Evaluation { value, warnings: locations(host, &warnings).collect() })
        };
        match expression.spans {
            Some(_) => evaluate(world, expression),
            None => {
                let spans = RangeMapper::new(core::iter::once(0..expression.text.len()));
                let mapped = compilation::virtual_file(world.main, "<expression>").and_then(|id| spans.map(|ranges| (id, ranges)));
                let (id, ranges) = mapped.at(Span::detached()).map_err(|errors| typst_error(Some(world), &errors))?;
                let mut world = world.editor();
                world.revise([Change::Write { file: id, bytes: Some(Bytes::from_string(expression.text.to_owned())) }])?;
                evaluate(&world, Expression { spans: Some(SpanMode::Mapped { id, mapper: &ranges, mapper_error_span: Span::detached() }), ..expression })
            }
        }
    }

    // --- [DOCUMENT_ELEMENTS]

    pub fn select(&self, expression: &str) -> Result<impl ExactSizeIterator<Item = Match<Content>> + use<'_, T>, TypstError> { Ok(self.elements(&selector(&self.world, expression)?)) }

    pub fn elements(&self, selector: &Selector) -> impl ExactSizeIterator<Item = Match<Content>> + use<'_, T> {
        let layout = self.output.introspector();
        layout.query(selector).into_iter().map(move |value| native_match(layout, value))
    }

    #[must_use]
    pub fn first(&self, selector: &Selector) -> Option<Match<Content>> {
        let layout = self.output.introspector();
        layout.query_first(selector).map(|value| native_match(layout, value))
    }

    // --- [TYPED_QUERIES]

    #[must_use]
    pub fn query<R>(&self, expression: &str) -> Validated<Vec<Match<R>>, TypstError>
    where R: DeserializeOwned {
        selector(&self.world, expression).map_or_else(Validated::fail, |selector| self.query_iter(&selector).collect())
    }

    pub fn query_iter<R>(&self, selector: &Selector) -> impl ExactSizeIterator<Item = Result<Match<R>, TypstError>> + use<'_, T, R>
    where R: DeserializeOwned {
        query(&self.output, selector)
    }
}

#[derive(Debug, Clone)]
pub struct Match<T> {
    pub value: T,
    pub span: Span,
    pub location: Option<Location>,
    pub position: Option<DocumentPosition>,
    pub path: Option<VirtualPath>,
    pub anchor: Option<EcoString>,
}

impl<T> Match<T> {
    pub(crate) fn from_content(layout: &dyn Introspector, content: &Content, value: T) -> Self {
        let location = content.location();
        Self {
            value,
            span: content.span(),
            location,
            position: location.and_then(|id| layout.position(id)),
            path: location.and_then(|id| layout.path(id)).cloned(),
            anchor: location.and_then(|id| layout.anchor(id)).cloned(),
        }
    }

    #[must_use]
    pub fn map<R>(self, project: impl FnOnce(T) -> R) -> Match<R> { Match { value: project(self.value), ..self } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn native_match(layout: &dyn Introspector, value: Content) -> Match<Content> { Match::from_content(layout, &value, ()).map(|()| value) }
