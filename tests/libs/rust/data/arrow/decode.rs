use core::assert_matches;
use std::collections::BTreeMap;
use std::sync::Arc;

use arrow::array::{
    Array as _, ArrayRef, DictionaryArray, FixedSizeBinaryArray, FixedSizeListArray, Float32Array, Float64Array, Int16Array, Int32Array, Int64Array, LargeListArray, LargeListViewArray, ListArray,
    ListViewArray, MapArray, NullArray, RunArray, StringArray, StructArray,
};
use arrow::buffer::{NullBuffer, OffsetBuffer, ScalarBuffer};
use arrow::datatypes::{DataType, Field, Fields, Int32Type, Schema, SchemaRef};
use arrow::error::ArrowError;
use arrow::record_batch::{RecordBatch, RecordBatchOptions};
use rasm_arrow::{Column as _, Record, TablesError, decode};
use rstest::rstest;
use serde::{Deserialize, Serialize};
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::fixtures::{Failure, OptionalRecord};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum StructEncoding {
    Uncompressed,
    Dictionary,
    RunEnd,
}

#[derive(Debug, Clone, Copy)]
enum ListEncoding {
    List,
    Large,
    View,
    LargeView,
    Fixed,
}

impl ListEncoding {
    fn array(self, field: Arc<Field>, values: ArrayRef, nulls: Option<NullBuffer>) -> Result<ArrayRef, ArrowError> {
        Ok(match self {
            Self::List => Arc::new(ListArray::try_new(field, OffsetBuffer::new(ScalarBuffer::from(vec![0_i32, 2, 4])), values, nulls)?),
            Self::Large => Arc::new(LargeListArray::try_new(field, OffsetBuffer::new(ScalarBuffer::from(vec![0_i64, 2, 4])), values, nulls)?),
            Self::View => Arc::new(ListViewArray::try_new(field, ScalarBuffer::from(vec![2_i32, 0]), ScalarBuffer::from(vec![2_i32, 2]), values, nulls)?),
            Self::LargeView => Arc::new(LargeListViewArray::try_new(field, ScalarBuffer::from(vec![2_i64, 0]), ScalarBuffer::from(vec![2_i64, 2]), values, nulls)?),
            Self::Fixed => Arc::new(FixedSizeListArray::try_new(field, 2, values, nulls)?),
        })
    }
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct NumericRow {
    count: i64,
    value: f64,
    note: Option<String>,
}

impl Record for NumericRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new("count", DataType::Int64, false), Field::new("value", DataType::Float64, false), Field::new("note", DataType::Utf8, true)])) }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct NarrowRow {
    small: i32,
}

impl Record for NarrowRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new("small", DataType::Int32, false)])) }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct UnitRow {
    span: Length,
}

impl Record for UnitRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Length::field("span".to_owned())])) }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct InnerStruct {
    alpha: i64,
    beta: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct StructRow {
    nested: InnerStruct,
}

impl Record for StructRow {
    fn schema() -> SchemaRef {
        let fields = Fields::from(vec![Field::new("alpha", DataType::Int64, false), Field::new("beta", DataType::Utf8, true)]);
        Arc::new(Schema::new(vec![Field::new("nested", DataType::Struct(fields), false)]))
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct MapRow {
    pairs: BTreeMap<String, i64>,
}

impl Record for MapRow {
    fn schema() -> SchemaRef {
        let entries = Field::new("entries", DataType::Struct(Fields::from(vec![Field::new("keys", DataType::Utf8, false), Field::new("values", DataType::Int64, false)])), false);
        Arc::new(Schema::new(vec![Field::new("pairs", DataType::Map(Arc::new(entries), false), false)]))
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct ListRow {
    items: Vec<i64>,
}

impl Record for ListRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new_list("items", Field::new(Field::LIST_FIELD_DEFAULT_NAME, DataType::Int64, false), false)])) }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct NullableListRow {
    items: Option<Vec<i64>>,
}

impl Record for NullableListRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new_list("items", Field::new("item", DataType::Int64, false), true)])) }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct NullableStructRow {
    nested: Option<InnerStruct>,
}

