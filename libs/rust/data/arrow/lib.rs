#![feature(array_try_map, default_field_values, error_reporter, iterator_try_collect, option_get_or_try_insert_with, try_blocks_heterogeneous)]

use core::iter;
use core::time::Duration;
use std::error::Report;
use std::fmt;
use std::sync::Arc;

use arrow::array::{Array as _, ArrayRef, AsArray as _, GenericListArray, MapArray, OffsetSizeTrait, StructArray, UInt64Array, make_array, new_null_array};
use arrow::compute::{CastOptions, cast_with_options, take};
use arrow::datatypes::{DataType, Field, FieldRef, Fields, Schema, SchemaRef, TimeUnit};
use arrow::error::ArrowError;
use arrow::record_batch::RecordBatch;
use arrow::util::display::FormatOptions;
use arrow_schema::extension::{ExtensionType, Uuid};
use jiff::Timestamp;
use jiff::tz::TimeZone;
use newtype_uuid::{TypedUuid, TypedUuidKind};
use nonempty_collections::NEVec;
use parquet::errors::ParquetError;
use serde::de::DeserializeOwned;
use serde::de::value::MapDeserializer;
use serde::{Deserializer, Serializer};
use serde_with::{Bytes, DeserializeAs, SerializeAs};
use uom::si::{self, Dimension, Quantity, Unit as _};
use uom::typenum::Integer;
use uuid::ClockSequence;
use validated::Validated;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Record {
    fn schema() -> SchemaRef;
}

pub trait Column {
    fn field(name: String) -> Field;
}

impl<K> Column for TypedUuid<K>
where K: TypedUuidKind
{
    fn field(name: String) -> Field { Field::new(name, DataType::FixedSizeBinary(16), false).with_extension_type(Uuid) }
}

impl Column for Timestamp {
    fn field(name: String) -> Field { Field::new(name, DataType::Timestamp(TimeUnit::Nanosecond, TimeZone::UTC.iana_name().map(Arc::from)), false) }
}

