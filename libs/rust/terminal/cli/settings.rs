use core::borrow::Borrow;
use core::mem;
use core::ops::Range;
use std::borrow::Cow;
use std::io;
use std::sync::Arc;

use annotate_snippets::{AnnotationKind, Element, Level, Renderer, Snippet};
use camino::Utf8PathBuf;
use clap::{Args, ValueHint};
use fs_err::tokio::read_to_string;
use futures::future;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use rasm_telemetry::process::Variable;
use serde_core::Deserialize;
use serde_path_to_error::Segment;
use toml::Spanned;
use toml::de::{self, DeTable, DeValue, Deserializer};
use toml::map::Entry;
use validated::Validated;
use yoke::{Yoke, Yokeable};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Args, Debug)]
#[group(skip)]
pub struct Layers {
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "PATH", value_hint = ValueHint::FilePath)]
    #[arg(help = "Settings file layered over earlier ones and field defaults")]
    pub settings: Vec<Utf8PathBuf>,
}

#[derive(Debug)]
pub struct Origin {
    pub path: Utf8PathBuf,
    pub text: Arc<str>,
    pub span: Option<Range<usize>>,
}

impl Origin {
    #[must_use]
    pub fn excerpt(&self, title: &str) -> String {
        Renderer::plain().render(&[Level::ERROR.no_name().primary_title(title).element(match &self.span {
            Some(span) => Element::from(Snippet::source(&*self.text).path(self.path.as_str()).annotation(AnnotationKind::Primary.span(span.clone()))),
            None => Element::from(annotate_snippets::Origin::path(self.path.as_str())),
        })])
    }
}

#[derive(Debug, Yokeable)]
struct Layer<'text> {
    path: Utf8PathBuf,
    root: Spanned<DeValue<'text>>,
}

#[derive(Debug)]
pub struct Documents(Vec<Yoke<Layer<'static>, Arc<str>>>);

impl Documents {
    pub async fn read(paths: impl IntoIterator<Item = Utf8PathBuf>) -> Result<Self, NEVec<LoadError>> {
        async fn load(path: Utf8PathBuf) -> Result<Yoke<Layer<'static>, Arc<str>>, NEVec<LoadError>> {
            let text = Arc::<str>::from(read_to_string(&path).await.map_err(|source| NEVec::new(LoadError::File(source)))?);
            Yoke::try_attach_to_cart(text.clone(), |input| {
                let (table, errors) = DeTable::parse_recoverable(input);
                let refused = |mut source: de::Error| {
                    source.set_input(None);
                    LoadError::Parse { origin: Origin { path: path.clone(), text: text.clone(), span: source.span() }, source: Box::new(source) }
                };
                match NEVec::try_from_vec(errors) {
                    None => Ok(Layer { path, root: Spanned::new(table.span(), DeValue::Table(table.into_inner())) }),
                    Some(errors) => Err(errors.into_nonempty_iter().map(refused).collect()),
                }
            })
        }
        future::join_all(paths.into_iter().map(load)).await.into_iter().map(|result| result.map_or_else(Validated::Fail, Validated::Good)).collect::<Validated<_, _>>().ok().map(Self)
    }

    #[must_use]
    pub fn origin(&self, path: impl IntoIterator<Item: Borrow<Segment>>) -> Option<Origin> {
        let mut path = path.into_iter();
        let first = path.next()?;
        let mut candidates = self.0.iter().rev().map(|layer| (layer, &layer.get().root)).collect::<Vec<_>>();
        core::iter::once(first)
            .chain(path)
            .map_while(|step| {
                candidates.retain_mut(|(_, item)| {
                    let parent = (*item).get_ref();
                    let child = match step.borrow() {
                        Segment::Map { key } | Segment::Enum { variant: key } => parent.get(key),
                        Segment::Seq { index } => parent.get(*index),
                        Segment::Unknown => None,
                    };
                    child.inspect(|child| *item = child).is_some()
                });
                candidates.truncate(candidates.iter().position(|(_, item)| !item.get_ref().is_table()).unwrap_or(candidates.len()).max(1));
                candidates.first().copied()
            })
            .last()
            .map(|(layer, item)| Origin { path: layer.get().path.clone(), text: layer.backing_cart().clone(), span: Some(item.span()) })
    }

    pub fn decode<'text, S>(&'text self) -> Result<S, LoadError>
    where S: Deserialize<'text> {
        fn key<'text>(field: &'text Spanned<Cow<'text, str>>) -> Spanned<Cow<'text, str>> { Spanned::new(field.span(), Cow::Borrowed(field.get_ref())) }

        fn borrowed<'text>(field: &'text Spanned<DeValue<'text>>) -> Spanned<DeValue<'text>> {
            let value = match field.get_ref() {
                DeValue::String(text) => DeValue::String(Cow::Borrowed(text)),
                DeValue::Array(items) => DeValue::Array(items.iter().map(borrowed).collect()),
                DeValue::Table(fields) => DeValue::Table(fields.iter().map(|(name, value)| (key(name), borrowed(value))).collect()),
                scalar => scalar.clone(),
            };
            Spanned::new(field.span(), value)
        }
        fn overlay<'text>(table: &mut DeTable<'text>, fields: &'text DeTable<'text>) {
            fields.iter().for_each(|(name, value)| match table.entry(key(name)) {
                Entry::Occupied(mut entry) => {
                    let previous = entry.get_mut();
                    *previous = match (previous.get_mut(), value.get_ref()) {
                        (DeValue::Table(held), DeValue::Table(current)) => {
                            overlay(held, current);
                            Spanned::new(value.span(), DeValue::Table(mem::take(held)))
                        }
                        _ => borrowed(value),
                    };
                }
                Entry::Vacant(entry) => {
                    entry.insert(borrowed(value));
                }
            });
        }
        let mut table = DeTable::new();
        self.0.iter().filter_map(|layer| layer.get().root.get_ref().as_table()).for_each(|fields| overlay(&mut table, fields));
        serde_path_to_error::deserialize(Deserializer::from(Spanned::new(0..0, table))).map_err(|source| LoadError::Decode { origin: self.origin(source.path()), source: Box::new(source) })
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum LoadError {
    #[error(transparent)]
    File(#[from] io::Error),
    #[error("{}", origin.excerpt("cannot parse settings"))]
    Parse { origin: Origin, source: Box<de::Error> },
    #[error("{}", {
        let title = format!("cannot decode settings key `{}`", source.path());
        match origin {
            Some(site) => site.excerpt(&title),
            None => title,
        }
    })]
    Decode { origin: Option<Origin>, source: Box<serde_path_to_error::Error<de::Error>> },
}

impl From<LoadError> for sysexits::ExitCode {
    fn from(value: LoadError) -> Self {
        match value {
            LoadError::File(source) => source.into(),
            LoadError::Parse { .. } | LoadError::Decode { .. } => Self::Config,
        }
    }
}
