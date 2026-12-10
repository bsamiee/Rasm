use core::assert_matches;
use std::collections::BTreeMap;
use std::sync::Arc;

use arrow::array::{
    Array as _, ArrayRef, DictionaryArray, FixedSizeBinaryArray, FixedSizeListArray, Float32Array, Float64Array, Int16Array, Int32Array, Int64Array, LargeListArray, LargeListViewArray, ListArray,
    ListViewArray, MapArray, NullArray, RunArray, StringArray, StructArray,
};
use arrow::buffer::{NullBuffer, OffsetBuffer, ScalarBuffer};
use arrow::datatypes::{DataType, Field, Fields, Int32Type, Schema, SchemaRef};
use arrow::record_batch::RecordBatch;
use rasm_arrow::{Column as _, Record, TablesError, decode};
use rstest::rstest;
use serde::{Deserialize, Serialize};
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::{Failure, OptionalRecord};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct NumericRow {
    count: i64,
    value: f64,
    note: Option<String>,
}

impl Record for NumericRow {
    fn schema() -> SchemaRef {
        Arc::new(Schema::new(vec![
            Field::new("count", DataType::Int64, false),
            Field::new("value", DataType::Float64, false),
            Field::new("note", DataType::Utf8, true),
        ]))
    }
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
        let entries = Field::new(
            "entries",
            DataType::Struct(Fields::from(vec![Field::new("keys", DataType::Utf8, false), Field::new("values", DataType::Int64, false)])),
            false,
        );
        Arc::new(Schema::new(vec![Field::new("pairs", DataType::Map(Arc::new(entries), false), false)]))
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct ListRow {
    items: Vec<i64>,
}

impl Record for ListRow {
    fn schema() -> SchemaRef {
        Arc::new(Schema::new(vec![Field::new_list("items", Field::new(Field::LIST_FIELD_DEFAULT_NAME, DataType::Int64, false), false)]))
    }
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
    assert_matches!(decode::<NarrowRow>(&batch), Err(TablesError::Columns { columns, .. }) if columns.len().get() == 1);
    Ok(())
}

#[test]
fn decode_accumulates_all_column_failures_in_one_pass() -> Result<(), Failure> {
    let schema = Arc::new(Schema::new(vec![Field::new("count", DataType::Int64, true)]));
    let batch = RecordBatch::try_new(schema, vec![Arc::new(Int64Array::from(vec![Some(1), None]))])?;
    let outcome = decode::<NumericRow>(&batch);
    assert_matches!(outcome, Err(TablesError::Columns { columns, .. }) if columns.len().get() == 2);
    Ok(())
}

#[test]
fn decode_refuses_wrong_units_extension_metadata() -> Result<(), Failure> {
    let wrong_unit = uom::si::f64::Time::field("span".to_owned());
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![wrong_unit])), vec![Arc::new(Float64Array::from(vec![3.0_f64]))])?;
    assert_matches!(decode::<UnitRow>(&batch), Err(TablesError::Columns { columns, .. }) if columns.len().get() == 1);
    Ok(())
}

#[test]
fn decode_conforms_reordered_struct_and_nested_dictionary_and_run_end_encoded() -> Result<(), Failure> {
    let source_fields = Fields::from(vec![Field::new("extra", DataType::Int32, false), Field::new("alpha", DataType::Int32, false)]);
    let struct_array = StructArray::try_new(
        source_fields.clone(),
        vec![Arc::new(Int32Array::from(vec![99, 100])), Arc::new(Int32Array::from(vec![7, 8]))],
        None,
    )?;

    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("nested", DataType::Struct(source_fields), false)])), vec![Arc::new(struct_array.clone())])?;
    let expected = vec![StructRow { nested: InnerStruct { alpha: 7, beta: None } }, StructRow { nested: InnerStruct { alpha: 8, beta: None } }];
    assert_eq!(decode::<StructRow>(&batch)?, expected);

    let dict = DictionaryArray::<Int32Type>::try_new(Int32Array::from(vec![0, 1]), Arc::new(struct_array.clone()))?;
    let dict_batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("nested", dict.data_type().clone(), false)])), vec![Arc::new(dict)])?;
    assert_eq!(decode::<StructRow>(&dict_batch)?, expected);

    let run = RunArray::<Int32Type>::try_new(&Int32Array::from(vec![1, 2]), &struct_array)?;
    let run_batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("nested", run.data_type().clone(), false)])), vec![Arc::new(run)])?;
    assert_eq!(decode::<StructRow>(&run_batch)?, expected);
    Ok(())
}

#[rstest]
#[case::matching_unsorted_map(false, true)]
#[case::mismatched_sorted_map(true, false)]
fn decode_conforms_map_entries_and_checks_sorted_flag(#[case] keys_sorted: bool, #[case] accepted: bool) -> Result<(), Failure> {
    let entries_field = Arc::new(Field::new(
        "entries",
        DataType::Struct(Fields::from(vec![Field::new("keys", DataType::Utf8, false), Field::new("values", DataType::Int32, false)])),
        false,
    ));
    let entries = StructArray::try_new(
        Fields::from(vec![Field::new("keys", DataType::Utf8, false), Field::new("values", DataType::Int32, false)]),
        vec![Arc::new(StringArray::from(vec!["k1", "k2"])), Arc::new(Int32Array::from(vec![10, 20]))],
        None,
    )?;
    let map = MapArray::try_new(Arc::clone(&entries_field), OffsetBuffer::new(ScalarBuffer::from(vec![0_i32, 2])), entries, None, keys_sorted)?;
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("pairs", map.data_type().clone(), false)])), vec![Arc::new(map)])?;
    let decoded = decode::<MapRow>(&batch);
    if accepted {
        assert_eq!(decoded?, vec![MapRow { pairs: BTreeMap::from([("k1".to_owned(), 10), ("k2".to_owned(), 20)]) }]);
    } else {
        assert_matches!(decoded, Err(TablesError::Columns { .. }));
    }
    Ok(())
}