impl<D, U> Column for Quantity<D, U, f64>
where
    D: Dimension + ?Sized,
    U: si::Units<f64> + ?Sized,
{
    fn field(name: String) -> Field {
        use itertools::Itertools as _;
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

impl<C> Column for Option<C>
where C: Column
{
    fn field(name: String) -> Field { C::field(name).with_nullable(true) }
}

impl<C> Column for Vec<C>
where C: Column
{
    fn field(name: String) -> Field { Field::new_list(name, C::field(Field::LIST_FIELD_DEFAULT_NAME.to_owned()), false) }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRICT: CastOptions<'static> = CastOptions { safe: false, format_options: FormatOptions::new() };

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Key;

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
        (*data_type == DataType::Float64).ok_or_else(|| ArrowError::InvalidArgumentError(format!("{} extension type stores {}, found {data_type}", Self::NAME, DataType::Float64)))
    }

    fn try_new(data_type: &DataType, metadata: Self::Metadata) -> Result<Self, ArrowError> {
        let units = Self(metadata);
        units.supports_data_type(data_type).map(|()| units)
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum TablesError {
    #[error("columns refuse their record types{}", fmt::from_fn(|formatter| .columns.iter().try_for_each(|(column, source)| write!(formatter, "\n{}: {}", column.name(), Report::new(source)))))]
    Columns { found: SchemaRef, columns: NEVec<(FieldRef, Self)> },
    #[error("required column is absent")]
    Absent,
    #[error("required column holds nulls in {rows} rows")]
    Nulls { rows: usize },
    #[error(
        "extension {:?} with metadata {:?} differs from the record's {:?} with metadata {:?}",
        .found.extension_type_name(),
        .found.extension_type_metadata(),
        .expected.extension_type_name(),
        .expected.extension_type_metadata(),
    )]
    Extension { expected: FieldRef, found: FieldRef },
    #[error("{found} does not conform to {expected}")]
    Shape { expected: DataType, found: DataType },
    #[error("member {}", .field.name())]
    Member { field: FieldRef, source: Box<Self> },
    #[error("record holds no uuid key column {column}")]
    KeyColumn { column: String },
    #[error("instant {at} precedes the Unix epoch a version 7 key encodes")]
    Key { at: Timestamp, source: jiff::Error },
    #[error(transparent)]
    Arrow(#[from] ArrowError),
    #[error(transparent)]
    Records(#[from] serde_arrow::Error),
    #[error(transparent)]
    Parquet(#[from] ParquetError),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn decode<T>(batch: &RecordBatch) -> Result<Vec<T>, TablesError>
where T: Record + DeserializeOwned {
    rows(&T::schema(), batch)
}

pub fn key<K, C>(context: &C, at: Timestamp) -> Result<TypedUuid<K>, TablesError>
where
    K: TypedUuidKind,
    C: ClockSequence<Output: Into<u128>> + ?Sized,
{
    Duration::try_from(at.as_duration()).map(|since| TypedUuid::new_v7(uuid::Timestamp::from_unix(context, since.as_secs(), since.subsec_nanos()))).map_err(|source| TablesError::Key { at, source })
}

fn rows<T>(schema: &Schema, batch: &RecordBatch) -> Result<Vec<T>, TablesError>
where T: DeserializeOwned {
    let columns = schema
        .fields()
        .iter()
        .map(|field| {
            column(field, batch.schema_ref().fields(), batch.columns(), batch.num_rows())
                .and_then(|column| match (!field.is_nullable()).then(|| column.logical_null_count()) {
                    None | Some(0) => Ok(column),
                    Some(rows) => Err(TablesError::Nulls { rows }),
                })
                .map_err(|source| (Arc::clone(field), source))
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(|columns| TablesError::Columns { found: batch.schema(), columns })?;
    if columns.is_empty() {
        iter::repeat_with(|| T::deserialize(MapDeserializer::new(iter::empty::<(&str, &str)>()))).take(batch.num_rows()).collect()
    } else {
        serde_arrow::from_arrow(schema.fields(), &columns)
    }
    .map_err(TablesError::from)
}

fn column(expected: &Field, found: &Fields, columns: &[ArrayRef], rows: usize) -> Result<ArrayRef, TablesError> {
    fn conformed(expected: &Field, found: &Field, array: &ArrayRef) -> Result<ArrayRef, TablesError> {
        const fn item(data_type: &DataType) -> Option<&FieldRef> {
            match data_type {
                DataType::List(item) | DataType::LargeList(item) | DataType::ListView(item) | DataType::LargeListView(item) | DataType::FixedSizeList(item, _) => Some(item),
                _ => None,
            }
        }
        fn whole<Offset>(list: &GenericListArray<Offset>) -> bool
        where Offset: OffsetSizeTrait {
            list.null_count() == 0 && list.offsets().first().as_usize() == 0 && list.offsets().last().as_usize() == list.values().len()
        }
        let [into, from] = [expected, found].map(|side| (side.extension_type_name(), side.extension_type_metadata().filter(|metadata| !metadata.is_empty())));
        match (expected.data_type(), array.data_type()) {
            (target, DataType::Null) if from == (None, None) || from == into => Ok(new_null_array(target, array.len())),
            _ if from != into => Err(TablesError::Extension { expected: Arc::new(expected.clone()), found: Arc::new(found.clone()) }),
            (target, source) if target == source => Ok(Arc::clone(array)),
            (_, DataType::Dictionary(_, values)) if values.is_nested() => conformed(expected, found, &cast_with_options(array, values, &STRICT)?),
            (_, DataType::RunEndEncoded(_, values)) if values.data_type().is_nested() => conformed(expected, found, &cast_with_options(array, values.data_type(), &STRICT)?),
            (DataType::Struct(fields), DataType::Struct(_)) => {
                let structs = array.as_struct();
                let columns = fields
                    .iter()
                    .map(|field| column(field, structs.fields(), structs.columns(), structs.len()).map_err(|source| TablesError::Member { field: Arc::clone(field), source: Box::new(source) }))
                    .try_collect::<Vec<_>>()?;
                Ok(Arc::new(StructArray::try_new_with_length(fields.clone(), columns, structs.nulls().cloned(), structs.len())?))
            }
            (DataType::Map(entries, sorted), DataType::Map(_, order))
                if sorted == order
                    && let DataType::Struct(fields) = entries.data_type()
                    && let [key, value] = &**fields =>
            {
                let maps = array.as_map();
                let (found_key, found_value) = maps.entries_fields();
                let columns = vec![conformed(key, found_key, maps.keys())?, conformed(value, found_value, maps.values())?];
                let pairs = StructArray::try_new(fields.clone(), columns, maps.entries().nulls().cloned())?;
                Ok(Arc::new(MapArray::try_new(Arc::clone(entries), maps.offsets().clone(), pairs, maps.nulls().cloned(), *sorted)?))
            }
            (target, source) if let (Some(item), Some(found_item)) = (item(target), item(source)) => {
                let visible = array.as_list_opt::<i32>().is_none_or(whole) && array.as_list_opt::<i64>().is_none_or(whole);
                let data = if visible { array.to_data() } else { take(array, &UInt64Array::from_iter_values((0..).take(array.len())), None)?.to_data() };
                let items = data.child_data().iter().map(|child| conformed(item, found_item, &make_array(child.clone())).map(|values| values.to_data())).try_collect::<Vec<_>>()?;
                let listed = match source {
                    DataType::LargeList(_) => DataType::LargeList(Arc::clone(item)),
                    DataType::ListView(_) => DataType::ListView(Arc::clone(item)),
                    DataType::LargeListView(_) => DataType::LargeListView(Arc::clone(item)),
                    DataType::FixedSizeList(_, size) => DataType::FixedSizeList(Arc::clone(item), *size),
                    _ => DataType::List(Arc::clone(item)),
                };
                Ok(cast_with_options(&make_array(data.into_builder().data_type(listed).child_data(items).build()?), target, &STRICT)?)
            }
            (target, source) if source.is_nested() || item(target).is_some_and(|item| item.extension_type_name().is_some()) =>
                Err(TablesError::Shape { expected: target.clone(), found: source.clone() }),
            (target, _) => Ok(cast_with_options(array, target, &STRICT)?),
        }
    }
    match iter::zip(found, columns).find(|(field, _)| field.name() == expected.name()) {
        Some((field, array)) => conformed(expected, field, array),
        None if expected.is_nullable() => Ok(new_null_array(expected.data_type(), rows)),
        None => Err(TablesError::Absent),
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod storage;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use storage::{Scan, lookup, properties, read, write};
