use std::collections::BTreeMap;
use std::sync::Arc;

use arrow::array::{
    Array, ArrayRef, DictionaryArray, FixedSizeBinaryArray, FixedSizeListArray, Float32Array, Float64Array, Int16Array, Int32Array, Int64Array, LargeListArray, LargeListViewArray, ListArray,
    ListViewArray, MapArray, NullArray, RunArray, StringArray, StructArray,
};
use arrow::buffer::{NullBuffer, OffsetBuffer, ScalarBuffer};
use arrow::datatypes::{DataType, Field, Fields, Int32Type, Schema, SchemaRef};
use arrow::error::ArrowError;
use arrow::record_batch::{RecordBatch, RecordBatchOptions};
use rasm_arrow::columns::Column as _;
use rasm_arrow::{Record, RecordError};
use rstest::rstest;
use serde::Deserialize;
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::errors::Failure;
use crate::fixtures::{OptionalRecord, assert_refused};

// --- [TYPES] ---------------------------------------------------------------------------

enum StructEncoding {
    Uncompressed,
    Dictionary,
    RunEnd,
}

enum ListEncoding {
    List,
    Large,
    View,
    LargeView,
    Fixed,
}

impl ListEncoding {
    fn batch(self, values: impl Array + 'static, items_nullable: bool, nulls: Option<NullBuffer>) -> Result<RecordBatch, ArrowError> {
        let field = Arc::new(Field::new_list_field(values.data_type().clone(), items_nullable));
        let values = Arc::new(values);
        let nullable = nulls.is_some();
        let array: ArrayRef = match self {
            Self::List => Arc::new(ListArray::try_new(field, OffsetBuffer::from_lengths([2, 2]), values, nulls)?),
            Self::Large => Arc::new(LargeListArray::try_new(field, OffsetBuffer::from_lengths([2, 2]), values, nulls)?),
            Self::View => Arc::new(ListViewArray::try_new(field, ScalarBuffer::from(vec![2, 0]), ScalarBuffer::from(vec![2, 2]), values, nulls)?),
            Self::LargeView => Arc::new(LargeListViewArray::try_new(field, ScalarBuffer::from(vec![2, 0]), ScalarBuffer::from(vec![2, 2]), values, nulls)?),
            Self::Fixed => Arc::new(FixedSizeListArray::try_new(field, 2, values, nulls)?),
        };
        RecordBatch::try_from_iter_with_nullable([("items", array, nullable)])
    }
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, PartialEq, Deserialize)]
struct NumericRow {
    count: i64,
    value: f64,
    note: Option<String>,
}

impl Record for NumericRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new("count", DataType::Int64, false), Field::new("value", DataType::Float64, false), Field::new("note", DataType::Utf8, true)])) }
}

#[derive(Debug, PartialEq, Deserialize)]
struct NarrowRow {
    small: i32,
}

impl Record for NarrowRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new("small", DataType::Int32, false)])) }
}

#[derive(Debug, PartialEq, Deserialize)]
struct UnitRow {
    span: Length,
}

impl Record for UnitRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Length::field("span")])) }
}

#[derive(Debug, PartialEq, Deserialize)]
struct InnerStruct {
    alpha: i64,
    beta: Option<String>,
}

#[derive(Debug, PartialEq, Deserialize)]
struct StructRow {
    nested: InnerStruct,
}

impl Record for StructRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new_struct("nested", vec![Field::new("alpha", DataType::Int64, false), Field::new("beta", DataType::Utf8, true)], false)])) }
}

#[derive(Debug, PartialEq, Deserialize)]
struct MapRow {
    pairs: BTreeMap<String, i64>,
}

impl Record for MapRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new_map("pairs", "entries", Field::new("keys", DataType::Utf8, false), Field::new("values", DataType::Int64, false), false, false)])) }
}

#[derive(Debug, PartialEq, Deserialize)]
struct ListRow {
    items: Vec<i64>,
}

impl Record for ListRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new_list("items", Field::new_list_field(DataType::Int64, false), false)])) }
}

#[derive(Debug, PartialEq, Deserialize)]
struct NullableListRow {
    items: Option<Vec<i64>>,
}

impl Record for NullableListRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![ListRow::schema().field(0).clone().with_nullable(true)])) }
}

#[derive(Debug, PartialEq, Deserialize)]
struct NullableStructRow {
    nested: Option<InnerStruct>,
}

impl Record for NullableStructRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![StructRow::schema().field(0).clone().with_nullable(true)])) }
}

#[derive(Debug, PartialEq, Deserialize)]
struct UnitListRow {
    spans: Vec<Length>,
}

impl Record for UnitListRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![<Vec<Length>>::field("spans")])) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn decode_preserves_rows_of_a_zero_column_projection() -> Result<(), Failure> {
    #[derive(Debug, Deserialize, PartialEq, Eq)]
    struct Projected {
        #[serde(skip)]
        cache: bool,
    }

    impl Record for Projected {
        fn schema() -> SchemaRef { Arc::new(Schema::empty()) }
    }

