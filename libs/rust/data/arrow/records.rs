use core::borrow::Borrow;
use core::iter;
use std::borrow::Cow;
use std::sync::Arc;

use arrow::array::{Array, ArrayRef, AsArray as _, GenericListArray, LargeListArray, MapArray, OffsetSizeTrait, StructArray, UInt64Array, new_null_array};
use arrow::compute::{CastOptions, cast_with_options, take};
use arrow::datatypes::{ArrowNativeType as _, DataType, FieldRef, Fields, SchemaRef};
use arrow::error::ArrowError;
use arrow::util::display::FormatOptions;
use arrow_array::RecordBatch;
use serde::de::DeserializeOwned;
use serde::de::value::MapDeserializer;
use validated::Validated;

use crate::RecordError;

pub trait Record {
    fn schema() -> SchemaRef;

    fn decode(batch: &RecordBatch) -> Result<Vec<Self>, RecordError>
    where Self: Sized + DeserializeOwned {
        let schema = Self::schema();
        let fields = schema.fields();
        rows(fields, batch, positions(fields, batch.schema_ref().fields()))
    }
}

pub(super) fn positions<'fields>(expected: &'fields Fields, found: &'fields Fields) -> impl Iterator<Item = Option<usize>> + 'fields {
    expected.iter().map(move |field| found.find(field.name()).map(|(index, _)| index))
}

pub(super) fn rows<T>(fields: &Fields, batch: &RecordBatch, positions: impl IntoIterator<Item = Option<usize>>) -> Result<Vec<T>, RecordError>
where T: DeserializeOwned {
    match fields.as_ref() {
        [] => iter::repeat_with(|| T::deserialize(MapDeserializer::new(iter::empty::<(&str, &str)>()))).take(batch.num_rows()).collect(),
        [_, ..] => serde_arrow::from_arrow(fields, &columns(fields, batch.schema_ref(), batch.num_rows(), positions, |index| batch.column(index))?),
    }
    .map_err(RecordError::from)
}

