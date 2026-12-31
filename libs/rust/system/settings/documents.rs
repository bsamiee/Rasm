use core::borrow::Borrow;
use core::mem;
use core::ops::{ControlFlow, Range};
use std::borrow::Cow;
use std::io;
use std::path::PathBuf;

use itertools::Itertools as _;
use nonempty_collections::NEVec;
use serde_core::Deserialize;
use serde_core::de::DeserializeOwned;
use serde_path_to_error::Segment;
use toml::Spanned;
use toml::de::{DeTable, DeValue, ValueDeserializer};
use toml::map::Entry;
use yoke::{Yoke, Yokeable};

use crate::document::{Document, Origin};
use crate::errors::DocumentError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Yokeable)]
struct Effective<'text>(Spanned<DeValue<'text>>);

#[derive(Debug)]
pub struct Documents(Yoke<Effective<'static>, Box<[(usize, Document)]>>);

impl Documents {
    pub fn read(paths: impl IntoIterator<Item: Into<PathBuf>>) -> Result<Self, NEVec<DocumentError>> {
        Self::parse(paths.into_iter().map(|path| Document::read(path.into()).map_err(DocumentError::from)))
    }

    #[cfg(feature = "async")]
    pub async fn read_async(paths: impl IntoIterator<Item: Into<PathBuf>>) -> Result<Self, NEVec<DocumentError>> {
        Self::parse(futures::future::join_all(paths.into_iter().map(|path| Document::read_async(path.into()))).await.into_iter().map(|read| read.map_err(DocumentError::from)))
    }

    pub fn parse<E>(sources: impl IntoIterator<Item = Result<Document, E>>) -> Result<Self, NEVec<E>>
    where E: From<DocumentError> {
        let (layers, unread): (Vec<_>, Vec<_>) = sources
            .into_iter()
            .scan(1, |next, source| {
                Some(source.map(|document| {
                    let offset = *next;
                    *next += document.text.len() + 1;
                    (offset, document)
                }))
            })
            .partition_result();
        Yoke::try_attach_to_cart(layers.into_boxed_slice(), |layers| {
            let mut root = DeTable::new();
            let failures = layers.iter().flat_map(|(offset, document)| {
                let (table, errors) = DeTable::parse_recoverable(&document.text);
                overlay(&mut root, table.into_inner(), *offset);
                errors.into_iter().map(move |source| E::from(DocumentError::parse(document, source)))
            });
            NEVec::try_from_vec(unread.into_iter().chain(failures).collect()).map_or_else(|| Ok(Effective(Spanned::new(0..0, DeValue::Table(root)))), Err)
        })
        .map(Self)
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
        let (document, span) = self.local(node.into_value().span())?;
        Some(document.at(Some(span)))
    }

    pub fn load<T>(sources: impl IntoIterator<Item = io::Result<Option<Document>>>) -> Result<Option<T>, NEVec<DocumentError>>
    where T: DeserializeOwned {
        let layers = Self::parse(sources.into_iter().filter_map(Result::transpose).map(|source| source.map_err(DocumentError::from)))?;
        (!layers.0.backing_cart().is_empty()).then(|| layers.decode()).transpose().map_err(NEVec::new)
    }

    pub fn decode<'text, T>(&'text self) -> Result<T, DocumentError>
    where T: Deserialize<'text> {
        serde_path_to_error::deserialize(ValueDeserializer::from(self.borrowed(&self.0.get().0)))
            .map_err(|source| DocumentError::Decode { origin: self.origin(source.path()), source: Box::new(source) })
    }

    fn local(&self, span: Range<usize>) -> Option<(&Document, Range<usize>)> {
        let layers = self.0.backing_cart();
        let (offset, document) = &layers[layers.partition_point(|(offset, _)| *offset <= span.start).checked_sub(1)?];
        Some((document, span.start - offset..span.end - offset))
    }

    fn borrowed<'text>(&self, field: &'text Spanned<DeValue<'text>>) -> Spanned<DeValue<'text>> {
        let value = match field.get_ref() {
            DeValue::String(text) => DeValue::String(Cow::Borrowed(text)),
            DeValue::Array(items) => DeValue::Array(items.iter().map(|item| self.borrowed(item)).collect()),
            DeValue::Table(fields) => DeValue::Table(fields.iter().map(|(key, value)| (Spanned::new(key.span(), Cow::Borrowed(key.get_ref().as_ref())), self.borrowed(value))).collect()),
            scalar => scalar.clone(),
        };
        Spanned::new(self.local(field.span()).map_or_else(|| field.span(), |(_, span)| span), value)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn overlay<'text>(table: &mut DeTable<'text>, fields: DeTable<'text>, offset: usize) {
    fields.into_iter().for_each(|(key, field)| match table.entry(key) {
        Entry::Occupied(entry) => {
            let previous = entry.into_mut();
            *previous = positioned(field, Some(previous), offset);
        }
        Entry::Vacant(entry) => {
            entry.insert(positioned(field, None, offset));
        }
    });
}

fn positioned<'text>(field: Spanned<DeValue<'text>>, previous: Option<&mut Spanned<DeValue<'text>>>, offset: usize) -> Spanned<DeValue<'text>> {
    let span = field.span();
    let value = match field.into_inner() {
        DeValue::Table(fields) => {
            let mut inherited = match previous.map(Spanned::get_mut) {
                Some(DeValue::Table(held)) => mem::take(held),
                _ => DeTable::new(),
            };
            overlay(&mut inherited, fields, offset);
            DeValue::Table(inherited)
        }
        DeValue::Array(items) => DeValue::Array(items.into_iter().map(|item| positioned(item, None, offset)).collect()),
        scalar => scalar,
    };
    Spanned::new(span.start + offset..span.end + offset, value)
}
