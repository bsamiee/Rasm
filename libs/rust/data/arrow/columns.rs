use core::time::Duration;
use std::sync::Arc;

use arrow::datatypes::{ArrowNativeType as _, DataType, Field, TimeUnit};
use arrow::error::ArrowError;
use arrow_schema::extension::{ExtensionType, Uuid};
use itertools::Itertools as _;
use jiff::Timestamp;
use jiff::tz::TimeZone;
use newtype_uuid::{TypedUuid, TypedUuidKind};
use serde_core::{Deserializer, Serializer};
use serde_with::{Bytes, DeserializeAs, SerializeAs};
use uom::si::{self, Dimension, Quantity, Unit as _};
use uom::typenum::Integer;
use uuid::ClockSequence;

use crate::RecordError;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FIELDS]

pub trait Column {
    fn field(name: impl Into<String>) -> Field;
}

macro_rules! scalars {
    ($($native:ty => $data_type:expr),+ $(,)?) => {$(
        impl Column for $native {
            fn field(name: impl Into<String>) -> Field { Field::new(name, $data_type, false) }
        }
    )+};
}

scalars! {
    bool => DataType::Boolean,
    i8 => DataType::Int8, i16 => DataType::Int16, i32 => DataType::Int32, i64 => DataType::Int64,
    u8 => DataType::UInt8, u16 => DataType::UInt16, u32 => DataType::UInt32, u64 => DataType::UInt64,
    f32 => DataType::Float32, f64 => DataType::Float64,
    String => DataType::Utf8,
    Timestamp => DataType::Timestamp(TimeUnit::Nanosecond, TimeZone::UTC.iana_name().map(Arc::from)),
}

impl<C> Column for Option<C>
where C: Column
{
    fn field(name: impl Into<String>) -> Field { C::field(name).with_nullable(true) }
}

impl<C> Column for Vec<C>
where C: Column
{
    fn field(name: impl Into<String>) -> Field { Field::new_list(name, C::field(Field::LIST_FIELD_DEFAULT_NAME), false) }
}

// --- [KEYS]

impl<K> Column for TypedUuid<K>
where K: TypedUuidKind
{
    fn field(name: impl Into<String>) -> Field { Field::new(name, DataType::FixedSizeBinary(i32::usize_as(size_of::<uuid::Bytes>())), false).with_extension_type(Uuid) }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Key;

impl Key {
    pub fn at<K, C>(context: &C, at: Timestamp) -> Result<TypedUuid<K>, RecordError>
    where
        K: TypedUuidKind,
        C: ClockSequence<Output: Into<u128>> + ?Sized,
    {
        Duration::try_from(at.as_duration())
            .map(|since| TypedUuid::new_v7(uuid::Timestamp::from_unix(context, since.as_secs(), since.subsec_nanos())))
            .map_err(|source| RecordError::Key { at, source })
    }
}

impl<K> SerializeAs<TypedUuid<K>> for Key
where K: TypedUuidKind
{
    fn serialize_as<S>(source: &TypedUuid<K>, serializer: S) -> Result<S::Ok, S::Error>
    where S: Serializer {
        Bytes::serialize_as(source.as_bytes(), serializer)
    }
}

impl<'de, K> DeserializeAs<'de, TypedUuid<K>> for Key
where K: TypedUuidKind
{
    fn deserialize_as<D>(deserializer: D) -> Result<TypedUuid<K>, D::Error>
    where D: Deserializer<'de> {
        Bytes::deserialize_as(deserializer).map(TypedUuid::from_bytes)
    }
}

// --- [UNITS]

impl<D, U> Column for Quantity<D, U, f64>
where
    D: Dimension + ?Sized,
    U: si::Units<f64> + ?Sized,
{
    fn field(name: impl Into<String>) -> Field {
        let units = [
            (<D::L as Integer>::I32, U::length::abbreviation()),
            (<D::M as Integer>::I32, U::mass::abbreviation()),
            (<D::T as Integer>::I32, U::time::abbreviation()),
            (<D::I as Integer>::I32, U::electric_current::abbreviation()),
            (<D::Th as Integer>::I32, U::thermodynamic_temperature::abbreviation()),
            (<D::N as Integer>::I32, U::amount_of_substance::abbreviation()),
            (<D::J as Integer>::I32, U::luminous_intensity::abbreviation()),
        ]
        .into_iter()
        .filter(|&(exponent, _)| exponent != 0)
        .pad_using(1, |_| (1, "1"))
        .format_with(" ", |(exponent, symbol), emit| match exponent {
            1 => emit(&symbol),
            ..=0 | 2.. => emit(&format_args!("{symbol}{exponent}")),
        })
        .to_string();
        Field::new(name, DataType::Float64, false).with_extension_type(Units(units))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Units(String);

impl ExtensionType for Units {
    const NAME: &'static str = "rasm.units";

    type Metadata = String;

    fn metadata(&self) -> &Self::Metadata { &self.0 }

    fn serialize_metadata(&self) -> Option<String> { Some(self.0.clone()) }

    fn deserialize_metadata(metadata: Option<&str>) -> Result<Self::Metadata, ArrowError> {
        metadata.map(str::to_owned).ok_or_else(|| ArrowError::InvalidArgumentError(format!("{} extension type expects unit text", Self::NAME)))
    }

    fn supports_data_type(&self, data_type: &DataType) -> Result<(), ArrowError> {
        match data_type {
            DataType::Float64 => Ok(()),
            found => Err(ArrowError::InvalidArgumentError(format!("{} extension type stores {}, found {found}", Self::NAME, DataType::Float64))),
        }
    }

    fn try_new(data_type: &DataType, metadata: Self::Metadata) -> Result<Self, ArrowError> {
        let units = Self(metadata);
        units.supports_data_type(data_type).map(|()| units)
    }
}
