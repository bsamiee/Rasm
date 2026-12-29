use core::iter;

use serde_core::de::value::{Error, MapAccessDeserializer, MapDeserializer, SeqDeserializer, StrDeserializer};
use serde_core::de::{Deserializer, IntoDeserializer, Visitor};
use serde_core::forward_to_deserialize_any;
use typst::foundations::{Dict, Repr as _, Value};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Native<'value>(pub(super) &'value Value);

impl<'value> Native<'value> {
    fn fields(dict: &'value Dict) -> impl Iterator<Item = (&'value str, Self)> { dict.iter().map(|(key, value)| (key.as_str(), Self(value))) }
}

impl IntoDeserializer<'_, Error> for Native<'_> {
    type Deserializer = Self;

    fn into_deserializer(self) -> Self { self }
}

impl<'de> Deserializer<'de> for Native<'_> {
    type Error = Error;

    fn deserialize_any<V>(self, visitor: V) -> Result<V::Value, Error>
    where V: Visitor<'de> {
        match self.0 {
            Value::None => visitor.visit_unit(),
            Value::Bool(value) => visitor.visit_bool(*value),
            Value::Int(value) => visitor.visit_i64(*value),
            Value::Decimal(value) if value.is_integer() => match i64::try_from(*value) {
                Ok(number) => visitor.visit_i64(number),
                Err(_) => {
                    let number = value.trunc().to_string().replace(typst::foundations::repr::MINUS_SIGN, "-").parse::<i128>().map_err(serde_core::de::Error::custom)?;
                    match number.checked_cast() {
                        Some(number) => visitor.visit_u64(number),
                        None => visitor.visit_i128(number),
                    }
                }
            },
            Value::Float(value) => visitor.visit_f64(*value),
            Value::Str(value) => visitor.visit_str(value.as_str()),
            Value::Symbol(value) => visitor.visit_str(value.get()),
            Value::Bytes(value) => visitor.visit_bytes(value.as_slice()),
            Value::Array(values) => SeqDeserializer::new(values.iter().map(Native)).deserialize_any(visitor),
            Value::Dict(values) => MapDeserializer::new(Self::fields(values)).deserialize_any(visitor),
            Value::Content(content) => {
                let function = Value::Str(content.func().name().into());
                MapDeserializer::new(iter::once(("func", Native(&function))).chain(Native::fields(&content.fields()))).deserialize_any(visitor)
            }
            value => visitor.visit_str(&value.repr()),
        }
    }

    fn deserialize_option<V>(self, visitor: V) -> Result<V::Value, Error>
    where V: Visitor<'de> {
        match self.0 {
            Value::None => visitor.visit_none(),
            _ => visitor.visit_some(self),
        }
    }

    fn deserialize_newtype_struct<V>(self, _: &'static str, visitor: V) -> Result<V::Value, Error>
    where V: Visitor<'de> {
        visitor.visit_newtype_struct(self)
    }

    fn deserialize_seq<V>(self, visitor: V) -> Result<V::Value, Error>
    where V: Visitor<'de> {
        match self.0 {
            Value::Bytes(bytes) => SeqDeserializer::new(bytes.as_slice().iter().copied()).deserialize_any(visitor),
            _ => self.deserialize_any(visitor),
        }
    }

    fn deserialize_tuple<V>(self, _: usize, visitor: V) -> Result<V::Value, Error>
    where V: Visitor<'de> {
        self.deserialize_seq(visitor)
    }

    fn deserialize_tuple_struct<V>(self, _: &'static str, _: usize, visitor: V) -> Result<V::Value, Error>
    where V: Visitor<'de> {
        self.deserialize_seq(visitor)
    }

    fn deserialize_enum<V>(self, name: &'static str, variants: &'static [&'static str], visitor: V) -> Result<V::Value, Error>
    where V: Visitor<'de> {
        match self.0 {
            Value::Str(variant) => StrDeserializer::new(variant.as_str()).deserialize_enum(name, variants, visitor),
            Value::Dict(value) if value.len() == 1 => MapAccessDeserializer::new(MapDeserializer::new(Self::fields(value))).deserialize_enum(name, variants, visitor),
            value => Err(serde_core::de::Error::custom(format_args!("expected a variant name or single-entry dictionary for {name}, found {}", value.ty()))),
        }
    }

    fn deserialize_ignored_any<V>(self, visitor: V) -> Result<V::Value, Error>
    where V: Visitor<'de> {
        visitor.visit_unit()
    }

    fn is_human_readable(&self) -> bool { false }

    forward_to_deserialize_any! {
        bool i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64 char
        str string bytes byte_buf unit unit_struct map struct identifier
    }
}
