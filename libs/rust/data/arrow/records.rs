use core::iter;
use std::sync::Arc;

use arrow::array::{Array as _, ArrayRef, AsArray as _, FixedSizeListArray, GenericListArray, MapArray, OffsetSizeTrait, StructArray, UInt64Array, make_array, new_null_array};
use arrow::compute::{CastOptions, cast_with_options, take};
use arrow::datatypes::{DataType, FieldRef, Schema};
use arrow::util::display::FormatOptions;
use arrow_array::RecordBatch;
use serde::de::DeserializeOwned;
use serde::de::value::MapDeserializer;
use validated::Validated;

use crate::RecordError;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const STRICT: CastOptions<'static> = CastOptions { safe: false, format_options: FormatOptions::new() };

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn rows<T>(schema: &Schema, batch: &RecordBatch, position: impl Fn(usize, &str) -> Option<usize>) -> Result<Vec<T>, RecordError>
where T: DeserializeOwned {
    let fields = schema.fields();
    let source = batch.schema_ref().fields();
    let arrays = batch.columns();
    let columns = fields
        .iter()
        .enumerate()
        .map(|(index, field)| {
            aligned(field, position(index, field.name()).map(|index| (&source[index], &arrays[index])), batch.num_rows())
                .and_then(|array| match (field.is_nullable(), &array) {
                    (false, array) if let rows @ 1.. = array.logical_null_count() => Err(RecordError::Nulls { rows }),
                    _ => Ok(array),
                })
                .map_err(|error| (field.clone(), error))
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(|columns| RecordError::Columns { found: batch.schema(), columns })?;
    match columns.as_slice() {
        [] => iter::repeat_with(|| T::deserialize(MapDeserializer::new(iter::empty::<(&str, &str)>()))).take(batch.num_rows()).collect(),
        aligned @ [_, ..] => serde_arrow::from_arrow(fields, aligned),
    }
    .map_err(RecordError::from)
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
    fn list_values<Offset>(list: &GenericListArray<Offset>, field: &FieldRef) -> Result<ArrayRef, RecordError>
    where Offset: OffsetSizeTrait {
        let masked = list.nulls().is_some_and(|nulls| nulls.iter().zip(list.offsets().lengths()).any(|(valid, len)| !valid && len != 0));
        let compacted = masked.then(|| take(list, &UInt64Array::from_iter_values(0..list.len() as u64), None)).transpose()?;
        let list = compacted.as_ref().map_or(list, |array| array.as_list::<Offset>());
        let start = list.offsets().first();
        let len = (list.offsets().last() - start).as_usize();
        let values = (start.as_usize() != 0 || len != list.values().len()).then(|| list.values().slice(start.as_usize(), len));
        let values = conformed(field, list.value_field(), values.as_ref().unwrap_or(list.values()))?;
        Ok(Arc::new(GenericListArray::try_new(field.clone(), list.offsets().clone().subtract(start), values, list.nulls().cloned())?))
    }
    let [into, from] = [expected, found].map(|side| (side.extension_type_name(), side.extension_type_metadata().filter(|metadata| !metadata.is_empty())));
    match (expected.data_type(), array.data_type()) {
        (target, DataType::Null) if from == (None, None) || from == into => Ok(new_null_array(target, array.len())),
        _ if from != into => Err(RecordError::Extension { expected: expected.clone(), found: found.clone() }),
        (target, source) if target == source => Ok(array.clone()),
        (_, DataType::Dictionary(_, values)) if values.is_nested() => conformed(expected, found, &cast_with_options(array, values, &STRICT)?),
        (_, DataType::RunEndEncoded(_, values)) if values.data_type().is_nested() => conformed(expected, found, &cast_with_options(array, values.data_type(), &STRICT)?),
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
            let pairs = maps.entries();
            let columns = vec![conformed(key, pairs.field(0), maps.keys())?, conformed(value, pairs.field(1), maps.values())?];
            let pairs = StructArray::try_new(fields.clone(), columns, pairs.nulls().cloned())?;
            Ok(Arc::new(MapArray::try_new(entries.clone(), maps.offsets().clone(), pairs, maps.nulls().cloned(), *sorted)?))
        }
        (target @ (DataType::List(_) | DataType::LargeList(_)), DataType::ListView(found_item) | DataType::LargeListView(found_item)) => {
            let listed = match target {
                DataType::List(_) => DataType::List(found_item.clone()),
                _ => DataType::LargeList(found_item.clone()),
            };
            conformed(expected, found, &cast_with_options(array, &listed, &STRICT)?)
        }
        (target, source) if let (Some(item), Some(found_item)) = (item(target), item(source)) => {
            let listed = match source {
                DataType::List(_) => list_values(array.as_list::<i32>(), item)?,
                DataType::LargeList(_) => list_values(array.as_list::<i64>(), item)?,
                DataType::FixedSizeList(_, size) => {
                    let list = array.as_fixed_size_list();
                    let values = conformed(item, found_item, list.values())?;
                    Arc::new(FixedSizeListArray::try_new_with_length(item.clone(), *size, values, list.nulls().cloned(), list.len())?)
                }
                _ => {
                    let listed = match source {
                        DataType::ListView(_) => DataType::ListView(item.clone()),
                        _ => DataType::LargeListView(item.clone()),
                    };
                    let data = array.to_data();
                    let values = conformed(item, found_item, &make_array(data.child_data()[0].clone()))?;
                    make_array(data.into_builder().data_type(listed).child_data(vec![values.to_data()]).build()?)
                }
            };
            match listed.data_type() {
                result if result == target => Ok(listed),
                _ => Ok(cast_with_options(&listed, target, &STRICT)?),
            }
        }
        (target, source) if source.is_nested() || item(target).is_some_and(|item| item.extension_type_name().is_some()) => Err(RecordError::Shape { expected: target.clone(), found: source.clone() }),
        (target, _) => Ok(cast_with_options(array, target, &STRICT)?),
    }
}
