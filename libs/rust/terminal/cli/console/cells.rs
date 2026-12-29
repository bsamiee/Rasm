use core::{iter, mem};
use std::borrow::Cow;

use comfy_table::{Cell, CellAlignment};
use indexmap::IndexMap;
use indexmap::map::raw_entry_v1::{RawEntryApiV1 as _, RawEntryMut};
use itertools::{Either, Itertools as _};
use serde_content::{Data, Enum, Number, Serializer, Struct, Value};
use serde_core::Serialize;

use super::{EncodingError, OutputError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, PartialEq, Eq, Hash, derive_more::Display)]
enum Segment {
    #[display("{_0}")]
    Name(Cow<'static, str>),
    #[display("{}", label.as_deref().unwrap_or(json))]
    Key { kind: mem::Discriminant<Value<'static>>, json: String, label: Option<Cow<'static, str>> },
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
                Ok(Self::Key { kind, label: field.map(|Field { text, .. }| text), json })
            }
        }
    }
}

struct Field {
    text: Cow<'static, str>,
    alignment: CellAlignment,
}

impl From<Field> for Cell {
    fn from(Field { text, alignment }: Field) -> Self { Self::new_owned(escaped(text).into_owned()).set_alignment(alignment) }
}

#[derive(Default)]
pub(super) struct Columns {
    names: IndexMap<Box<[Segment]>, Box<str>>,
    path: Vec<Segment>,
    fields: Vec<Option<Field>>,
}

impl Columns {
    pub(super) fn labels(&self) -> Option<impl Iterator<Item = &str>> { self.names.keys().any(|path| !matches!(path.as_ref(), [] | [Segment::Index(_)])).then(|| self.names.values().map(Box::as_ref)) }

    pub(super) fn values(&self) -> impl Iterator<Item = Option<&str>> { self.fields.iter().map(|field| field.as_ref().map(|field| field.text.as_ref())).pad_using(self.names.len(), |_| None) }

    pub(super) fn cells(&mut self) -> impl Iterator<Item = Cell> { self.fields.drain(..).map(|field| field.map_or_else(|| Cell::new("").set_alignment(CellAlignment::Left), Cell::from)) }

    pub(super) fn fill(&mut self, value: &impl Serialize, row: usize, fixed: bool) -> Result<(), OutputError> {
        let count = self.names.len();
        self.fields.clear();
        let value = Serializer::new().human_readable().serialize(value).map_err(|source| OutputError::Encode { row, source: source.into() })?;
        self.walk(value, row, fixed).inspect_err(|_| self.names.truncate(count))
    }

    fn walk(&mut self, value: Value<'static>, row: usize, fixed: bool) -> Result<(), OutputError> {
        let encode = |source: serde_json::Error| OutputError::Encode { row, source: EncodingError::from(source) };
        let root = self.path.is_empty();
        let mut enter = |segment, child| {
            self.path.push(segment);
            let result = self.walk(child, row, fixed);
            self.path.pop();
            result
        };
        match value {
            Value::Option(Some(inner)) => self.walk(*inner, row, fixed),
            Value::Struct(Struct { data: Data::NewType { value }, .. }) => self.walk(value, row, fixed),
            Value::Seq(values) | Value::Tuple(values) | Value::Struct(Struct { data: Data::Tuple { values }, .. }) if root =>
                values.into_iter().enumerate().try_for_each(|(index, element)| enter(Segment::Index(index), element)),
            Value::Struct(Struct { data: Data::Struct { fields }, .. }) => fields.into_iter().try_for_each(|(name, field)| enter(Segment::Name(name), field)),
            Value::Map(entries) => entries.into_iter().try_for_each(|(key, entry)| enter(Segment::try_from(key).map_err(encode)?, entry)),
            Value::Enum(Enum { name, variant, data: data @ (Data::NewType { .. } | Data::Tuple { .. } | Data::Struct { .. }), .. }) =>
                enter(Segment::Name(variant), Value::Struct(Box::new(Struct { name, data }))),
            leaf => {
                let field = rendered(leaf).map_err(encode)?;
                let entry = self.names.raw_entry_mut_v1().from_key(self.path.as_slice());
                match entry {
                    RawEntryMut::Vacant(_) if fixed => field.map_or(Ok(()), |_| Err(OutputError::Column { row, name: self.path.iter().join(".") })),
                    entry => {
                        let index = entry.index();
                        entry.or_insert_with(|| (self.path.clone().into_boxed_slice(), self.path.iter().join(".").into_boxed_str()));
                        self.fields.resize_with(self.fields.len().max(index + 1), || None);
                        self.fields[index] = field;
                        Ok(())
                    }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn escaped(text: Cow<'_, str>) -> Cow<'_, str> {
    let control = |character: char| character.is_control() && character != '\n';
    match text.find(control) {
        Some(start) => {
            let (prefix, rest) = text.split_at(start);
            let suffix = rest.chars().flat_map(|character| match character {
                character if control(character) => Either::Left(character.escape_default()),
                plain => Either::Right(iter::once(plain)),
            });
            let mut escaped = String::with_capacity(text.len());
            escaped.push_str(prefix);
            escaped.extend(suffix);
            Cow::Owned(escaped)
        }
        None => text,
    }
}

fn rendered(value: Value<'static>) -> Result<Option<Field>, serde_json::Error> {
    let textual = |text| Some(Field { text, alignment: CellAlignment::Left });
    match value {
        Value::Option(Some(inner)) => rendered(*inner),
        Value::Struct(Struct { data: Data::NewType { value }, .. }) => rendered(value),
        Value::Unit | Value::Option(None) | Value::Struct(Struct { data: Data::Unit, .. }) => Ok(None),
        Value::Number(Number::F32(number)) if !number.is_finite() => Ok(None),
        Value::Number(Number::F64(number)) if !number.is_finite() => Ok(None),
        Value::Number(number) => serde_json::to_string(&number).map(|text| Some(Field { text: Cow::Owned(text), alignment: CellAlignment::Right })),
        Value::Bool(flag) => Ok(textual(Cow::Borrowed(if flag { "true" } else { "false" }))),
        Value::Char(character) => Ok(textual(Cow::Owned(String::from(character)))),
        Value::String(value) => Ok(textual(value)),
        Value::Bytes(bytes) => Ok(textual(match bytes {
            Cow::Borrowed(bytes) => String::from_utf8_lossy(bytes),
            Cow::Owned(bytes) => Cow::Owned(String::from_utf8_lossy_owned(bytes)),
        })),
        Value::Enum(Enum { variant, data: Data::Unit, .. }) => Ok(textual(variant)),
        compound @ (Value::Seq(_) | Value::Map(_) | Value::Struct(_) | Value::Enum(_) | Value::Tuple(_)) => serde_json::to_string(&compound).map(Cow::Owned).map(textual),
    }
}
