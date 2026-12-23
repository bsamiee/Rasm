use std::collections::BTreeMap;
use std::sync::Arc;

use arrow::array::{
    Array as _, ArrayRef, DictionaryArray, FixedSizeBinaryArray, FixedSizeListArray, Float32Array, Float64Array, Int16Array, Int32Array, Int64Array, LargeListArray, LargeListViewArray, ListArray,
    ListViewArray, MapArray, NullArray, PrimitiveArray, RunArray, StringArray, StructArray,
};
use arrow::buffer::{NullBuffer, OffsetBuffer, ScalarBuffer};
use arrow::datatypes::{ArrowPrimitiveType, DataType, Field, Fields, Int32Type, Int64Type, Schema, SchemaRef};
use arrow::error::ArrowError;
use arrow::record_batch::RecordBatch;
use rasm_arrow::columns::Column;
use rasm_arrow::{Record, RecordError};
use rstest::rstest;
use serde::Deserialize;
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::errors::Failure;
use crate::fixtures::{OptionalRecord, assert_refused};

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [COLUMNS]

#[derive(Debug, PartialEq, Deserialize)]
struct NarrowRow {
    small: i32,
}

impl Record for NarrowRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new("small", DataType::Int32, false)])) }
}

#[derive(Debug, PartialEq, Deserialize)]
struct NumericRow {
    count: i64,
    value: f64,
    note: Option<String>,
}

impl Record for NumericRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new("count", DataType::Int64, false), Field::new("value", DataType::Float64, false), Field::new("note", DataType::Utf8, true)])) }
}

// --- [STRUCTS]

enum StructEncoding {
    Uncompressed,
    Dictionary,
    RunEnd,
}

#[derive(Debug, PartialEq, Deserialize)]
struct InnerStruct {
    alpha: i64,
    beta: Option<String>,
}

impl Column for InnerStruct {
    fn field(name: impl Into<String>) -> Field { Field::new_struct(name, vec![Field::new("alpha", DataType::Int64, false), Field::new("beta", DataType::Utf8, true)], false) }
}

#[derive(Debug, PartialEq, Deserialize)]
struct StructRow<T> {
    nested: T,
}

impl<T: Column> Record for StructRow<T> {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![T::field("nested")])) }
}

fn nullable_struct_batch(child: [Option<i32>; 2]) -> Result<RecordBatch, ArrowError> {
    let fields = Fields::from(vec![Field::new("alpha", DataType::Int32, true)]);
    let array = StructArray::try_new(fields, vec![Arc::new(Int32Array::from_iter(child))], Some(NullBuffer::from(&[false, true])))?;
    RecordBatch::try_from_iter_with_nullable([("nested", Arc::new(array) as ArrayRef, true)])
}

// --- [LISTS]

enum ListEncoding {
    List,
    Large,
    View,
    LargeView,
    Fixed,
}

impl ListEncoding {
    fn batch<T, const WIDTH: usize>(self, rows: [[Option<T::Native>; WIDTH]; 2], items_nullable: bool, nulls: Option<NullBuffer>) -> Result<RecordBatch, ArrowError>
    where T: ArrowPrimitiveType {
        let width = i32::try_from(WIDTH).map_err(|source| ArrowError::ExternalError(Box::new(source)))?;
        let stored = match self {
            Self::List | Self::Large | Self::Fixed => rows,
            Self::View | Self::LargeView => [rows[1], rows[0]],
        };
        let values = Arc::new(stored.into_iter().flatten().collect::<PrimitiveArray<T>>());

        let field = Arc::new(Field::new_list_field(T::DATA_TYPE, items_nullable));
        let nullable = nulls.is_some();
        let array: ArrayRef = match self {
            Self::List => Arc::new(ListArray::try_new(field, OffsetBuffer::from_repeated_length(WIDTH, rows.len()), values, nulls)?),
            Self::Large => Arc::new(LargeListArray::try_new(field, OffsetBuffer::from_repeated_length(WIDTH, rows.len()), values, nulls)?),
            Self::View => Arc::new(ListViewArray::try_new(field, ScalarBuffer::from(vec![width, 0]), ScalarBuffer::from(vec![width; rows.len()]), values, nulls)?),
            Self::LargeView => Arc::new(LargeListViewArray::try_new(field, ScalarBuffer::from(vec![i64::from(width), 0]), ScalarBuffer::from(vec![i64::from(width); rows.len()]), values, nulls)?),
            Self::Fixed => Arc::new(FixedSizeListArray::try_new_with_length(field, width, values, nulls, rows.len())?),
        };

        RecordBatch::try_from_iter_with_nullable([("items", array, nullable)])
    }
}

