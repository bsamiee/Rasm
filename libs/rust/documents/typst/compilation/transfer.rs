use core::fmt::Display;
use core::iter;

use serde_content::{Data, Number};
use serde_core::de::value::{Error, MapAccessDeserializer, MapDeserializer, SeqDeserializer, StrDeserializer};
use serde_core::de::{Deserializer, IntoDeserializer, Visitor};
use serde_core::forward_to_deserialize_any;
use serde_path_to_error::Segment;
use typst::foundations::{Bytes, Decimal, Dict, Repr, Str, Value};

use crate::TypstError;

// --- [INPUTS] ---------------------------------------------------------------------------

struct InputError {
    path: Vec<Segment>,
    source: Error,
}

pub(super) fn input(value: serde_content::Value<'_>) -> Result<Dict, TypstError> {
    native(value)
        .and_then(|value| match value {
            Value::Dict(dict) => Ok(dict),
            other => Err(refuse(format_args!("expected a dictionary, found {}", other.ty()))),
        })
        .map_err(|InputError { mut path, source }| {
            path.reverse();
            TypstError::Input { path, source }
        })
}

fn native(value: serde_content::Value<'_>) -> Result<Value, InputError> {
    match value {
        serde_content::Value::Unit | serde_content::Value::Option(None) => Ok(Value::None),
        serde_content::Value::Bool(value) => Ok(Value::Bool(value)),
        serde_content::Value::Number(value) => number(value),
        serde_content::Value::Char(value) => Ok(Value::Str(value.into())),
        serde_content::Value::String(value) => Ok(Value::Str(value.into())),
        serde_content::Value::Bytes(value) => Ok(Value::Bytes(Bytes::new(value.into_owned()))),
        serde_content::Value::Seq(values) | serde_content::Value::Tuple(values) => sequence(values),
        serde_content::Value::Map(entries) => object(entries.into_iter().map(|(key, value)| string_key(key).map(|key| (key, value)))),
        serde_content::Value::Option(Some(value)) => native(*value),
        serde_content::Value::Struct(value) => data(value.data),
        serde_content::Value::Enum(value) => {
            let key = Str::from(value.variant);
            match value.data {
                Data::Unit => Ok(Value::Str(key)),
                payload => at(|| Segment::Enum { variant: key.as_str().to_owned() }, data(payload))
                    .map(|value| Value::Dict(iter::once((key, value)).collect())),
            }
        }
    }
}

fn data(data: Data<'_>) -> Result<Value, InputError> {
    match data {
        Data::Unit => Ok(Value::None),
        Data::NewType { value } => native(value),
        Data::Tuple { values } => sequence(values),
        Data::Struct { fields } => object(fields.into_iter().map(|(key, value)| Ok((key.into(), value)))),
    }
}

fn sequence(values: Vec<serde_content::Value<'_>>) -> Result<Value, InputError> {
    values.into_iter()
        .enumerate()
        .map(|(index, value)| at(|| Segment::Seq { index }, native(value)))
        .collect::<Result<_, _>>()
        .map(Value::Array)
}

fn object<'value>(entries: impl Iterator<Item = Result<(Str, serde_content::Value<'value>), InputError>>) -> Result<Value, InputError> {
    entries.map(|entry| {
        let (key, value) = entry?;
        let value = at(|| Segment::Map { key: key.as_str().to_owned() }, native(value))?;
        Ok((key, value))
    })
    .collect::<Result<_, _>>()
    .map(Value::Dict)
}

fn string_key(key: serde_content::Value<'_>) -> Result<Str, InputError> {
    at(|| Segment::Unknown, native(key).and_then(|key| match key {
        Value::Str(key) => Ok(key),
        other => Err(refuse(format_args!("expected a string dictionary key, found {}", other.ty()))),
    }))
}

fn number(number: Number) -> Result<Value, InputError> {
    match number {
        Number::I8(value) => Ok(Value::Int(value.into())),
        Number::I16(value) => Ok(Value::Int(value.into())),
        Number::I32(value) => Ok(Value::Int(value.into())),
        Number::I64(value) => Ok(Value::Int(value)),
        Number::U8(value) => Ok(Value::Int(value.into())),
        Number::U16(value) => Ok(Value::Int(value.into())),
        Number::U32(value) => Ok(Value::Int(value.into())),
        Number::U64(value) => integer(value),
        Number::I128(value) => integer(value),
        Number::U128(value) => integer(value),
        Number::F32(value) => Ok(Value::Float(value.into())),
        Number::F64(value) => Ok(Value::Float(value)),
        other => Err(refuse(format_args!("unsupported numeric value {other:?}"))),
    }
}