    let batch = RecordBatch::try_new_with_options(Projected::schema(), Vec::new(), &RecordBatchOptions::new().with_row_count(Some(2)))?;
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
fn decode_refuses_overflowing_narrow_cast_strictly() -> Result<(), Failure> {
    let batch = RecordBatch::try_from_iter([("small", Arc::new(Int64Array::from(vec![i64::MAX])) as ArrayRef)])?;
    assert_refused!(NarrowRow::decode(&batch).err(), [("small", RecordError::Arrow(ArrowError::CastError(_)))]);
    Ok(())
}

#[test]
fn decode_accumulates_all_column_failures_in_one_pass() -> Result<(), Failure> {
    let batch = RecordBatch::try_from_iter([("count", Arc::new(Int64Array::from(vec![Some(1), None])) as ArrayRef)])?;
    assert_refused!(NumericRow::decode(&batch).err(), [("count", RecordError::Nulls { rows: 1 }), ("value", RecordError::Absent)]);
    Ok(())
}

#[test]
fn decode_refuses_wrong_units_extension_metadata() -> Result<(), Failure> {
    let wrong_unit = uom::si::f64::Time::field("span");
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![wrong_unit])), vec![Arc::new(Float64Array::from(vec![3.0_f64]))])?;
    assert_refused!(UnitRow::decode(&batch).err(), [("span", RecordError::Extension { .. })]);
    Ok(())
}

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
    assert_eq!(StructRow::decode(&batch)?, values.into_iter().map(|alpha| StructRow { nested: InnerStruct { alpha, beta: None } }).collect::<Vec<_>>());
    Ok(())
}

fn map_batch(keys_sorted: bool) -> Result<RecordBatch, ArrowError> {
    let entries = StructArray::try_from(vec![("keys", Arc::new(StringArray::from(vec!["k1", "k2"])) as ArrayRef), ("values", Arc::new(Int32Array::from(vec![10, 20])) as ArrayRef)])?;
    let array = MapArray::try_new(Arc::new(Field::new("entries", entries.data_type().clone(), false)), OffsetBuffer::from_lengths([entries.len()]), entries, None, keys_sorted)?;
    RecordBatch::try_from_iter([("pairs", Arc::new(array) as ArrayRef)])
}

#[test]
fn decode_conforms_map_entries() -> Result<(), Failure> {
    assert_eq!(MapRow::decode(&map_batch(false)?)?, [MapRow { pairs: BTreeMap::from([("k1".to_owned(), 10), ("k2".to_owned(), 20)]) }]);
    Ok(())
}

#[test]
fn decode_rejects_incompatible_map_order() -> Result<(), Failure> {
    assert_refused!(MapRow::decode(&map_batch(true)?).err(), [("pairs", RecordError::Shape { .. })]);
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List, [vec![1, 2], vec![3, 4]])]
#[case::large_list(ListEncoding::Large, [vec![1, 2], vec![3, 4]])]
#[case::list_view(ListEncoding::View, [vec![3, 4], vec![1, 2]])]
#[case::large_list_view(ListEncoding::LargeView, [vec![3, 4], vec![1, 2]])]
#[case::fixed_size_list(ListEncoding::Fixed, [vec![1, 2], vec![3, 4]])]
fn decode_conforms_all_five_list_variants(#[case] encoding: ListEncoding, #[case] want: [Vec<i64>; 2]) -> Result<(), Failure> {
    let batch = encoding.batch(Int32Array::from(vec![1, 2, 3, 4]), false, None)?;
    assert_eq!(ListRow::decode(&batch)?, want.map(|items| ListRow { items }));
    Ok(())
}

#[test]
fn decode_conforms_null_typed_column_to_nullable_extension_fields() -> Result<(), Failure> {
    let batch = RecordBatch::try_from_iter_with_nullable([("id", Arc::new(NullArray::new(2)) as ArrayRef, true), ("span", Arc::new(NullArray::new(2)) as ArrayRef, true)])?;
    let rows = OptionalRecord::decode(&batch)?;
    assert_eq!(rows, vec![OptionalRecord { id: None, span: None }, OptionalRecord { id: None, span: None }]);
    Ok(())
}

