use core::borrow::Borrow;
use core::mem;
use core::ops::{ControlFlow, Range};
use std::borrow::Cow;
use std::path::PathBuf;

use itertools::Itertools as _;
use nonempty_collections::NEVec;
use serde_core::Deserialize;
use serde_path_to_error::Segment;
use toml::Spanned;
use toml::de::{DeTable, DeValue, ValueDeserializer};
use toml::map::Entry;
use yoke::{Yoke, Yokeable};

use crate::document::{Document, Origin};
use crate::errors::LoadError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
struct Layer {
    document: Document,
    offset: usize,
}

impl Layer {
    fn overlay<'text>(&'text self, root: &mut DeTable<'text>) -> impl Iterator<Item = LoadError> + use<'text> {
        let (table, errors) = DeTable::parse_recoverable(&self.document.text);
        overlay(root, table.into_inner(), self.offset);
        errors.into_iter().map(move |source| LoadError::parse(&self.document, source))
    }

    fn local(&self, span: Range<usize>) -> Range<usize> { span.start - self.offset..span.end - self.offset }
}

#[derive(Debug, Yokeable)]
struct Effective<'text>(Spanned<DeValue<'text>>);

#[derive(Debug)]
pub struct Documents(Yoke<Effective<'static>, Box<[Layer]>>);

impl Documents {
    pub fn read(paths: impl IntoIterator<Item = PathBuf>) -> Result<Self, NEVec<LoadError>> { Self::parse(paths.into_iter().map(Document::read).map(|read| read.map_err(LoadError::from))) }

    #[cfg(feature = "async")]
    pub async fn read_async(paths: impl IntoIterator<Item = PathBuf>) -> Result<Self, NEVec<LoadError>> {
        Self::parse(futures::future::join_all(paths.into_iter().map(Document::read_async)).await.into_iter().map(|read| read.map_err(LoadError::from)))
    }

    pub fn parse<E>(sources: impl IntoIterator<Item = Result<Document, E>>) -> Result<Self, NEVec<E>>
    where E: From<LoadError> {
        let (documents, unread): (Vec<_>, Vec<_>) = sources.into_iter().partition_result();
        let layers = documents
            .into_iter()
            .scan(1, |next, document| {
                let offset = *next;
                *next += document.text.len() + 1;
                Some(Layer { document, offset })
            })
            .collect::<Box<[_]>>();
        Yoke::try_attach_to_cart(layers, |layers| {
            let mut root = DeTable::new();
            let failures = unread.into_iter().chain(layers.iter().flat_map(|layer| layer.overlay(&mut root)).map(E::from)).collect();
            NEVec::try_from_vec(failures).map_or_else(|_| Ok(Effective(Spanned::new(0..0, DeValue::Table(root)))), Err)
        })
        .map(Self)
    }

    pub fn decode<'text, T>(&'text self) -> Result<T, LoadError>
    where T: Deserialize<'text> {
        let root = &self.0.get().0;
        let local = |span: Range<usize>| match self.layer(span.start) {
            Some(layer) => layer.local(span),
            None => span,
        };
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
        self.layer(span.start).map(|layer| layer.document.at(Some(layer.local(span))))
    }

    fn layer(&self, offset: usize) -> Option<&Layer> {
        let layers = self.0.backing_cart();
        layers.partition_point(|layer| layer.offset <= offset).checked_sub(1).map(|index| &layers[index])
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
