use core::{assert_matches, iter};
use std::collections::HashMap;
use std::io::Cursor;
use std::sync::Arc;

use arrow::array::{ArrayRef, BinaryArray, FixedSizeBinaryArray, Float64Array, Int32Array};
use arrow::compute::kernels::cmp::gt_eq;
use arrow::datatypes::{DataType, Field, Schema};
use arrow::error::ArrowError;
use arrow::record_batch::RecordBatch;
use arrow_schema::extension::{EXTENSION_TYPE_NAME_KEY, ExtensionType as _, Uuid};
use futures::TryStreamExt as _;
use jiff::Timestamp;
use parquet::arrow::arrow_reader::{ArrowPredicateFn, ArrowReaderMetadata, ArrowReaderOptions, RowFilter, RowSelection, RowSelector};
use parquet::arrow::{ParquetRecordBatchStreamBuilder, ProjectionMask};
use parquet::basic::{ColumnOrder, SortOrder};
use parquet::errors::ParquetError;
use parquet::file::metadata::{FileMetaData, PageIndexPolicy, ParquetMetaData};
use parquet::file::properties::{EnabledStatistics, WriterProperties};
use parquet::file::statistics::Statistics;
use parquet::schema::types::ColumnPath;
use proptest::{prop_assert_eq, property_test};
use rasm_arrow::columns::{Column as _, Key};
use rasm_arrow::storage::{Scan, lookup};
use rasm_arrow::{Record, RecordError};
use rstest::rstest;
use serde::{Deserialize, Serialize};
use serde_with::serde_as;
use tokio::runtime::Builder;
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::errors::Failure;
use crate::fixtures::{ItemUuid, OptionalRecord, Sample, assert_refused, parquet_batch};

// --- [MODELS] --------------------------------------------------------------------------

#[serde_as]
#[derive(Debug, PartialEq, Deserialize)]
struct KeyOnly {
    #[serde_as(as = "Key")]
    id: ItemUuid,
}

