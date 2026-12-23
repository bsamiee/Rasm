use core::borrow::Borrow;
use core::ops::{ControlFlow, Range};
use core::{iter, mem};
use std::borrow::Cow;
use std::io;
use std::sync::Arc;

use annotate_snippets::{AnnotationKind, Element, Level, Renderer, Snippet};
use camino::Utf8PathBuf;
use clap::Args;
use clap_builder::ValueHint;
use fs_err::tokio::read_to_string;
use futures::future;
use nonempty_collections::NEVec;
#[cfg(feature = "command")]
use rasm_telemetry::process::Variable;
use serde_core::Deserialize;
use serde_path_to_error::Segment;
use toml::Spanned;
use toml::de::{self, DeTable, DeValue, ValueDeserializer};
use toml::map::Entry;
use validated::Validated;
use yoke::{Yoke, Yokeable};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Args, Debug)]
#[group(skip)]
pub struct Layers {
    #[cfg_attr(feature = "command", arg(add = Variable::Prefixed))]
    #[arg(long, global = true, value_name = "PATH", value_hint = ValueHint::FilePath)]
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

#[derive(Debug)]
struct Layer {
    path: Utf8PathBuf,
    text: Arc<str>,
    start: usize,
}

impl Layer {
    fn overlay<'text>(&'text self, root: &mut DeTable<'text>) -> Validated<(), LoadError> {
        let (table, errors) = DeTable::parse_recoverable(&self.text);
        overlay(root, table.into_inner(), self.start);
        let failures = errors.into_iter().map(|mut source| {
            source.set_input(None);
            LoadError::Parse { origin: self.at(source.span()), source: Box::new(source) }
        });
        NEVec::try_from_vec(failures.collect()).map_or(Validated::Good(()), Validated::Fail)
    }

    fn at(&self, span: Option<Range<usize>>) -> Origin { Origin { path: self.path.clone(), text: self.text.clone(), span } }
}

#[derive(Debug, Yokeable)]
struct Effective<'text>(Spanned<DeValue<'text>>);

#[derive(Debug)]
pub struct Documents(Yoke<Effective<'static>, Box<[Layer]>>);

impl Documents {
    pub async fn read(paths: impl IntoIterator<Item = Utf8PathBuf>) -> Result<Self, NEVec<LoadError>> {
        let read = future::join_all(paths.into_iter().map(async |path| {
            let contents = read_to_string(&path).await;
            (path, contents)
        }))
        .await;
        let (layers, unread): (Vec<_>, Vec<_>) = read
            .into_iter()
            .scan(1, |offset, (path, contents)| {
                let (text, error) = match contents {
                    Ok(text) => (Arc::<str>::from(text), None),
                    Err(source) => (Arc::default(), Some(source)),
                };
                let start = *offset;
                *offset += text.len() + 1;
                Some((Layer { path, text, start }, error))
            })
            .unzip();

        Yoke::try_attach_to_cart(layers.into_boxed_slice(), |layers| {
            let mut root = DeTable::new();
            iter::zip(layers, unread)
                .map(|(layer, unread)| match unread {
                    Some(source) => Validated::from(Err(LoadError::File(source))),
                    None => layer.overlay(&mut root),
                })
                .collect::<Validated<(), _>>()
                .ok()
                .map(|()| Effective(Spanned::new(0..0, DeValue::Table(root))))
        })
        .map(Self)
    }

    pub fn decode<'text, S>(&'text self) -> Result<S, LoadError>
    where S: Deserialize<'text> {
        let root = &self.0.get().0;
        let local = |span: Range<usize>| self.layer(span.start).map_or(span.clone(), |layer| span.start - layer.start..span.end - layer.start);
        serde_path_to_error::deserialize(ValueDeserializer::from(borrowed(root, &local))).map_err(|source| LoadError::Decode { origin: self.origin(source.path()), source: Box::new(source) })
    }

    #[must_use]
    pub fn origin(&self, path: impl IntoIterator<Item: Borrow<Segment>>) -> Option<Origin> {
        let node = path.into_iter().try_fold(&self.0.get().0, |parent, segment| {
            let value = parent.get_ref();
            match segment.borrow() {
                Segment::Map { key } | Segment::Enum { variant: key } => value.get(key),
                Segment::Seq { index } => value.get(*index),
                Segment::Unknown => None,
            }
            .map_or(ControlFlow::Break(parent), ControlFlow::Continue)
        });
        let span = match node {
            ControlFlow::Break(node) | ControlFlow::Continue(node) => node.span(),
        };
        let layer = self.layer(span.start)?;
        Some(layer.at(Some(span.start - layer.start..span.end - layer.start)))
    }

    fn layer(&self, offset: usize) -> Option<&Layer> {
        let layers = self.0.backing_cart();
        let next = layers.partition_point(|layer| layer.start <= offset);
        next.checked_sub(1).map(|index| &layers[index])
    }
}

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

// --- [OPERATIONS] ----------------------------------------------------------------------

fn overlay<'text>(table: &mut DeTable<'text>, fields: DeTable<'text>, offset: usize) {
    fields.into_iter().for_each(|(key, field)| match table.entry(key) {
        Entry::Occupied(entry) => {
            let previous = entry.into_mut();
            let inherited = match previous.get_mut() {
                DeValue::Table(held) => mem::take(held),
                _ => DeTable::new(),
            };
            *previous = positioned(field, inherited, offset);
        }
        Entry::Vacant(entry) => {
            entry.insert(positioned(field, DeTable::new(), offset));
        }
    });
}

fn positioned<'text>(field: Spanned<DeValue<'text>>, mut inherited: DeTable<'text>, offset: usize) -> Spanned<DeValue<'text>> {
    let span = field.span();
    let value = match field.into_inner() {
        DeValue::Table(fields) => {
            overlay(&mut inherited, fields, offset);
            DeValue::Table(inherited)
        }
        DeValue::Array(items) => DeValue::Array(items.into_iter().map(|item| positioned(item, DeTable::new(), offset)).collect()),
        scalar => scalar,
    };
    Spanned::new(span.start + offset..span.end + offset, value)
}

fn borrowed<'text>(field: &'text Spanned<DeValue<'text>>, local: &impl Fn(Range<usize>) -> Range<usize>) -> Spanned<DeValue<'text>> {
    let value = match field.get_ref() {
        DeValue::String(text) => DeValue::String(Cow::Borrowed(text)),
        DeValue::Array(items) => DeValue::Array(items.iter().map(|item| borrowed(item, local)).collect()),
        DeValue::Table(fields) => DeValue::Table(fields.iter().map(|(key, value)| (Spanned::new(key.span(), Cow::Borrowed(key.get_ref().as_ref())), borrowed(value, local))).collect()),
        scalar => scalar.clone(),
    };
    Spanned::new(local(field.span()), value)
}