#[derive(Debug, PartialEq, Deserialize)]
struct ListRow<T> {
    items: T,
}

impl Record for ListRow<Vec<i64>> {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new_list("items", Field::new_list_field(DataType::Int64, false), false)])) }
}

impl Record for ListRow<Option<Vec<i64>>> {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![ListRow::<Vec<i64>>::schema().field(0).clone().with_nullable(true)])) }
}

// --- [MAPS]

#[derive(Debug, PartialEq, Deserialize)]
struct MapRow {
    pairs: BTreeMap<String, i64>,
}

impl Record for MapRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new_map("pairs", "entries", Field::new("keys", DataType::Utf8, false), Field::new("values", DataType::Int64, false), false, false)])) }
}

fn map_batch(keys_sorted: bool) -> Result<RecordBatch, ArrowError> {
    let entries = StructArray::try_from(vec![("keys", Arc::new(StringArray::from(vec!["k1", "k2"])) as ArrayRef), ("values", Arc::new(Int32Array::from(vec![10, 20])) as ArrayRef)])?;
    let array = MapArray::try_new(Arc::new(Field::new("entries", entries.data_type().clone(), false)), OffsetBuffer::from_lengths([entries.len()]), entries, None, keys_sorted)?;
    RecordBatch::try_from_iter([("pairs", Arc::new(array) as ArrayRef)])
}

// --- [EXTENSIONS]

#[derive(Debug, PartialEq, Deserialize)]
struct UnitListRow {
    spans: Vec<Length>,
}

impl Record for UnitListRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![<Vec<Length>>::field("spans")])) }
}

#[derive(Debug, PartialEq, Deserialize)]
struct UnitRow {
    span: Length,
}

impl Record for UnitRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Length::field("span")])) }
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [COLUMNS]

#[test]
fn decode_preserves_rows_of_a_zero_column_projection() -> Result<(), RecordError> {
    #[derive(Debug, Deserialize, PartialEq, Eq)]
    struct Projected {
        #[serde(skip)]
        cache: bool,
    }

    impl Record for Projected {
        fn schema() -> SchemaRef { Arc::new(Schema::empty()) }
    }

    let batch = RecordBatch::from(StructArray::new_empty_fields(2, None));
    assert_eq!(Projected::decode(&batch)?, [Projected { cache: false }, Projected { cache: false }]);
    Ok(())
}

#[test]
fn decode_widens_numeric_types_and_fills_absent_nullable_columns() -> Result<(), Failure> {
    let batch = RecordBatch::try_from_iter([("count", Arc::new(Int16Array::from(vec![10, -4])) as ArrayRef), ("value", Arc::new(Float32Array::from(vec![1.5, 2.25])) as ArrayRef)])?;
    let rows = NumericRow::decode(&batch)?;
    assert_eq!(rows, vec![NumericRow { count: 10, value: 1.5, note: None }, NumericRow { count: -4, value: 2.25, note: None }]);
    Ok(())
}

#[test]
fn decode_accumulates_all_column_failures_in_one_pass() -> Result<(), Failure> {
    let batch = RecordBatch::try_from_iter([("count", Arc::new(Int64Array::from(vec![Some(1), None])) as ArrayRef)])?;
    assert_refused!(NumericRow::decode(&batch), [("count", RecordError::Nulls { rows: 1 }), ("value", RecordError::Absent)]);
    Ok(())
}

#[test]
fn decode_refuses_overflowing_narrow_cast_strictly() -> Result<(), Failure> {
    let batch = RecordBatch::try_from_iter([("small", Arc::new(Int64Array::from(vec![i64::MAX])) as ArrayRef)])?;
    assert_refused!(NarrowRow::decode(&batch), [("small", RecordError::Arrow(ArrowError::CastError(_)))]);
    Ok(())
}

// --- [STRUCTS]