#[rstest]
#[case::list(0)]
#[case::large_list(1)]
#[case::list_view(2)]
#[case::large_list_view(3)]
#[case::fixed_size_list(4)]
fn decode_conforms_all_five_list_variants(#[case] variant: u8) -> Result<(), Failure> {
    let item_field = Arc::new(Field::new("item", DataType::Int32, false));
    let values: ArrayRef = Arc::new(Int32Array::from(vec![1, 2, 3, 4]));
    let array: ArrayRef = match variant {
        0 => Arc::new(ListArray::try_new(Arc::clone(&item_field), OffsetBuffer::new(ScalarBuffer::from(vec![0_i32, 2, 4])), values, None)?),
        1 => Arc::new(LargeListArray::try_new(Arc::clone(&item_field), OffsetBuffer::new(ScalarBuffer::from(vec![0_i64, 2, 4])), values, None)?),
        2 => Arc::new(ListViewArray::try_new(Arc::clone(&item_field), ScalarBuffer::from(vec![0_i32, 2]), ScalarBuffer::from(vec![2_i32, 2]), values, None)?),
        3 => Arc::new(LargeListViewArray::try_new(Arc::clone(&item_field), ScalarBuffer::from(vec![0_i64, 2]), ScalarBuffer::from(vec![2_i64, 2]), values, None)?),
        _ => Arc::new(FixedSizeListArray::try_new(Arc::clone(&item_field), 2, values, None)?),
    };
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("items", array.data_type().clone(), false)])), vec![array])?;
    assert_eq!(decode::<ListRow>(&batch)?, vec![ListRow { items: vec![1, 2] }, ListRow { items: vec![3, 4] }]);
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

#[rstest]
#[case::list(false)]
#[case::fixed_size_list(true)]
fn decode_refuses_null_items_when_conformed_to_non_nullable_list(#[case] fixed: bool) -> Result<(), Failure> {
    let item_field = Arc::new(Field::new("item", DataType::Int64, true));
    let values: ArrayRef = Arc::new(Int64Array::from(vec![Some(1), None]));
    let array: ArrayRef = if fixed {
        Arc::new(FixedSizeListArray::try_new(item_field, 2, values, None)?)
    } else {
        Arc::new(ListArray::try_new(item_field, OffsetBuffer::new(ScalarBuffer::from(vec![0_i32, 2])), values, None)?)
    };
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("items", array.data_type().clone(), false)])), vec![array])?;
    assert_matches!(decode::<ListRow>(&batch), Err(TablesError::Columns { columns, .. }) if columns.len().get() == 1);
    Ok(())
}

#[test]
fn decode_accepts_nullable_list_with_zero_nulls_and_refuses_scalar_into_extension_list() -> Result<(), Failure> {
    let item_field = Arc::new(Field::new("item", DataType::Int32, true));
    let list = ListArray::try_new(item_field, OffsetBuffer::new(ScalarBuffer::from(vec![0_i32, 2])), Arc::new(Int32Array::from(vec![Some(5), Some(6)])), None)?;
    let batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("items", list.data_type().clone(), false)])), vec![Arc::new(list)])?;
    assert_eq!(decode::<ListRow>(&batch)?, vec![ListRow { items: vec![5, 6] }]);

    let scalar = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("spans", DataType::Float64, false)])), vec![Arc::new(Float64Array::from(vec![1.0_f64]))])?;
    assert_matches!(decode::<UnitListRow>(&scalar), Err(TablesError::Columns { .. }));

    let valid_units = ListArray::try_new(
        Arc::new(Length::field(Field::LIST_FIELD_DEFAULT_NAME.to_owned())),
        OffsetBuffer::new(ScalarBuffer::from(vec![0_i32, 1])),
        Arc::new(Float64Array::from(vec![4.5_f64])),
        Some(NullBuffer::new_valid(1)),
    )?;
    let unit_batch = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("spans", valid_units.data_type().clone(), false)])), vec![Arc::new(valid_units)])?;
    assert_eq!(decode::<UnitListRow>(&unit_batch)?, vec![UnitListRow { spans: vec![Length::new::<meter>(4.5)] }]);

    let bad_uuid = FixedSizeBinaryArray::try_from_iter(core::iter::once([0_u8; 16].as_slice()))?;
    let missing_ext = RecordBatch::try_new(Arc::new(Schema::new(vec![Field::new("id", DataType::FixedSizeBinary(16), true)])), vec![Arc::new(bad_uuid)])?;
    assert_matches!(decode::<OptionalRecord>(&missing_ext), Err(TablesError::Columns { .. }));
    Ok(())
}