impl Record for KeyOnly {
    fn schema() -> Arc<Schema> { Arc::new(Schema::new(vec![ItemUuid::field("id")])) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sample_row(index: u8) -> Result<Sample, jiff::Error> {
    Ok(Sample {
        id: sample_id(index),
        recorded_at: Timestamp::from_millisecond(1_700_000_000_000 + i64::from(index) * 1_000)?,
        span: Length::new::<meter>(f64::from(index)),
        label: Some(format!("item-{index}")),
        tags: vec![i32::from(index)],
    })
}

fn sample_id(index: u8) -> ItemUuid {
    ItemUuid::from_bytes(core::array::from_fn(|position| match position {
        0 => index,
        15 => index ^ 0x5A,
        _ => 0,
    }))
}

fn external_parquet<T>(rows: &[T], properties: Option<WriterProperties>) -> Result<Cursor<Vec<u8>>, Failure>
where T: Record + Serialize {
    let batch = serde_arrow::to_record_batch(T::schema().fields(), &rows)?;
    Ok(parquet_batch(&batch, properties)?.0)
}

#[rstest]
#[case::bloom_and_page_index(true, EnabledStatistics::Page)]
#[case::bloom_only(true, EnabledStatistics::Chunk)]
#[case::page_index_only(false, EnabledStatistics::Page)]
#[case::neither_bloom_nor_page_index(false, EnabledStatistics::Chunk)]
#[tokio::test]
async fn lookup_matches_exact_subset_across_all_four_pruning_configurations(#[case] with_bloom: bool, #[case] statistics: EnabledStatistics) -> Result<(), Failure> {
    let rows = (0_u8..48).map(sample_row).collect::<Result<Vec<_>, _>>()?;
    let props = WriterProperties::builder()
        .set_max_row_group_row_count(Some(12))
        .set_data_page_row_count_limit(4)
        .set_write_batch_size(4)
        .set_dictionary_enabled(false)
        .set_statistics_enabled(statistics)
        .set_column_bloom_filter_enabled(ColumnPath::from("id"), with_bloom)
        .build();
    let input = external_parquet(&rows, Some(props))?;
    let expected = [0, 15, 47].map(|index| rows[index].clone());
    let targets = iter::chain(expected.each_ref().map(|row| row.id), [ItemUuid::from_bytes([0xFF; 16])]);
    let with_page_index = matches!(statistics, EnabledStatistics::Page);
    let reader_opts = ArrowReaderOptions::new().with_page_index_policy(PageIndexPolicy::from(with_page_index));
    let mut builder = ParquetRecordBatchStreamBuilder::new_with_options(input, reader_opts).await?;
    assert_eq!(builder.metadata().num_row_groups(), 4);
    assert_eq!(builder.metadata().file_metadata().column_order(0).sort_order(), SortOrder::UNSIGNED);
    assert_eq!(builder.get_row_group_column_bloom_filter(0, 0).await?.is_some(), with_bloom);
    let pages = builder.metadata().page_index().and_then(|pages| pages.offset_index(0, 0));
    assert_eq!(pages.map(|index| index.page_locations().len()), with_page_index.then_some(3));
    let found = lookup::<Sample, _, _, _>(builder, Scan::default(), "id", targets).await?.try_concat().await?;
    assert_eq!(found, expected);
    Ok(())
}

#[rstest]
#[case::non_uuid("label")]
#[case::missing_in_record("absent")]
#[tokio::test]
async fn lookup_refuses_column_without_uuid_extension(#[case] column: &str) -> Result<(), Failure> {
    let rows = (0_u8..4).map(sample_row).collect::<Result<Vec<_>, _>>()?;
    let builder = ParquetRecordBatchStreamBuilder::new(external_parquet(&rows, None)?).await?;
    let bad = lookup::<Sample, _, _, _>(builder, Scan::default(), column, [rows[0].id]).await.err();
    assert_matches!(bad, Some(RecordError::KeyColumn { column: refused }) if refused == column);
    Ok(())
}

#[tokio::test]
async fn lookup_refuses_out_of_bounds_row_group() -> Result<(), Failure> {
    let rows = (0_u8..4).map(sample_row).collect::<Result<Vec<_>, _>>()?;
    let builder = ParquetRecordBatchStreamBuilder::new(external_parquet(&rows, None)?).await?;
    let bad = lookup::<Sample, _, _, _>(builder, Scan { row_groups: Some(vec![1]), .. }, "id", [rows[0].id]).await.err();
    assert_matches!(bad, Some(RecordError::Parquet(ParquetError::IndexOutOfBound(1, 1))));
    Ok(())
}

#[tokio::test]
async fn lookup_of_missing_nullable_key_column_yields_no_matching_rows() -> Result<(), Failure> {
    let schema = Arc::new(Schema::new(vec![<Option<Length>>::field("span")]));
    let batch = RecordBatch::try_new(schema, vec![Arc::new(Float64Array::from(vec![1.0, 2.0]))])?;
    let builder = ParquetRecordBatchStreamBuilder::new(parquet_batch(&batch, None)?.0).await?;
    let found = lookup::<OptionalRecord, _, _, _>(builder, Scan::default(), "id", [ItemUuid::from_bytes([1; 16])]).await?.try_concat().await?;
    assert_eq!(found, Vec::<OptionalRecord>::new());
    Ok(())
}

#[tokio::test]
async fn lookup_matches_duplicate_rows_but_excludes_null_and_unrequested_keys() -> Result<(), Failure> {
    let wanted = ItemUuid::from_bytes([0xB7; 16]);
    let rows = [
        OptionalRecord { id: None, span: Some(Length::new::<meter>(1.0)) },
        OptionalRecord { id: Some(wanted), span: Some(Length::new::<meter>(2.0)) },
        OptionalRecord { id: Some(ItemUuid::from_bytes([0xF9; 16])), span: None },
        OptionalRecord { id: Some(wanted), span: Some(Length::new::<meter>(3.0)) },
    ];
    let builder = ParquetRecordBatchStreamBuilder::new(external_parquet(&rows, None)?).await?;
    let found = lookup::<OptionalRecord, _, _, _>(builder, Scan::default(), "id", [wanted, wanted]).await?.try_concat().await?;
    assert_eq!(found, [rows[1].clone(), rows[3].clone()]);
    Ok(())
}

#[tokio::test]
async fn lookup_intersects_selected_row_groups_rows_and_caller_filter() -> Result<(), Failure> {
    let rows = (0_u8..18).map(sample_row).collect::<Result<Vec<_>, _>>()?;
    let properties = WriterProperties::builder().set_max_row_group_row_count(Some(6)).build();
    let builder = ParquetRecordBatchStreamBuilder::new(external_parquet(&rows, Some(properties))?).await?;
    assert_eq!(builder.metadata().num_row_groups(), 3);
    let span_leaf = ProjectionMask::roots(builder.parquet_schema(), [2]);
    let predicate = ArrowPredicateFn::new(span_leaf, |slice: RecordBatch| gt_eq(slice.column(0), &Float64Array::new_scalar(4.0)));
    let selection = RowSelection::from(vec![RowSelector::skip(2), RowSelector::select(8), RowSelector::skip(2)]);
    let scan = Scan { row_groups: Some(vec![0, 2]), selection: Some(selection), filter: Some(RowFilter::new(vec![Box::new(predicate)])) };
    let targets = [rows[1].id, rows[3].id, rows[4].id, rows[9].id, rows[12].id, rows[17].id];
    let found = lookup::<Sample, _, _, _>(builder, scan, "id", targets).await?.try_concat().await?;
    assert_eq!(found, [rows[4].clone(), rows[12].clone()]);
    Ok(())
}

#[tokio::test]
async fn lookup_fails_on_malformed_variable_length_binary_key_instead_of_dropping_it() -> Result<(), Failure> {
    let valid = [7_u8; 16];
    let bad = [1_u8, 2, 3, 4, 5];
    let schema = Arc::new(Schema::new(vec![Field::new("id", DataType::Binary, false).with_metadata(HashMap::from([(EXTENSION_TYPE_NAME_KEY.to_owned(), Uuid::NAME.to_owned())]))]));
    let batch = RecordBatch::try_new(schema, vec![Arc::new(BinaryArray::from_iter_values([valid.as_slice(), bad.as_slice()]))])?;
    let properties = WriterProperties::builder().set_statistics_enabled(EnabledStatistics::None).build();
    let builder = ParquetRecordBatchStreamBuilder::new(parquet_batch(&batch, Some(properties))?.0).await?;
    let outcome = lookup::<KeyOnly, _, _, _>(builder, Scan::default(), "id", [ItemUuid::from_bytes(valid)]).await?.try_concat().await;
    assert_matches!(outcome, Err(RecordError::Parquet(ParquetError::External(source))) if matches!(source.downcast_ref::<ArrowError>(), Some(ArrowError::InvalidArgumentError(_))));
    Ok(())
}

#[tokio::test]
async fn lookup_refuses_missing_required_key_column() -> Result<(), Failure> {
    let batch = RecordBatch::try_from_iter([("other", Arc::new(Int32Array::from(vec![1])) as ArrayRef)])?;
    let builder = ParquetRecordBatchStreamBuilder::new(parquet_batch(&batch, None)?.0).await?;
    assert_refused!(lookup::<KeyOnly, _, _, _>(builder, Scan::default(), "id", [ItemUuid::from_bytes([1; 16])]).await.err(), [("id", RecordError::Absent)]);
    Ok(())
}

#[tokio::test]
async fn lookup_does_not_use_legacy_signed_statistics_to_exclude_unsigned_uuid() -> Result<(), Failure> {
    let keys = [[0x01; 16], [0x80; 16]];
    let raw_bytes = FixedSizeBinaryArray::try_from_iter(keys.iter().map(<[u8; 16]>::as_slice))?;
    let batch = RecordBatch::try_new(KeyOnly::schema(), vec![Arc::new(raw_bytes)])?;
    let properties = WriterProperties::builder().set_statistics_enabled(EnabledStatistics::Chunk).build();
    let (input, meta) = parquet_batch(&batch, Some(properties))?;
    let original = meta.file_metadata();
    let legacy = FileMetaData::new(original.version(), original.num_rows(), original.created_by().map(str::to_owned), original.key_value_metadata().cloned(), original.schema_descr_ptr(), None);
    let group = meta.row_group(0);
    let signed_stat = Statistics::fixed_len_byte_array(Some(keys[1].to_vec().into()), Some(keys[0].to_vec().into()), None, Some(0), true);
    let legacy_group = group.clone().into_builder().set_column_metadata(vec![group.column(0).clone().into_builder().set_statistics(signed_stat).build()?]).build()?;
    let legacy = Arc::new(ParquetMetaData::new(legacy, vec![legacy_group]));
    assert_eq!(legacy.file_metadata().column_order(0), ColumnOrder::UNDEFINED);
    let reader = ArrowReaderMetadata::try_new(legacy, ArrowReaderOptions::new())?;
    let builder = ParquetRecordBatchStreamBuilder::new_with_metadata(input, reader);
    let got = lookup::<KeyOnly, _, _, _>(builder, Scan::default(), "id", [ItemUuid::from_bytes(keys[0])]).await?.try_concat().await?;
    assert_eq!(got, [KeyOnly { id: ItemUuid::from_bytes(keys[0]) }]);
    Ok(())
}

#[property_test]
fn lookup_matches_brute_force_filter_across_multi_row_group_parquet(
    #[strategy = proptest::collection::vec(0_u8..32, 1..40)] indices: Vec<u8>,
    #[strategy = proptest::collection::vec(0_u8..36, 0..10)] query_indices: Vec<u8>,
) -> proptest::test_runner::TestCaseResult {
    let rows = indices.into_iter().map(sample_row).collect::<Result<Vec<_>, _>>()?;
    let queries = query_indices.into_iter().map(sample_id).collect::<Vec<_>>();
    let expected = rows.iter().filter(|row| queries.contains(&row.id)).cloned().collect::<Vec<_>>();

    let runtime = Builder::new_current_thread().build()?;
    let got = runtime.block_on(async {
        let props = WriterProperties::builder()
            .set_max_row_group_row_count(Some(7))
            .set_data_page_row_count_limit(3)
            .set_write_batch_size(3)
            .set_statistics_enabled(EnabledStatistics::Page)
            .set_column_bloom_filter_enabled(ColumnPath::from("id"), true)
            .build();
        let options = ArrowReaderOptions::new().with_page_index_policy(PageIndexPolicy::from(true));
        let lookup_builder = ParquetRecordBatchStreamBuilder::new_with_options(external_parquet(&rows, Some(props))?, options).await?;
        lookup::<Sample, _, _, _>(lookup_builder, Scan::default(), "id", queries).await?.try_concat().await.map_err(Failure::from)
    })?;

    prop_assert_eq!(got, expected);
    Ok(())
}