fn integer(value: impl Copy + Display + TryInto<i64>) -> Result<Value, InputError> {
    match value.try_into() {
        Ok(value) => Ok(Value::Int(value)),
        Err(_) => value.to_string().parse::<Decimal>().map(Value::Decimal)
            .map_err(|_| refuse(format_args!("integer {value} exceeds Typst's exact numeric range"))),
    }
}

fn at<T>(segment: impl FnOnce() -> Segment, result: Result<T, InputError>) -> Result<T, InputError> {
    result.map_err(|mut error| {
        error.path.push(segment());
        error
    })
}

fn refuse(message: impl Display) -> InputError {
    InputError { path: Vec::new(), source: serde_core::de::Error::custom(message) }
}

// --- [QUERIES] --------------------------------------------------------------------------

pub(super) struct Native<'value>(pub(super) &'value Value);

impl IntoDeserializer<'_, Error> for Native<'_> {
    type Deserializer = Self;

    fn into_deserializer(self) -> Self { self }
}

impl<'de> Deserializer<'de> for Native<'_> {
    type Error = Error;

    fn deserialize_any<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, Error> {
        match self.0 {
            Value::None => visitor.visit_unit(),
            Value::Bool(value) => visitor.visit_bool(*value),
            Value::Int(value) => visitor.visit_i64(*value),
            Value::Decimal(value) => match decimal_integer(*value) {
                Some(number) => match (i64::try_from(number), u64::try_from(number)) {
                    (Ok(number), _) => visitor.visit_i64(number),
                    (_, Ok(number)) => visitor.visit_u64(number),
                    (Err(_), Err(_)) => visitor.visit_i128(number),
                },
                None => visitor.visit_str(&self.0.repr()),
            },
            Value::Float(value) => visitor.visit_f64(*value),
            Value::Str(value) => visitor.visit_str(value.as_str()),
            Value::Symbol(value) => visitor.visit_str(value.get()),
            Value::Bytes(value) => visitor.visit_bytes(value.as_slice()),
            Value::Array(values) => SeqDeserializer::new(values.iter().map(Native)).deserialize_any(visitor),
            Value::Dict(values) => MapDeserializer::new(values.iter().map(|(key, value)| (key.as_str(), Native(value)))).deserialize_any(visitor),
            Value::Content(content) => {
                let function = Value::Str(content.func().name().into());
                MapDeserializer::new(iter::once(("func", Native(&function))).chain(content.fields().iter().map(|(key, value)| (key.as_str(), Native(value)))))
                    .deserialize_any(visitor)
            }
            value => visitor.visit_str(&value.repr()),
        }
    }

    fn deserialize_option<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, Error> {
        match self.0 {
            Value::None => visitor.visit_none(),
            _ => visitor.visit_some(self),
        }
    }

    fn deserialize_newtype_struct<V: Visitor<'de>>(self, _: &'static str, visitor: V) -> Result<V::Value, Error> {
        visitor.visit_newtype_struct(self)
    }

    fn deserialize_seq<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, Error> {
        match self.0 {
            Value::Bytes(bytes) => SeqDeserializer::new(bytes.as_slice().iter().copied()).deserialize_any(visitor),
            _ => self.deserialize_any(visitor),
        }
    }

    fn deserialize_tuple<V: Visitor<'de>>(self, _: usize, visitor: V) -> Result<V::Value, Error> {
        self.deserialize_seq(visitor)
    }

    fn deserialize_tuple_struct<V: Visitor<'de>>(self, _: &'static str, _: usize, visitor: V) -> Result<V::Value, Error> {
        self.deserialize_seq(visitor)
    }

    fn deserialize_enum<V: Visitor<'de>>(self, name: &'static str, variants: &'static [&'static str], visitor: V) -> Result<V::Value, Error> {
        match self.0 {
            Value::Str(variant) => StrDeserializer::new(variant.as_str()).deserialize_enum(name, variants, visitor),
            Value::Dict(value) if value.len() == 1 => MapAccessDeserializer::new(MapDeserializer::new(value.iter().map(|(key, value)| (key.as_str(), Native(value)))))
                .deserialize_enum(name, variants, visitor),
            value => Err(serde_core::de::Error::custom(format_args!("expected a variant name or single-entry dictionary for {name}, found {}", value.ty()))),
        }
    }

    fn deserialize_ignored_any<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, Error> {
        visitor.visit_unit()
    }

    fn is_human_readable(&self) -> bool { false }

    forward_to_deserialize_any! {
        bool i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64 char
        str string bytes byte_buf unit unit_struct map struct identifier
    }
}

fn decimal_integer(value: Decimal) -> Option<i128> {
    value.is_integer().then_some(value).and_then(|value| {
        value.abs().trunc().to_string().parse::<i128>().ok().map(|magnitude| match value.is_negative() {
            true => -magnitude,
            false => magnitude,
        })
    })
}
