use core::{iter, mem};
use std::borrow::Cow;

use comfy_table::{Cell, CellAlignment};
use indexmap::IndexMap;
use indexmap::map::RawEntryApiV1 as _;
use itertools::{Either, Itertools as _};
use serde::Serialize;
use serde_content::{Data, Enum, Number, Serializer, Struct, Value};

use crate::EncodingError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Default)]
pub(crate) enum Kind {
    Number,
    #[default]
    Text,
}

impl From<Kind> for CellAlignment {
    fn from(value: Kind) -> Self {
        match value {
            Kind::Number => Self::Right,
            Kind::Text => Self::Left,
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, PartialEq, Eq, Hash, derive_more::Display)]
pub(crate) enum Segment {
    #[display("{_0}")]
    Name(Cow<'static, str>),
    #[display("{label}")]
    Key { kind: mem::Discriminant<Value<'static>>, json: String, label: String },
    #[display("{_0}")]
    Index(usize),
}

impl TryFrom<Value<'static>> for Segment {
    type Error = serde_json::Error;

    fn try_from(value: Value<'static>) -> Result<Self, Self::Error> {
        match value {
            Value::String(name) => Ok(Self::Name(name)),
            key => {
                let (kind, json, field) = (mem::discriminant(&key), serde_json::to_string(&key)?, rendered(key)?);
                Ok(Self::Key { kind, label: field.map_or_else(|| json.clone(), |Field { text, .. }| text), json })
            }
        }
    }
}

#[derive(Default)]
pub(crate) struct Field {
    pub(crate) text: String,
    pub(crate) kind: Kind,
}

impl From<Field> for Cell {
    fn from(Field { text, kind }: Field) -> Self { Self::new(escaped(&text)).set_alignment(kind.into()) }
}

#[derive(Default)]
pub(crate) struct Row {
    pub(crate) named: bool,
    pub(crate) fields: Vec<Option<Field>>,
}

#[derive(Default)]
pub(crate) struct Columns {
    pub(crate) names: IndexMap<Box<[Segment]>, Box<str>>,
    path: Vec<Segment>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn rendered(value: Value<'static>) -> Result<Option<Field>, serde_json::Error> {
    match value {
        Value::Option(Some(inner)) => rendered(*inner),
        Value::Struct(Struct { data: Data::NewType { value }, .. }) => rendered(value),
        Value::Unit | Value::Option(None) | Value::Struct(Struct { data: Data::Unit, .. }) => Ok(None),
        Value::Number(Number::F32(number)) if !number.is_finite() => Ok(None),
        Value::Number(Number::F64(number)) if !number.is_finite() => Ok(None),
        Value::Number(number) => serde_json::to_string(&number).map(|text| Some(Field { text, kind: Kind::Number })),
        Value::Bool(flag) => Ok(Some(Field { text: flag.to_string(), kind: Kind::Text })),
        Value::Char(character) => Ok(Some(Field { text: String::from(character), kind: Kind::Text })),
        Value::String(text) => Ok(Some(Field { text: text.into_owned(), kind: Kind::Text })),
        Value::Bytes(bytes) => Ok(Some(Field { text: String::from_utf8_lossy_owned(bytes.into_owned()), kind: Kind::Text })),
        Value::Enum(Enum { variant, data: Data::Unit, .. }) => Ok(Some(Field { text: variant.into_owned(), kind: Kind::Text })),
        compound @ (Value::Seq(_) | Value::Map(_) | Value::Struct(_) | Value::Enum(_) | Value::Tuple(_)) => serde_json::to_string(&compound).map(|text| Some(Field { text, kind: Kind::Text })),
    }
}

fn walked(value: Value<'static>, columns: &mut Columns, row: &mut Row) -> Result<(), serde_json::Error> {
    fn entered(segment: Segment, value: Value<'static>, columns: &mut Columns, row: &mut Row) -> Result<(), serde_json::Error> {
        let depth = columns.path.len();
        columns.path.push(segment);
        let walked = walked(value, columns, row);
        columns.path.truncate(depth);
        walked
    }
    match value {
        Value::Option(Some(inner)) => walked(*inner, columns, row),
        Value::Struct(Struct { data: Data::NewType { value }, .. }) => walked(value, columns, row),
        Value::Seq(values) | Value::Tuple(values) | Value::Struct(Struct { data: Data::Tuple { values }, .. }) if columns.path.is_empty() =>
            values.into_iter().enumerate().try_for_each(|(index, element)| entered(Segment::Index(index), element, columns, row)),
        Value::Struct(Struct { data: Data::Struct { fields }, .. }) => fields.into_iter().try_for_each(|(name, field)| entered(Segment::Name(name), field, columns, row)),
        Value::Map(entries) => entries.into_iter().try_for_each(|(key, entry)| entered(Segment::try_from(key)?, entry, columns, row)),
        Value::Enum(Enum { name, variant, data: data @ (Data::NewType { .. } | Data::Tuple { .. } | Data::Struct { .. }), .. }) =>
            entered(Segment::Name(variant), Value::Struct(Box::new(Struct { name, data })), columns, row),
        leaf @ (Value::Unit
        | Value::Bool(_)
        | Value::Number(_)
        | Value::Char(_)
        | Value::String(_)
        | Value::Bytes(_)
        | Value::Option(None)
        | Value::Seq(_)
        | Value::Tuple(_)
        | Value::Struct(_)
        | Value::Enum(_)) => {
            let (field, Columns { names, path }, Row { named, fields }) = (rendered(leaf)?, columns, row);
            *named |= path.iter().any(|segment| !matches!(segment, Segment::Index(_)));
            let entry = names.raw_entry_mut_v1().from_key(path.as_slice());
            let index = entry.index();
            entry.or_insert_with(|| (path.clone().into_boxed_slice(), path.iter().join(".").into_boxed_str()));
            fields.resize_with(fields.len().max(index + 1), || None);
            fields[index] = field;
            Ok(())
        }
    }
}

pub(crate) fn escaped(text: &str) -> String {
    text.chars()
        .flat_map(|character| match character {
            control if control.is_control() && control != '\n' => Either::Left(control.escape_default()),
            plain => Either::Right(iter::once(plain)),
        })
        .collect()
}

pub(crate) fn flattened(value: &impl Serialize, columns: &mut Columns) -> Result<Row, EncodingError> {
    let (known, mut row) = (columns.names.len(), Row::default());
    let walked = try bikeshed Result<(), EncodingError> { walked(Serializer::new().human_readable().serialize(value)?, columns, &mut row)? };
    walked.map(|()| row).inspect_err(|_| columns.names.truncate(known))
}
