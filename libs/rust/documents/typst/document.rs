use ecow::{EcoString, EcoVec};
use serde_core::de::DeserializeOwned;
use typst::diag::{SourceDiagnostic, Warned};
use typst::foundations::{Content, Context, Output, Selector};
use typst::introspection::{DocumentPosition, Introspector, Location};
use typst_syntax::{Span, VirtualPath};
use validated::Validated;

use crate::compilation::{Evaluation, Expression, decode_matches, evaluate_layout, selector};
use crate::{Project, Sources, TypstError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Document<T> {
    pub mut(self) output: T,
    pub mut(self) warnings: EcoVec<SourceDiagnostic>,
    pub mut(self) world: Project<Sources>,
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

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<T> Document<T>
where T: Output {
    pub(crate) fn new(world: Project<Sources>, result: Result<Warned<T>, TypstError>) -> Result<Self, TypstError> {
        match result {
            Ok(Warned { output, warnings }) => Ok(Self { output, warnings, world }),
            Err(TypstError::Diagnostics { diagnostics, report, .. }) => Err(TypstError::Diagnostics { diagnostics, report, world: Some(Box::new(world)) }),
            Err(error) => Err(error),
        }
    }

    pub fn evaluate<'text>(&self, expression: impl Into<Expression<'text>>) -> Result<Evaluation, TypstError> { self.evaluate_at(expression, Context::none()) }

    pub fn evaluate_at<'text>(&self, expression: impl Into<Expression<'text>>, context: Context<'_>) -> Result<Evaluation, TypstError> {
        evaluate_layout(&self.world, &self.output, expression.into(), context)
    }

    pub fn select(&self, expression: &str) -> Result<impl ExactSizeIterator<Item = Match<Content>> + use<'_, T>, TypstError> {
        Ok(self.elements(&selector(&self.world, expression)?))
    }

    pub fn elements(&self, selector: &Selector) -> impl ExactSizeIterator<Item = Match<Content>> + use<'_, T> {
        let layout = self.output.introspector();
        layout.query(selector).into_iter().map(move |value| native_match(layout, value))
    }

    #[must_use]
    pub fn first(&self, selector: &Selector) -> Option<Match<Content>> {
        let layout = self.output.introspector();
        layout.query_first(selector).map(|value| native_match(layout, value))
    }

    #[must_use]
    pub fn query<R>(&self, expression: &str) -> Validated<Vec<Match<R>>, TypstError>
    where R: DeserializeOwned {
        selector(&self.world, expression).map_or_else(Validated::fail, |selector| self.query_iter(&selector).collect())
    }

    pub fn query_iter<R>(&self, selector: &Selector) -> impl ExactSizeIterator<Item = Result<Match<R>, TypstError>> + use<'_, T, R>
    where R: DeserializeOwned {
        let layout = self.output.introspector();
        decode_matches(layout.query(selector), move |content, value| Match::from_content(layout, content, value))
    }
}

impl<T> Match<T> {
    #[must_use]
    pub fn map<R>(self, project: impl FnOnce(T) -> R) -> Match<R> { Match { value: project(self.value), ..self } }

    fn from_content(layout: &dyn Introspector, content: &Content, value: T) -> Self {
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
}

fn native_match(layout: &dyn Introspector, value: Content) -> Match<Content> { Match::from_content(layout, &value, ()).map(|()| value) }
