use core::borrow::Borrow;
use core::mem;
use core::ops::{ControlFlow, Range};
use std::borrow::Cow;
use std::io;
use std::sync::Arc;

use annotate_snippets::{AnnotationKind, Element, Level, Renderer, Snippet};
use camino::Utf8PathBuf;
use clap::Args;
use clap_builder::ValueHint;
use fs_err::tokio::read_to_string;
use futures::future;
use itertools::Itertools as _;
use nonempty_collections::NEVec;
#[cfg(feature = "command")]
use rasm_telemetry::process::Variable;
use serde_core::Deserialize;
use serde_path_to_error::Segment;
use toml::Spanned;
use toml::de::{self, DeTable, DeValue, ValueDeserializer};
use toml::map::Entry;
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

#[derive(Clone, Debug)]
pub struct Document {
    pub path: Utf8PathBuf,
    pub text: Arc<str>,
}

impl Document {
    pub async fn read(path: Utf8PathBuf) -> io::Result<Self> { read_to_string(&path).await.map(|text| Self { path, text: text.into() }) }
}

#[derive(Debug)]
pub struct Origin {
    pub document: Document,
    pub span: Option<Range<usize>>,
}

impl Origin {
    #[must_use]
    pub fn excerpt(&self, title: &str) -> String {
        Renderer::plain().render(&[Level::ERROR.no_name().primary_title(title).element(match &self.span {
            Some(span) => Element::from(Snippet::source(&*self.document.text).path(self.document.path.as_str()).annotation(AnnotationKind::Primary.span(span.clone()))),
            None => Element::from(annotate_snippets::Origin::path(self.document.path.as_str())),
        })])
    }
}

#[derive(Debug)]
struct Layer {
    document: Document,
    start: usize,
}

impl Layer {
    fn overlay<'text>(&'text self, root: &mut DeTable<'text>) -> Result<(), NEVec<LoadError>> {
        let (table, errors) = DeTable::parse_recoverable(&self.document.text);
        overlay(root, table.into_inner(), self.start);
        let failures = errors.into_iter().map(|mut source| {
            source.set_input(None);
            LoadError::Parse { origin: self.at(source.span()), source: Box::new(source) }
        });
        NEVec::try_from_vec(failures.collect()).map_or(Ok(()), Err)
    }

    fn at(&self, span: Option<Range<usize>>) -> Origin { Origin { document: self.document.clone(), span } }
}

#[derive(Debug, Yokeable)]
struct Effective<'text>(Spanned<DeValue<'text>>);

#[derive(Debug)]
pub struct Documents(Yoke<Effective<'static>, Box<[Layer]>>);

impl Documents {
    pub async fn read(paths: impl IntoIterator<Item = Utf8PathBuf>) -> Result<Self, NEVec<LoadError>> {
        Self::parse(future::join_all(paths.into_iter().map(Document::read)).await.into_iter().map(|document| document.map_err(LoadError::File)))
    }

    pub fn parse<E>(documents: impl IntoIterator<Item = Result<Document, E>>) -> Result<Self, NEVec<E>>
    where E: From<LoadError> {
        let (documents, unread): (Vec<_>, Vec<_>) = documents.into_iter().partition_result();
        let layers = documents
            .into_iter()
            .scan(1, |offset, document| {
                let start = *offset;
                *offset += document.text.len() + 1;
                Some(Layer { document, start })
            })
            .collect::<Box<[_]>>();
        Yoke::try_attach_to_cart(layers, |layers| {
            let mut root = DeTable::new();
            let refused = layers.iter().filter_map(|layer| layer.overlay(&mut root).err()).flatten().map(E::from);
            NEVec::try_from_vec(unread.into_iter().chain(refused).collect()).map_or(Ok(Effective(Spanned::new(0..0, DeValue::Table(root)))), Err)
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
