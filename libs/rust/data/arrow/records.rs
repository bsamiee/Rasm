use core::iter;
use std::borrow::Cow;
use std::sync::Arc;

use arrow::array::{Array, ArrayRef, AsArray as _, GenericListArray, LargeListArray, MapArray, MutableArrayData, OffsetSizeTrait, StructArray, make_array, new_empty_array, new_null_array};
use arrow::buffer::{NullBuffer, OffsetBuffer};
use arrow::compute::{CastOptions, cast_with_options};
use arrow::datatypes::{DataType, FieldRef, Fields, SchemaRef};
use arrow::error::ArrowError;
use arrow::util::display::FormatOptions;
use arrow_array::RecordBatch;
use serde_core::de::DeserializeOwned;
use serde_core::de::value::MapDeserializer;
use validated::Validated;

use crate::RecordError;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Record {
    fn schema() -> SchemaRef;

    fn decode(batch: &RecordBatch) -> Result<Vec<Self>, RecordError>
    where Self: Sized + DeserializeOwned {
        Projection::new(Self::schema().fields(), batch.schema_ref()).decode(batch)
    }
}

pub(super) struct Projection {
    fields: Fields,
    source: SchemaRef,
    positions: Vec<Option<usize>>,
}

impl Projection {
    pub(super) fn new(fields: &Fields, source: &SchemaRef) -> Self {
        let positions = fields.iter().map(|field| source.fields().find(field.name()).map(|(position, _)| position)).collect();
        Self { fields: fields.clone(), source: source.clone(), positions }
    }

    pub(super) fn positions(&self) -> impl Iterator<Item = usize> + Clone + '_ { self.positions.iter().copied().flatten() }

    pub(super) fn columns<'batch>(&self, batch: Option<&'batch RecordBatch>) -> Result<Cow<'batch, [ArrayRef]>, RecordError> {
        let rows = batch.map_or(0, RecordBatch::num_rows);
        let find = |index: usize| {
            let declared = &self.source.fields()[index];
            let array = batch.map_or_else(|| Cow::Owned(new_empty_array(declared.data_type())), |batch| Cow::Borrowed(batch.column(index)));
            (declared, array)
        };

        let conform = |(field, position): (&FieldRef, Option<usize>)| {
            let found = position.map(find);
            aligned(field, found.as_ref().map(|(declared, array)| (*declared, array.as_ref())), rows)
                .and_then(|array| match array {
                    array
                        if !field.is_nullable()
                            && let null_rows @ 1.. = array.logical_null_count() =>
                        Err(RecordError::Nulls { rows: null_rows }),
                    array => Ok(array),
                })
                .map_err(|error| (field.clone(), error))
        };

        match batch {
            Some(batch)
                if self.fields == *self.source.fields()
                    && self.positions.iter().copied().eq((0..self.fields.len()).map(Some))
                    && self.fields.iter().zip(batch.columns()).all(|(field, array)| field.is_nullable() || array.logical_null_count() == 0) =>
                Ok(Cow::Borrowed(batch.columns())),
            _ => self
                .fields
                .iter()
                .zip(self.positions.iter().copied())
                .map(conform)
                .collect::<Validated<Vec<_>, _>>()
                .ok()
                .map(Cow::Owned)
                .map_err(|columns| RecordError::Columns { found: self.source.clone(), columns }),
        }
    }

    pub(super) fn decode<T>(&self, batch: &RecordBatch) -> Result<Vec<T>, RecordError>
    where T: DeserializeOwned {
        match self.fields.as_ref() {
            [] => iter::repeat_with(|| T::deserialize(MapDeserializer::new(iter::empty::<(&str, &str)>()))).take(batch.num_rows()).collect(),
            [_, ..] => serde_arrow::from_arrow(&self.fields, &self.columns(Some(batch))?),
        }
        .map_err(RecordError::from)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
            let (offsets, selected) = visible(maps.offsets(), maps.entries(), maps.nulls())?;
            let pairs = selected.as_ref().map_or(maps.entries(), |column| column.as_struct());
            let columns = itertools::izip!([key, value], pairs.fields(), pairs.columns()).map(|(field, source, column)| conformed(field, source, column)).collect::<Result<_, _>>()?;
            let values = StructArray::try_new(fields.clone(), columns, None)?;
            Ok(Arc::new(MapArray::try_new(entries.clone(), offsets, values, maps.nulls().cloned(), *sorted)?))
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

const fn item(data_type: &DataType) -> Option<&FieldRef> {
    match data_type {
        DataType::List(item) | DataType::LargeList(item) | DataType::ListView(item) | DataType::LargeListView(item) | DataType::FixedSizeList(item, _) => Some(item),
        _ => None,
    }
}

fn list_values<Offset>(list: &GenericListArray<Offset>, field: &FieldRef) -> Result<ArrayRef, RecordError>
where Offset: OffsetSizeTrait {
    let (offsets, selected) = visible(list.offsets(), list.values().as_ref(), list.nulls())?;
    let values = conformed(field, list.value_field(), selected.as_ref().unwrap_or(list.values()))?;
    Ok(Arc::new(GenericListArray::try_new(field.clone(), offsets, values, list.nulls().cloned())?))
}

fn visible<Offset>(offsets: &OffsetBuffer<Offset>, values: &dyn Array, nulls: Option<&NullBuffer>) -> Result<(OffsetBuffer<Offset>, Option<ArrayRef>), ArrowError>
where Offset: OffsetSizeTrait {
    let base = offsets.first();
    let bounds = base.as_usize()..offsets.last().as_usize();
    match nulls {
        Some(nulls) if nulls.null_count() != 0 && nulls.iter().zip(offsets.lengths()).any(|(valid, len)| !valid && len != 0) => {
            let lengths = offsets.lengths().zip(nulls.iter()).map(|(len, valid)| len * usize::from(valid));
            let offsets_for_visible = OffsetBuffer::<Offset>::from_lengths(lengths);
            let data = values.to_data();
            let mut selected = MutableArrayData::try_new(vec![&data], false, offsets_for_visible.last().as_usize())?;
            nulls.valid_slices().try_for_each(|(start, end)| selected.try_extend(0, offsets[start].as_usize(), offsets[end].as_usize()))?;
            Ok((offsets_for_visible, Some(make_array(selected.freeze()))))
        }
        _ if bounds.start == 0 && bounds.end == values.len() => Ok((offsets.clone(), None)),
        _ => Ok((offsets.clone().subtract(base), Some(values.slice(bounds.start, bounds.len())))),
    }
}