impl Record for NullableStructRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![StructRow::schema().field(0).clone().with_nullable(true)])) }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct UnitListRow {
    spans: Vec<Length>,
}

impl Record for UnitListRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![<Vec<Length>>::field("spans".to_owned())])) }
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
    assert_eq!(decode::<Projected>(&batch)?, [Projected { cache: false }, Projected { cache: false }]);
    Ok(())
}

#[test]
fn decode_widens_numeric_types_and_fills_absent_nullable_columns() -> Result<(), Failure> {
    let schema = Arc::new(Schema::new(vec![Field::new("count", DataType::Int16, false), Field::new("value", DataType::Float32, false)]));
    let batch = RecordBatch::try_new(schema, vec![Arc::new(Int16Array::from(vec![10_i16, -4_i16])), Arc::new(Float32Array::from(vec![1.5_f32, 2.25_f32]))])?;
    let rows = decode::<NumericRow>(&batch)?;
    assert_eq!(rows, vec![NumericRow { count: 10, value: 1.5, note: None }, NumericRow { count: -4, value: 2.25, note: None }]);
    Ok(())
}

#[test]
fn decode_refuses_overflowing_narrow_cast_strictly() -> Result<(), Failure> {
    let schema = Arc::new(Schema::new(vec![Field::new("small", DataType::Int64, false)]));
    let batch = RecordBatch::try_new(schema, vec![Arc::new(Int64Array::from(vec![i64::MAX]))])?;
    let outcome = decode::<NarrowRow>(&batch);
    assert_matches!(outcome, Err(TablesError::Columns { columns, .. }) if columns.iter().all(|(field, error)| field.name() == "small" && matches!(error, TablesError::Arrow(ArrowError::CastError(_)))));
    Ok(())
}

#[test]
fn decode_accumulates_all_column_failures_in_one_pass() -> Result<(), Failure> {
    let schema = Arc::new(Schema::new(vec![Field::new("count", DataType::Int64, true)]));
    let batch = RecordBatch::try_new(schema, vec![Arc::new(Int64Array::from(vec![Some(1), None]))])?;
    let outcome = decode::<NumericRow>(&batch);
    assert_matches!(outcome, Err(TablesError::Columns { columns, .. }) if matches!(
        &columns.iter().map(|(field, error)| (field.name().as_str(), error)).collect::<Vec<_>>(),
        [("count", TablesError::Nulls { rows: 1 }), ("value", TablesError::Absent)]
    ));
    Ok(())
}

#[test]
fn decode_refuses_wrong_units_extension_metadata() -> Result<(), Failure> {
    let wrong_unit = uom::si::f64::Time::field("span".to_owned());
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![wrong_unit])), vec![Arc::new(Float64Array::from(vec![3.0_f64]))])?;
    let outcome = decode::<UnitRow>(&batch);
    assert_matches!(outcome, Err(TablesError::Columns { columns, .. }) if columns.iter().all(|(field, error)| field.name() == "span" && matches!(error, TablesError::Extension { .. })));
    Ok(())
}

#[rstest]
#[case::struct_array(StructEncoding::Uncompressed, vec![7, 8])]
#[case::dictionary(StructEncoding::Dictionary, vec![8, 7, 8])]
#[case::run_end_encoded(StructEncoding::RunEnd, vec![7, 7, 8])]
fn decode_conforms_reordered_nested_struct_encodings(#[case] encoding: StructEncoding, #[case] values: Vec<i64>) -> Result<(), Failure> {
    let source_fields = Fields::from(vec![Field::new("extra", DataType::Int32, false), Field::new("alpha", DataType::Int32, false)]);
    let structs = StructArray::try_new(source_fields, vec![Arc::new(Int32Array::from(vec![99, 100])), Arc::new(Int32Array::from(vec![7, 8]))], None)?;
    let array: ArrayRef = match encoding {
        StructEncoding::Uncompressed => Arc::new(structs),
        StructEncoding::Dictionary => Arc::new(DictionaryArray::<Int32Type>::try_new(Int32Array::from(vec![1, 0, 1]), Arc::new(structs))?),
        StructEncoding::RunEnd => Arc::new(RunArray::<Int32Type>::try_new(&Int32Array::from(vec![2, 3]), &structs)?),
    };
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("nested", array.data_type().clone(), false)])), vec![array])?;
    assert_eq!(decode::<StructRow>(&batch)?, values.into_iter().map(|alpha| StructRow { nested: InnerStruct { alpha, beta: None } }).collect::<Vec<_>>());
    Ok(())
}