pub(super) fn columns<A>(fields: &Fields, source: &SchemaRef, count: usize, positions: impl IntoIterator<Item = Option<usize>>, get: impl Fn(usize) -> A) -> Result<Vec<ArrayRef>, RecordError>
where A: Borrow<ArrayRef> {
    fields
        .iter()
        .zip(positions)
        .map(|(field, position)| {
            let found = position.map(|index| (&source.fields()[index], get(index)));
            aligned(field, found.as_ref().map(|(declared, column)| (*declared, column.borrow())), count)
                .and_then(|array| match field {
                    field
                        if !field.is_nullable()
                            && let rows @ 1.. = array.logical_null_count() =>
                        Err(RecordError::Nulls { rows }),
                    _ => Ok(array),
                })
                .map_err(|error| (field.clone(), error))
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(|columns| RecordError::Columns { found: source.clone(), columns })
}

pub(super) fn cast(array: &ArrayRef, target: &DataType) -> Result<ArrayRef, ArrowError> {
    match array.data_type() {
        source if source == target => Ok(array.clone()),
        _ => cast_with_options(array, target, &CastOptions { safe: false, format_options: FormatOptions::new() }),
    }
}

fn aligned(expected: &FieldRef, found: Option<(&FieldRef, &ArrayRef)>, rows: usize) -> Result<ArrayRef, RecordError> {
    match found {
        Some((field, array)) => conformed(expected, field, array),
        None if expected.is_nullable() => Ok(new_null_array(expected.data_type(), rows)),
        None => Err(RecordError::Absent),
    }
}

fn conformed(expected: &FieldRef, found: &FieldRef, array: &ArrayRef) -> Result<ArrayRef, RecordError> {
    const fn item(data_type: &DataType) -> Option<&FieldRef> {
        match data_type {
            DataType::List(item) | DataType::LargeList(item) | DataType::ListView(item) | DataType::LargeListView(item) | DataType::FixedSizeList(item, _) => Some(item),
            _ => None,
        }
    }
    fn compacted(array: &dyn Array, lengths: impl Iterator<Item = usize>) -> Result<Option<ArrayRef>, ArrowError> {
        array.nulls().filter(|nulls| nulls.iter().zip(lengths).any(|(valid, len)| !valid && len != 0)).map(|_| take(array, &UInt64Array::from_iter_values(0..array.len() as u64), None)).transpose()
    }
    fn list_values<Offset>(list: &GenericListArray<Offset>, field: &FieldRef) -> Result<ArrayRef, RecordError>
    where Offset: OffsetSizeTrait {
        let compacted = compacted(list, list.offsets().lengths())?;
        let list = compacted.as_ref().map_or(list, |array| array.as_list::<Offset>());
        let start = list.offsets().first();
        let len = (list.offsets().last() - start).as_usize();
        let values = match list.values() {
            values if start.as_usize() == 0 && len == values.len() => conformed(field, list.value_field(), values)?,
            values => conformed(field, list.value_field(), &values.slice(start.as_usize(), len))?,
        };
        Ok(Arc::new(GenericListArray::try_new(field.clone(), list.offsets().clone().subtract(start), values, list.nulls().cloned())?))
    }
    let [into, from] = [expected, found].map(|side| (side.extension_type_name(), side.extension_type_metadata().filter(|metadata| !metadata.is_empty())));
    match (expected.data_type(), array.data_type()) {
        (target, DataType::Null) if from == (None, None) || from == into => Ok(new_null_array(target, array.len())),
        _ if from != into => Err(RecordError::Extension { expected: expected.clone(), found: found.clone() }),
        (target, source) if target == source => Ok(array.clone()),
        (_, DataType::Dictionary(_, values)) if values.is_nested() => conformed(expected, found, &cast(array, values)?),
        (_, DataType::RunEndEncoded(_, values)) if values.data_type().is_nested() => conformed(expected, found, &cast(array, values.data_type())?),
        (DataType::Struct(fields), DataType::Struct(_)) => {
            let structs = array.as_struct();
            let columns = fields
                .iter()
                .map(|field| {
                    let member = structs.fields().find(field.name()).map(|(index, stated)| (stated, structs.column(index)));
                    aligned(field, member, structs.len()).map_err(|source| RecordError::Member { field: field.clone(), source: Box::new(source) })
                })
                .collect::<Result<Vec<_>, _>>()?;
            Ok(Arc::new(StructArray::try_new_with_length(fields.clone(), columns, structs.nulls().cloned(), structs.len())?))
        }
        (DataType::Map(entries, sorted), DataType::Map(_, order))
            if sorted == order
                && let DataType::Struct(fields) = entries.data_type()
                && let [key, value] = &**fields =>
        {
            let maps = array.as_map();
            let compacted = compacted(maps, maps.offsets().lengths())?;
            let maps = compacted.as_ref().map_or(maps, |column| column.as_map());
            let start = maps.offsets().first();
            let len = (maps.offsets().last() - start).as_usize();
            let pairs = match maps.entries() {
                pairs if start == 0 && len == pairs.len() => Cow::Borrowed(pairs),
                pairs => Cow::Owned(pairs.slice(start.as_usize(), len)),
            };
            let columns = itertools::izip!([key, value], pairs.fields(), pairs.columns()).map(|(field, source, column)| conformed(field, source, column)).collect::<Result<_, _>>()?;
            let values = StructArray::try_new(fields.clone(), columns, None)?;
            Ok(Arc::new(MapArray::try_new(entries.clone(), maps.offsets().clone().subtract(start), values, maps.nulls().cloned(), *sorted)?))
        }
        (target, DataType::ListView(field) | DataType::LargeListView(field)) if target.is_list() => conformed(expected, found, &cast(array, &DataType::LargeList(field.clone()))?),
        (target, DataType::List(_)) if let Some(item) = item(target) => cast(&list_values(array.as_list::<i32>(), item)?, target).map_err(RecordError::from),
        (target, DataType::LargeList(_)) if let Some(item) = item(target) => cast(&list_values(array.as_list::<i64>(), item)?, target).map_err(RecordError::from),
        (target, DataType::FixedSizeList(..)) if let Some(item) = item(target) =>
            cast(&list_values(&LargeListArray::from(array.as_fixed_size_list().clone()), item)?, target).map_err(RecordError::from),
        (target, source) if source.is_nested() || iter::successors(item(target), |field| item(field.data_type())).any(|field| field.extension_type_name().is_some()) =>
            Err(RecordError::Shape { expected: target.clone(), found: source.clone() }),
        (target, _) => cast(array, target).map_err(RecordError::from),
    }
}