#[rstest]
#[case::struct_array(StructEncoding::Uncompressed, vec![7, 8])]
#[case::dictionary(StructEncoding::Dictionary, vec![8, 7, 8])]
#[case::run_end_encoded(StructEncoding::RunEnd, vec![7, 7, 8])]
fn decode_conforms_reordered_nested_struct_encodings(#[case] encoding: StructEncoding, #[case] values: Vec<i64>) -> Result<(), Failure> {
    let structs = StructArray::try_from(vec![("extra", Arc::new(Int32Array::from(vec![99, 100])) as ArrayRef), ("alpha", Arc::new(Int32Array::from(vec![7, 8])) as ArrayRef)])?;
    let array: ArrayRef = match encoding {
        StructEncoding::Uncompressed => Arc::new(structs),
        StructEncoding::Dictionary => Arc::new(DictionaryArray::<Int32Type>::try_new(Int32Array::from(vec![1, 0, 1]), Arc::new(structs))?),
        StructEncoding::RunEnd => Arc::new(RunArray::<Int32Type>::try_new(&Int32Array::from(vec![2, 3]), &structs)?),
    };
    let batch = RecordBatch::try_from_iter([("nested", array)])?;
    assert_eq!(StructRow::<InnerStruct>::decode(&batch)?, values.into_iter().map(|alpha| StructRow { nested: InnerStruct { alpha, beta: None } }).collect::<Vec<_>>());
    Ok(())
}

#[test]
fn decode_accepts_required_struct_child_null_masked_by_null_parent() -> Result<(), Failure> {
    let batch = nullable_struct_batch([None, Some(7)])?;
    assert_eq!(StructRow::<Option<InnerStruct>>::decode(&batch)?, [StructRow { nested: None }, StructRow { nested: Some(InnerStruct { alpha: 7, beta: None }) }]);
    Ok(())
}

#[test]
fn decode_rejects_required_struct_child_null_in_present_parent() -> Result<(), Failure> {
    let batch = nullable_struct_batch([Some(7), None])?;
    assert_refused!(StructRow::<Option<InnerStruct>>::decode(&batch), [("nested", RecordError::Arrow(ArrowError::InvalidArgumentError(_)))]);
    Ok(())
}

// --- [LISTS]

#[rstest]
#[case::list(ListEncoding::List, false)]
#[case::large_list(ListEncoding::Large, false)]
#[case::list_view(ListEncoding::View, false)]
#[case::large_list_view(ListEncoding::LargeView, false)]
#[case::fixed_size_list(ListEncoding::Fixed, false)]
#[case::nullable_list_items(ListEncoding::List, true)]
#[case::nullable_list_view_items(ListEncoding::View, true)]
fn decode_conforms_populated_list_items_across_layouts(#[case] encoding: ListEncoding, #[case] items_nullable: bool) -> Result<(), Failure> {
    let source = [[1, 2], [3, 4]];
    let batch = encoding.batch::<Int32Type, 2>(source.map(|row| row.map(Some)), items_nullable, None)?;
    assert_eq!(ListRow::<Vec<i64>>::decode(&batch)?, source.map(|row| ListRow { items: row.map(i64::from).to_vec() }));
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List)]
#[case::large_list(ListEncoding::Large)]
fn decode_ignores_null_items_outside_visible_list_slice(#[case] encoding: ListEncoding) -> Result<(), Failure> {
    let batch = encoding.batch::<Int64Type, 2>([[None, None], [Some(4), Some(9)]], true, None)?.slice(1, 1);
    assert_eq!(ListRow::<Vec<i64>>::decode(&batch)?, [ListRow { items: vec![4, 9] }]);
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List)]
#[case::large_list(ListEncoding::Large)]
#[case::list_view(ListEncoding::View)]
#[case::large_list_view(ListEncoding::LargeView)]
#[case::fixed_size_list(ListEncoding::Fixed)]
fn decode_ignores_null_items_masked_by_null_list_parent(#[case] encoding: ListEncoding) -> Result<(), Failure> {
    let batch = encoding.batch::<Int64Type, 2>([[None, None], [Some(2), Some(3)]], true, Some(NullBuffer::from(&[false, true])))?;
    assert_eq!(ListRow::<Option<Vec<i64>>>::decode(&batch)?, [ListRow { items: None }, ListRow { items: Some(vec![2, 3]) }]);
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List)]
#[case::large_list(ListEncoding::Large)]
#[case::list_view(ListEncoding::View)]
#[case::large_list_view(ListEncoding::LargeView)]
#[case::fixed_size_list(ListEncoding::Fixed)]
fn decode_refuses_null_items_when_conformed_to_non_nullable_list(#[case] encoding: ListEncoding) -> Result<(), Failure> {
    let batch = encoding.batch::<Int64Type, 2>([[Some(1), None], [Some(3), Some(4)]], true, None)?;
    assert_refused!(ListRow::<Vec<i64>>::decode(&batch), [("items", RecordError::Arrow(ArrowError::InvalidArgumentError(_)))]);
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List)]
#[case::large_list(ListEncoding::Large)]
#[case::list_view(ListEncoding::View)]
#[case::large_list_view(ListEncoding::LargeView)]
#[case::fixed_size_list(ListEncoding::Fixed)]
fn decode_refuses_unmasked_null_items_even_with_nullable_list_parent(#[case] encoding: ListEncoding) -> Result<(), Failure> {
    let batch = encoding.batch::<Int64Type, 2>([[None, None], [Some(2), None]], true, Some(NullBuffer::from(&[false, true])))?;
    assert_refused!(ListRow::<Option<Vec<i64>>>::decode(&batch), [("items", RecordError::Arrow(ArrowError::InvalidArgumentError(_)))]);
    Ok(())
}

