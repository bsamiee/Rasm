use core::iter;
use std::sync::Arc;

use arrow::array::{Array, ArrayRef, AsArray as _, GenericListArray, LargeListArray, MapArray, MutableArrayData, OffsetSizeTrait, StructArray, make_array, new_empty_array, new_null_array};
use arrow::buffer::{NullBuffer, OffsetBuffer};
use arrow::compute::{CastOptions, cast_with_options};
use arrow::datatypes::{DataType, FieldRef, Fields, SchemaRef};
use arrow::error::ArrowError;
use arrow_array::RecordBatch;
use itertools::Itertools as _;
use serde_core::de::DeserializeOwned;
use serde_core::de::value::MapDeserializer;
use validated::Validated;

use crate::RecordError;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Record {
    fn schema() -> SchemaRef;

    fn decode(batch: &RecordBatch) -> Result<Vec<Self>, RecordError>
    where Self: Sized + DeserializeOwned {
        Projection::new(Self::schema(), batch.schema_ref()).decode(batch)
    }
}

#[macro_export]
macro_rules! Record {
    derive() (
        $(# $meta:tt)* $vis:vis struct $name:ident $(<$($parameter:ident),+ $(,)?>)? {
            $($(# $attr:tt)* $access:vis $field:ident: $ty:ty),* $(,)?
        }
    ) => {
        $($crate::Record!(@layout $meta);)*
        $($($crate::Record!(@layout $attr);)*)*

        impl $(<$($parameter),+>)? $crate::Record for $name $(<$($parameter),+>)?
        where $($ty: $crate::columns::Column,)*
        {
            fn schema() -> $crate::SchemaRef {
                $crate::Record!(@schema [$($($parameter),+)?] $crate::SchemaRef::new($crate::Schema::new([
                    $(::std::sync::Arc::new(<$ty as $crate::columns::Column>::field(::core::stringify!($field).trim_prefix("r#")))),*
                ])))
            }
        }

        impl $(<$($parameter),+>)? $crate::columns::Column for $name $(<$($parameter),+>)?
        where Self: $crate::Record
        {
            fn field(name: impl ::core::convert::Into<::std::string::String>) -> $crate::Field {
                $crate::Field::new_struct(name, <Self as $crate::Record>::schema().fields().clone(), false)
            }
        }
    };
    (@layout [serde(default)]) => {};
    (@layout [serde(with = $path:literal)]) => {};
    (@layout [serde($($options:tt)*)]) => { ::core::compile_error!("Implement Record::schema explicitly for custom Serde layouts"); };
    (@layout $attribute:tt) => {};
    (@schema [] $schema:expr) => {{
        static SCHEMA: ::std::sync::LazyLock<$crate::SchemaRef> = ::std::sync::LazyLock::new(|| $schema);
        ::std::sync::Arc::clone(&SCHEMA)
    }};
    (@schema [$($parameter:ident),+] $schema:expr) => { $schema };
}

pub(super) struct Projection {
    target: SchemaRef,
    source: SchemaRef,
    pub(super) positions: Box<[Option<usize>]>,
    direct: bool,
}

impl Projection {
    fn new(target: SchemaRef, source: &SchemaRef) -> Self {
        let fields = target.fields();
        let positions = positions(fields, source.fields()).collect::<Box<[_]>>();
        let direct = fields == source.fields() && positions.iter().copied().eq((0..fields.len()).map(Some));
        Self { target, source: source.clone(), positions, direct }
    }

    pub(super) fn projected(self, source: &SchemaRef) -> Self {
        match source {
            source if *source == self.source => self,
            _ => Self::new(self.target, source),
        }
    }

    pub(super) fn for_reading(target: SchemaRef, source: &SchemaRef) -> Result<Self, RecordError> {
        let projection = Self::new(target, source);
        serde_arrow::Deserializer::from_arrow(projection.target.fields(), &projection.columns(None)?)?;
        Ok(projection)
    }

    fn columns(&self, batch: Option<&RecordBatch>) -> Result<Vec<ArrayRef>, RecordError> {
        let rows = batch.map_or(0, RecordBatch::num_rows);
        let columns = batch.map(RecordBatch::columns);
        self.target
            .fields()
            .iter()
            .zip(&self.positions)
            .map(|(field, &position)| {
                aligned(field, position, self.source.fields(), columns, rows)
                    .and_then(|array| match array {
                        array
                            if !field.is_nullable()
                                && let nulls @ 1.. = array.logical_null_count() =>
                            Err(RecordError::Nulls { rows: nulls }),
                        array => Ok(array),
                    })
                    .map_err(|error| (field.clone(), error))
            })
            .collect::<Validated<_, _>>()
            .ok()
            .map_err(|columns| RecordError::Columns { found: self.source.clone(), columns })
    }

    pub(super) fn decode<T>(&self, batch: &RecordBatch) -> Result<Vec<T>, RecordError>
    where T: DeserializeOwned {
        match self.target.fields().as_ref() {
            [] => iter::repeat_with(|| T::deserialize(MapDeserializer::new(iter::empty::<(&str, &str)>()))).take(batch.num_rows()).collect(),
            fields if self.direct && iter::zip(fields, batch.columns()).all(|(field, array)| field.is_nullable() || array.logical_null_count() == 0) =>
                serde_arrow::from_arrow(fields, batch.columns()),
            fields => serde_arrow::from_arrow(fields, &self.columns(Some(batch))?),
        }
        .map_err(RecordError::from)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn cast(array: &ArrayRef, target: &DataType) -> Result<ArrayRef, ArrowError> { cast_with_options(array, target, &CastOptions { safe: false, ..CastOptions::default() }) }

fn positions<'schema>(fields: &'schema Fields, source: &'schema Fields) -> impl Iterator<Item = Option<usize>> + 'schema {
    let indices = source.iter().enumerate().map(|(index, field)| (field.name(), index)).into_grouping_map().min();
    fields.iter().map(move |field| indices.get(field.name()).copied())
}

fn aligned(expected: &FieldRef, position: Option<usize>, fields: &Fields, columns: Option<&[ArrayRef]>, rows: usize) -> Result<ArrayRef, RecordError> {
    match position {
        Some(index) => {
            let field = &fields[index];
            let array = match columns {
                Some(columns) => &columns[index],
                None => &new_empty_array(field.data_type()),
            };
            conformed(expected, field, array)
        }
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
                .zip(positions(fields, structs.fields()))
                .map(|(field, position)| {
                    aligned(field, position, structs.fields(), Some(structs.columns()), structs.len()).map_err(|source| RecordError::Member { field: field.clone(), source: Box::new(source) })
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