fn map_batch(keys_sorted: bool) -> Result<RecordBatch, Failure> {
    let fields = Fields::from(vec![Field::new("keys", DataType::Utf8, false), Field::new("values", DataType::Int32, false)]);
    let entries = StructArray::try_new(fields.clone(), vec![Arc::new(StringArray::from(vec!["k1", "k2"])), Arc::new(Int32Array::from(vec![10, 20]))], None)?;
    let array = MapArray::try_new(Arc::new(Field::new("entries", DataType::Struct(fields), false)), OffsetBuffer::new(ScalarBuffer::from(vec![0_i32, 2])), entries, None, keys_sorted)?;
    Ok(RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("pairs", array.data_type().clone(), false)])), vec![Arc::new(array)])?)
}

#[test]
fn decode_conforms_map_entries() -> Result<(), Failure> {
    assert_eq!(decode::<MapRow>(&map_batch(false)?)?, [MapRow { pairs: BTreeMap::from([("k1".to_owned(), 10), ("k2".to_owned(), 20)]) }]);
    Ok(())
}

#[test]
fn decode_rejects_incompatible_map_order() -> Result<(), Failure> {
    let outcome = decode::<MapRow>(&map_batch(true)?);
    assert_matches!(outcome, Err(TablesError::Columns { columns, .. }) if columns.iter().all(|(field, error)| field.name() == "pairs" && matches!(error, TablesError::Shape { .. })));
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List, [vec![1, 2], vec![3, 4]])]
#[case::large_list(ListEncoding::Large, [vec![1, 2], vec![3, 4]])]
#[case::list_view(ListEncoding::View, [vec![3, 4], vec![1, 2]])]
#[case::large_list_view(ListEncoding::LargeView, [vec![3, 4], vec![1, 2]])]
#[case::fixed_size_list(ListEncoding::Fixed, [vec![1, 2], vec![3, 4]])]
fn decode_conforms_all_five_list_variants(#[case] encoding: ListEncoding, #[case] want: [Vec<i64>; 2]) -> Result<(), Failure> {
    let array = encoding.array(Arc::new(Field::new("item", DataType::Int32, false)), Arc::new(Int32Array::from(vec![1, 2, 3, 4])), None)?;
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("items", array.data_type().clone(), false)])), vec![array])?;
    assert_eq!(decode::<ListRow>(&batch)?, want.map(|items| ListRow { items }));
    Ok(())
}

#[test]
fn decode_conforms_null_typed_column_to_nullable_extension_fields() -> Result<(), Failure> {
    let schema = Arc::new(Schema::new(vec![Field::new("id", DataType::Null, true), Field::new("span", DataType::Null, true)]));
    let batch = RecordBatch::try_new(schema, vec![Arc::new(NullArray::new(2)), Arc::new(NullArray::new(2))])?;
    let rows = decode::<OptionalRecord>(&batch)?;
    assert_eq!(rows, vec![OptionalRecord { id: None, span: None }, OptionalRecord { id: None, span: None }]);
    Ok(())
}