// --- [MAPS]

#[test]
fn decode_conforms_map_entries() -> Result<(), Failure> {
    assert_eq!(MapRow::decode(&map_batch(false)?)?, [MapRow { pairs: BTreeMap::from([("k1".to_owned(), 10), ("k2".to_owned(), 20)]) }]);
    Ok(())
}

#[test]
fn decode_rejects_incompatible_map_order() -> Result<(), Failure> {
    assert_refused!(MapRow::decode(&map_batch(true)?), [("pairs", RecordError::Shape { .. })]);
    Ok(())
}

// --- [EXTENSIONS]

#[test]
fn decode_conforms_null_typed_column_to_nullable_extension_fields() -> Result<(), Failure> {
    let batch = RecordBatch::try_from_iter_with_nullable([("id", Arc::new(NullArray::new(2)) as ArrayRef, true), ("span", Arc::new(NullArray::new(2)) as ArrayRef, true)])?;
    let rows = OptionalRecord::decode(&batch)?;
    assert_eq!(rows, vec![OptionalRecord { id: None, span: None }, OptionalRecord { id: None, span: None }]);
    Ok(())
}

#[test]
fn decode_preserves_nested_quantity_with_matching_units_extension() -> Result<(), Failure> {
    let values = ListArray::try_new(Arc::new(Length::field("foreign-name")), OffsetBuffer::from_lengths([1, 2]), Arc::new(Float64Array::from(vec![4.5, -1.0, 2.25])), Some(NullBuffer::new_valid(2)))?;
    let batch = RecordBatch::try_from_iter_with_nullable([("spans", Arc::new(values) as ArrayRef, false)])?;
    assert_eq!(UnitListRow::decode(&batch)?, [UnitListRow { spans: vec![Length::new::<meter>(4.5)] }, UnitListRow { spans: vec![Length::new::<meter>(-1.0), Length::new::<meter>(2.25)] }]);
    Ok(())
}

#[test]
fn decode_refuses_scalar_into_extension_list() -> Result<(), Failure> {
    let scalar = RecordBatch::try_from_iter([("spans", Arc::new(Float64Array::from(vec![1.0])) as ArrayRef)])?;
    assert_refused!(UnitListRow::decode(&scalar), [("spans", RecordError::Shape { .. })]);
    Ok(())
}

#[test]
fn decode_refuses_uuid_of_matching_binary_storage_but_absent_extension() -> Result<(), Failure> {
    let bytes = FixedSizeBinaryArray::try_from_iter(core::iter::once([0_u8; 16].as_slice()))?;
    let batch = RecordBatch::try_from_iter_with_nullable([("id", Arc::new(bytes) as ArrayRef, true)])?;
    assert_refused!(OptionalRecord::decode(&batch), [("id", RecordError::Extension { .. })]);
    Ok(())
}

#[test]
fn decode_refuses_wrong_units_extension_metadata() -> Result<(), Failure> {
    let wrong_unit = uom::si::f64::Time::field("span");
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![wrong_unit])), vec![Arc::new(Float64Array::from(vec![3.0_f64]))])?;
    assert_refused!(UnitRow::decode(&batch), [("span", RecordError::Extension { .. })]);
    Ok(())
}

#[test]
fn decode_rejects_null_typed_column_when_extension_field_is_required() -> Result<(), Failure> {
    let batch = RecordBatch::try_from_iter_with_nullable([("span", Arc::new(NullArray::new(1)) as ArrayRef, true)])?;
    assert_refused!(UnitRow::decode(&batch), [("span", RecordError::Nulls { rows: 1 })]);
    Ok(())
}