#[test]
fn decode_rejects_null_typed_column_when_extension_field_is_required() -> Result<(), Failure> {
    let batch = RecordBatch::try_from_iter_with_nullable([("span", Arc::new(NullArray::new(1)) as ArrayRef, true)])?;
    assert_refused!(UnitRow::decode(&batch).err(), [("span", RecordError::Nulls { rows: 1 })]);
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List)]
#[case::large_list(ListEncoding::Large)]
#[case::list_view(ListEncoding::View)]
#[case::large_list_view(ListEncoding::LargeView)]
#[case::fixed_size_list(ListEncoding::Fixed)]
fn decode_refuses_null_items_when_conformed_to_non_nullable_list(#[case] encoding: ListEncoding) -> Result<(), Failure> {
    let batch = encoding.batch(Int64Array::from(vec![Some(1), None, Some(3), Some(4)]), true, None)?;
    assert_refused!(ListRow::decode(&batch).err(), [("items", RecordError::Arrow(ArrowError::InvalidArgumentError(_)))]);
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List)]
#[case::large_list(ListEncoding::Large)]
fn decode_ignores_null_items_outside_visible_list_slice(#[case] encoding: ListEncoding) -> Result<(), Failure> {
    let batch = encoding.batch(Int64Array::from(vec![None, None, Some(4), Some(9)]), true, None)?.slice(1, 1);
    assert_eq!(ListRow::decode(&batch)?, [ListRow { items: vec![4, 9] }]);
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List, [None, None, Some(2), Some(3)])]
#[case::large_list(ListEncoding::Large, [None, None, Some(2), Some(3)])]
#[case::list_view(ListEncoding::View, [Some(2), Some(3), None, None])]
#[case::large_list_view(ListEncoding::LargeView, [Some(2), Some(3), None, None])]
#[case::fixed_size_list(ListEncoding::Fixed, [None, None, Some(2), Some(3)])]
fn decode_ignores_null_items_masked_by_null_list_parent(#[case] encoding: ListEncoding, #[case] values: [Option<i64>; 4]) -> Result<(), Failure> {
    let batch = encoding.batch(values.into_iter().collect::<Int64Array>(), true, Some(NullBuffer::from(&[false, true])))?;
    assert_eq!(NullableListRow::decode(&batch)?, [NullableListRow { items: None }, NullableListRow { items: Some(vec![2, 3]) }]);
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List, [None, None, Some(2), None])]
#[case::large_list(ListEncoding::Large, [None, None, Some(2), None])]
#[case::list_view(ListEncoding::View, [Some(2), None, None, None])]
#[case::large_list_view(ListEncoding::LargeView, [Some(2), None, None, None])]
#[case::fixed_size_list(ListEncoding::Fixed, [None, None, Some(2), None])]
fn decode_refuses_unmasked_null_items_even_with_nullable_list_parent(#[case] encoding: ListEncoding, #[case] values: [Option<i64>; 4]) -> Result<(), Failure> {
    let batch = encoding.batch(values.into_iter().collect::<Int64Array>(), true, Some(NullBuffer::from(&[false, true])))?;
    assert_refused!(NullableListRow::decode(&batch).err(), [("items", RecordError::Arrow(ArrowError::InvalidArgumentError(_)))]);
    Ok(())
}

#[test]
fn decode_accepts_required_struct_child_null_masked_by_null_parent() -> Result<(), Failure> {
    let fields = Fields::from(vec![Field::new("alpha", DataType::Int32, true)]);
    let array = StructArray::try_new(fields, vec![Arc::new(Int32Array::from(vec![None, Some(7)]))], Some(NullBuffer::from(&[false, true])))?;
    let batch = RecordBatch::try_from_iter_with_nullable([("nested", Arc::new(array) as ArrayRef, true)])?;
    assert_eq!(NullableStructRow::decode(&batch)?, [NullableStructRow { nested: None }, NullableStructRow { nested: Some(InnerStruct { alpha: 7, beta: None }) }]);
    Ok(())
}

#[test]
fn decode_rejects_required_struct_child_null_in_present_parent() -> Result<(), Failure> {
    let fields = Fields::from(vec![Field::new("alpha", DataType::Int32, true)]);
    let array = StructArray::try_new(fields, vec![Arc::new(Int32Array::from(vec![Some(7), None]))], Some(NullBuffer::from(&[false, true])))?;
    let batch = RecordBatch::try_from_iter_with_nullable([("nested", Arc::new(array) as ArrayRef, true)])?;
    assert_refused!(NullableStructRow::decode(&batch).err(), [("nested", RecordError::Arrow(ArrowError::InvalidArgumentError(_)))]);
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List, [vec![5, 6], vec![7, 8]])]
#[case::list_view(ListEncoding::View, [vec![7, 8], vec![5, 6]])]
fn decode_accepts_nullable_list_items_if_all_present(#[case] encoding: ListEncoding, #[case] want: [Vec<i64>; 2]) -> Result<(), Failure> {
    let batch = encoding.batch(Int32Array::from(vec![5, 6, 7, 8]), true, None)?;
    assert_eq!(ListRow::decode(&batch)?, want.map(|items| ListRow { items }));
    Ok(())
}

#[test]
fn decode_refuses_scalar_into_extension_list() -> Result<(), Failure> {
    let scalar = RecordBatch::try_from_iter([("spans", Arc::new(Float64Array::from(vec![1.0])) as ArrayRef)])?;
    assert_refused!(UnitListRow::decode(&scalar).err(), [("spans", RecordError::Shape { .. })]);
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
fn decode_refuses_uuid_of_matching_binary_storage_but_absent_extension() -> Result<(), Failure> {
    let bytes = FixedSizeBinaryArray::try_from_iter(core::iter::once([0_u8; 16].as_slice()))?;
    let batch = RecordBatch::try_from_iter_with_nullable([("id", Arc::new(bytes) as ArrayRef, true)])?;
    assert_refused!(OptionalRecord::decode(&batch).err(), [("id", RecordError::Extension { .. })]);
    Ok(())
}