#[test]
fn decode_rejects_null_typed_column_when_extension_field_is_required() -> Result<(), Failure> {
    let schema = Arc::new(Schema::new(vec![Field::new("span", DataType::Null, true)]));
    let batch = RecordBatch::try_new(schema, vec![Arc::new(NullArray::new(1))])?;
    let outcome = decode::<UnitRow>(&batch);
    assert_matches!(outcome, Err(TablesError::Columns { columns, .. }) if columns.iter().all(|(field, error)| field.name() == "span" && matches!(error, TablesError::Nulls { rows: 1 })));
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List)]
#[case::large_list(ListEncoding::Large)]
#[case::list_view(ListEncoding::View)]
#[case::large_list_view(ListEncoding::LargeView)]
#[case::fixed_size_list(ListEncoding::Fixed)]
fn decode_refuses_null_items_when_conformed_to_non_nullable_list(#[case] encoding: ListEncoding) -> Result<(), Failure> {
    let array = encoding.array(Arc::new(Field::new("item", DataType::Int64, true)), Arc::new(Int64Array::from(vec![Some(1), None, Some(3), Some(4)])), None)?;
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("items", array.data_type().clone(), false)])), vec![array])?;
    assert_matches!(decode::<ListRow>(&batch), Err(TablesError::Columns { columns, .. }) if columns.iter().all(|(field, error)| field.name() == "items" && matches!(error, TablesError::Arrow(ArrowError::InvalidArgumentError(_)))));
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List)]
#[case::large_list(ListEncoding::Large)]
fn decode_ignores_null_items_outside_visible_list_slice(#[case] encoding: ListEncoding) -> Result<(), Failure> {
    let array = encoding.array(Arc::new(Field::new("item", DataType::Int64, true)), Arc::new(Int64Array::from(vec![None, None, Some(4), Some(9)])), None)?.slice(1, 1);
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("items", array.data_type().clone(), false)])), vec![array])?;
    assert_eq!(decode::<ListRow>(&batch)?, [ListRow { items: vec![4, 9] }]);
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List, [None, None, Some(2), Some(3)])]
#[case::large_list(ListEncoding::Large, [None, None, Some(2), Some(3)])]
#[case::list_view(ListEncoding::View, [Some(2), Some(3), None, None])]
#[case::large_list_view(ListEncoding::LargeView, [Some(2), Some(3), None, None])]
#[case::fixed_size_list(ListEncoding::Fixed, [None, None, Some(2), Some(3)])]
fn decode_ignores_null_items_masked_by_null_list_parent(#[case] encoding: ListEncoding, #[case] values: [Option<i64>; 4]) -> Result<(), Failure> {
    let array = encoding.array(Arc::new(Field::new("item", DataType::Int64, true)), Arc::new(Int64Array::from(values.to_vec())), Some(NullBuffer::from(vec![false, true])))?;
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("items", array.data_type().clone(), true)])), vec![array])?;
    assert_eq!(decode::<NullableListRow>(&batch)?, [NullableListRow { items: None }, NullableListRow { items: Some(vec![2, 3]) }]);
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List, [None, None, Some(2), None])]
#[case::large_list(ListEncoding::Large, [None, None, Some(2), None])]
#[case::list_view(ListEncoding::View, [Some(2), None, None, None])]
#[case::large_list_view(ListEncoding::LargeView, [Some(2), None, None, None])]
#[case::fixed_size_list(ListEncoding::Fixed, [None, None, Some(2), None])]
fn decode_refuses_unmasked_null_items_even_with_nullable_list_parent(#[case] encoding: ListEncoding, #[case] values: [Option<i64>; 4]) -> Result<(), Failure> {
    let array = encoding.array(Arc::new(Field::new("item", DataType::Int64, true)), Arc::new(Int64Array::from(values.to_vec())), Some(NullBuffer::from(vec![false, true])))?;
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("items", array.data_type().clone(), true)])), vec![array])?;
    assert_matches!(decode::<NullableListRow>(&batch), Err(TablesError::Columns { columns, .. }) if columns.iter().all(|(field, error)| field.name() == "items" && matches!(error, TablesError::Arrow(ArrowError::InvalidArgumentError(_)))));
    Ok(())
}

#[test]
fn decode_accepts_required_struct_child_null_masked_by_null_parent() -> Result<(), Failure> {
    let fields = Fields::from(vec![Field::new("alpha", DataType::Int32, true)]);
    let array = StructArray::try_new(fields, vec![Arc::new(Int32Array::from(vec![None, Some(7)]))], Some(NullBuffer::from(vec![false, true])))?;
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("nested", array.data_type().clone(), true)])), vec![Arc::new(array)])?;
    assert_eq!(decode::<NullableStructRow>(&batch)?, [NullableStructRow { nested: None }, NullableStructRow { nested: Some(InnerStruct { alpha: 7, beta: None }) }]);
    Ok(())
}

#[test]
fn decode_rejects_required_struct_child_null_in_present_parent() -> Result<(), Failure> {
    let fields = Fields::from(vec![Field::new("alpha", DataType::Int32, true)]);
    let array = StructArray::try_new(fields, vec![Arc::new(Int32Array::from(vec![Some(7), None]))], Some(NullBuffer::from(vec![false, true])))?;
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("nested", array.data_type().clone(), true)])), vec![Arc::new(array)])?;
    assert_matches!(decode::<NullableStructRow>(&batch), Err(TablesError::Columns { columns, .. }) if columns.iter().all(|(field, error)| field.name() == "nested" && matches!(error, TablesError::Arrow(ArrowError::InvalidArgumentError(_)))));
    Ok(())
}

#[rstest]
#[case::list(ListEncoding::List, [vec![5, 6], vec![7, 8]])]
#[case::list_view(ListEncoding::View, [vec![7, 8], vec![5, 6]])]
fn decode_accepts_nullable_list_items_if_all_present(#[case] encoding: ListEncoding, #[case] want: [Vec<i64>; 2]) -> Result<(), Failure> {
    let array = encoding.array(Arc::new(Field::new("item", DataType::Int32, true)), Arc::new(Int32Array::from(vec![Some(5), Some(6), Some(7), Some(8)])), None)?;
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("items", array.data_type().clone(), false)])), vec![array])?;
    assert_eq!(decode::<ListRow>(&batch)?, want.map(|items| ListRow { items }));
    Ok(())
}

#[test]
fn decode_refuses_scalar_into_extension_list() -> Result<(), Failure> {
    let scalar = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("spans", DataType::Float64, false)])), vec![Arc::new(Float64Array::from(vec![1.0_f64]))])?;
    let outcome = decode::<UnitListRow>(&scalar);
    assert_matches!(outcome, Err(TablesError::Columns { columns, .. }) if columns.iter().all(|(field, error)| field.name() == "spans" && matches!(error, TablesError::Shape { .. })));
    Ok(())
}

#[test]
fn decode_preserves_nested_quantity_with_matching_units_extension() -> Result<(), Failure> {
    let values = ListArray::try_new(
        Arc::new(Length::field("foreign-name".to_owned())),
        OffsetBuffer::new(ScalarBuffer::from(vec![0_i32, 1, 3])),
        Arc::new(Float64Array::from(vec![4.5, -1.0, 2.25])),
        Some(NullBuffer::new_valid(2)),
    )?;
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("spans", values.data_type().clone(), false)])), vec![Arc::new(values)])?;
    assert_eq!(decode::<UnitListRow>(&batch)?, [UnitListRow { spans: vec![Length::new::<meter>(4.5)] }, UnitListRow { spans: vec![Length::new::<meter>(-1.0), Length::new::<meter>(2.25)] }]);
    Ok(())
}

#[test]
fn decode_refuses_uuid_of_matching_binary_storage_but_absent_extension() -> Result<(), Failure> {
    let bytes = FixedSizeBinaryArray::try_from_iter(core::iter::once([0_u8; 16].as_slice()))?;
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("id", DataType::FixedSizeBinary(16), true)])), vec![Arc::new(bytes)])?;
    let outcome = decode::<OptionalRecord>(&batch);
    assert_matches!(outcome, Err(TablesError::Columns { columns, .. }) if columns.iter().all(|(field, error)| field.name() == "id" && matches!(error, TablesError::Extension { .. })));
    Ok(())
}
