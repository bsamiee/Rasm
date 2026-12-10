use core::assert_matches;
use std::collections::{BTreeSet, HashMap};
use std::io::{self, Cursor};
use std::sync::{Arc, LazyLock};

use arrow::array::{BinaryArray, FixedSizeBinaryArray, Float64Array, Int32Array};
use arrow::datatypes::{DataType, Field, Schema};
use arrow::error::ArrowError;
use arrow::record_batch::RecordBatch;
use arrow_schema::extension::{EXTENSION_TYPE_NAME_KEY, ExtensionType as _, Uuid};
use bytes::Bytes;
use futures::TryStreamExt as _;
use jiff::Timestamp;
use parquet::arrow::arrow_reader::{ArrowPredicateFn, ArrowReaderMetadata, ArrowReaderOptions, RowFilter, RowSelection, RowSelector};
use parquet::arrow::{AsyncArrowWriter, ParquetRecordBatchStreamBuilder, ProjectionMask};
use parquet::basic::{ColumnOrder, SortOrder};
use parquet::errors::ParquetError;
use parquet::file::metadata::{FileMetaData, PageIndexPolicy, ParquetMetaData};
use parquet::file::properties::{EnabledStatistics, WriterProperties};
use parquet::file::statistics::Statistics;
use parquet::schema::types::ColumnPath;
use proptest::prelude::*;
use proptest::property_test;
use rasm_arrow::{Record, Scan, TablesError, lookup};
use rstest::rstest;
use serde::{Deserialize, Serialize};
use serde_with::serde_as;
use tokio::runtime::{Builder, Runtime};
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::fixtures::{Failure, ItemUuid, OptionalRecord, Sample};

// --- [CONSTANTS] -----------------------------------------------------------------------

static RUNTIME: LazyLock<io::Result<Runtime>> = LazyLock::new(|| Builder::new_current_thread().build());

// --- [MODELS] --------------------------------------------------------------------------

#[serde_as]
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct KeyOnly {
    #[serde_as(as = "rasm_arrow::Key")]
    id: ItemUuid,
}

impl Record for KeyOnly {
    fn schema() -> Arc<Schema> { Arc::new(Schema::new(vec![<ItemUuid as rasm_arrow::Column>::field("id".to_owned())])) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sample_row(index: u8) -> Sample {
    let mut bytes = [0_u8; 16];
    bytes[0] = index;
    bytes[15] = index.wrapping_mul(37);
    Sample {
        id: ItemUuid::from_bytes(bytes),
        recorded_at: Timestamp::from_millisecond(1_700_000_000_000 + i64::from(index) * 1_000).unwrap_or(Timestamp::UNIX_EPOCH),
        span: Length::new::<meter>(f64::from(index)),
        label: Some(format!("item-{index}")),
        tags: vec![i32::from(index)],
    }
}

async fn external_parquet<T>(rows: &[T], properties: WriterProperties) -> Result<Bytes, Failure>
where T: Record + Serialize {
    let mut buffer = Vec::new();
    let schema = T::schema();
    let mut writer = AsyncArrowWriter::try_new(&mut buffer, Arc::clone(&schema), Some(properties))?;
    let mut arrays = serde_arrow::ArrayBuilder::from_arrow(schema.fields())?;
    arrays.extend(rows)?;
    writer.write(&arrays.to_record_batch()?).await?;
    writer.close().await?;
    Ok(Bytes::from(buffer))
}

#[rstest]
#[case::bloom_and_page_index(true, true)]
#[case::bloom_only(true, false)]
#[case::page_index_only(false, true)]
#[case::neither_bloom_nor_page_index(false, false)]
#[tokio::test]
async fn lookup_matches_exact_subset_across_all_four_pruning_configurations(#[case] with_bloom: bool, #[case] with_page_index: bool) -> Result<(), Failure> {
    let rows = (0_u8..48).map(sample_row).collect::<Vec<_>>();
    let stats = if with_page_index { EnabledStatistics::Page } else { EnabledStatistics::Chunk };
    let props = WriterProperties::builder()
        .set_max_row_group_row_count(Some(12))
        .set_data_page_row_count_limit(4)
        .set_write_batch_size(4)
        .set_dictionary_enabled(false)
        .set_statistics_enabled(stats)
        .set_column_bloom_filter_enabled(ColumnPath::from("id"), with_bloom)
        .build();
    let bytes = external_parquet(&rows, props).await?;

    let targets = [rows[0].id, rows[15].id, rows[47].id, ItemUuid::from_bytes([0xFF; 16])];
    let reader_opts = ArrowReaderOptions::new().with_page_index_policy(PageIndexPolicy::from(with_page_index));
    let mut builder = ParquetRecordBatchStreamBuilder::new_with_options(Cursor::new(bytes), reader_opts).await?;
    assert_eq!(builder.metadata().num_row_groups(), 4);
    assert_eq!(builder.metadata().file_metadata().column_order(0).sort_order(), SortOrder::UNSIGNED);
    assert_eq!(builder.get_row_group_column_bloom_filter(0, 0).await?.is_some(), with_bloom);
    let pages = builder.metadata().page_index().and_then(|pages| pages.offset_index(0, 0));
    assert_eq!(pages.map(|index| index.page_locations().len()), with_page_index.then_some(3));
    let found = lookup::<Sample, _, _, _>(builder, Scan::default(), "id", targets).await?.try_collect::<Vec<_>>().await?.into_iter().flatten().collect::<Vec<_>>();
    assert_eq!(found, vec![rows[0].clone(), rows[15].clone(), rows[47].clone()]);
    Ok(())
}

#[rstest]
#[case::non_uuid("label")]
#[case::missing_in_record("absent")]
#[tokio::test]
async fn lookup_refuses_column_without_uuid_extension(#[case] column: &str) -> Result<(), Failure> {
    let rows = (0_u8..4).map(sample_row).collect::<Vec<_>>();
    let bytes = external_parquet(&rows, WriterProperties::default()).await?;
    let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(bytes)).await?;
    let bad = lookup::<Sample, _, _, _>(builder, Scan::default(), column, [rows[0].id]).await.err();
    assert_matches!(bad, Some(TablesError::KeyColumn { column: refused }) if refused == column);
    Ok(())
}

#[tokio::test]
async fn lookup_refuses_out_of_bounds_row_group() -> Result<(), Failure> {
    let rows = (0_u8..4).map(sample_row).collect::<Vec<_>>();
    let bytes = external_parquet(&rows, WriterProperties::default()).await?;
    let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(bytes)).await?;
    let bad = lookup::<Sample, _, _, _>(builder, Scan { row_groups: Some(vec![1]), .. }, "id", [rows[0].id]).await.err();
    assert_matches!(bad, Some(TablesError::Parquet(ParquetError::IndexOutOfBound(1, 1))));
    Ok(())
}

#[tokio::test]
async fn lookup_of_missing_nullable_key_column_yields_no_matching_rows() -> Result<(), Failure> {
    let span_only_schema = Arc::new(Schema::new(vec![<Length as rasm_arrow::Column>::field("span".to_owned()).with_nullable(true)]));
    let batch = RecordBatch::try_new(Arc::clone(&span_only_schema), vec![Arc::new(Float64Array::from(vec![Some(1.0), Some(2.0)]))])?;
    let mut buffer = Vec::new();
    let mut writer = AsyncArrowWriter::try_new(&mut buffer, span_only_schema, None)?;
    writer.write(&batch).await?;
    writer.close().await?;
    let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(buffer))).await?;
    let found = lookup::<OptionalRecord, _, _, _>(builder, Scan::default(), "id", [ItemUuid::from_bytes([1; 16])]).await?.try_collect::<Vec<_>>().await?.into_iter().flatten().collect::<Vec<_>>();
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
    let bytes = external_parquet(&rows, WriterProperties::default()).await?;
    let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(bytes)).await?;
    let found = lookup::<OptionalRecord, _, _, _>(builder, Scan::default(), "id", [wanted, wanted]).await?.try_collect::<Vec<_>>().await?.into_iter().flatten().collect::<Vec<_>>();
    assert_eq!(found, [rows[1].clone(), rows[3].clone()]);
    Ok(())
}

#[tokio::test]
async fn lookup_intersects_selected_row_groups_rows_and_caller_filter() -> Result<(), Failure> {
    let rows = (0_u8..18).map(sample_row).collect::<Vec<_>>();
    let bytes = external_parquet(&rows, WriterProperties::builder().set_max_row_group_row_count(Some(6)).build()).await?;
    let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(bytes)).await?;
    assert_eq!(builder.metadata().num_row_groups(), 3);
    let span_leaf = ProjectionMask::roots(builder.parquet_schema(), [2]);
    let predicate = ArrowPredicateFn::new(span_leaf, |slice: RecordBatch| {
        let spans = slice.column(0).as_any().downcast_ref::<Float64Array>().ok_or_else(|| ArrowError::InvalidArgumentError("expected f64".to_owned()))?;
        Ok(spans.iter().map(|value| value.map(|meters| meters >= 4.0)).collect())
    });
    let selection = RowSelection::from(vec![RowSelector::skip(2), RowSelector::select(8), RowSelector::skip(2)]);
    let scan = Scan { row_groups: Some(vec![0, 2]), selection: Some(selection), filter: Some(RowFilter::new(vec![Box::new(predicate)])) };
    let targets = [rows[1].id, rows[3].id, rows[4].id, rows[9].id, rows[12].id, rows[17].id];
    let found = lookup::<Sample, _, _, _>(builder, scan, "id", targets).await?.try_collect::<Vec<_>>().await?.into_iter().flatten().collect::<Vec<_>>();
    assert_eq!(found, [rows[4].clone(), rows[12].clone()]);
    Ok(())
}

#[tokio::test]
async fn lookup_fails_on_malformed_variable_length_binary_key_instead_of_dropping_it() -> Result<(), Failure> {
    let valid = [7_u8; 16];
    let bad = [1_u8, 2, 3, 4, 5];
    let schema = Arc::new(Schema::new(vec![Field::new("id", DataType::Binary, false).with_metadata(HashMap::from([(EXTENSION_TYPE_NAME_KEY.to_owned(), Uuid::NAME.to_owned())]))]));
    let batch = RecordBatch::try_new(Arc::clone(&schema), vec![Arc::new(BinaryArray::from_vec(vec![valid.as_slice(), bad.as_slice()]))])?;
    let mut buffer = Vec::new();
    let mut writer = AsyncArrowWriter::try_new(&mut buffer, schema, Some(WriterProperties::builder().set_statistics_enabled(EnabledStatistics::None).build()))?;
    writer.write(&batch).await?;
    let _meta = writer.close().await?;

    let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(buffer))).await?;
    let outcome = lookup::<KeyOnly, _, _, _>(builder, Scan::default(), "id", [ItemUuid::from_bytes(valid)]).await?.try_collect::<Vec<_>>().await;
    assert_matches!(outcome, Err(TablesError::Parquet(ParquetError::External(source))) if matches!(source.downcast_ref::<ArrowError>(), Some(ArrowError::InvalidArgumentError(_))));
    Ok(())
}

#[tokio::test]
async fn lookup_refuses_missing_required_key_column() -> Result<(), Failure> {
    let schema = Arc::new(Schema::new(vec![Field::new("other", DataType::Int32, false)]));
    let batch = RecordBatch::try_new(Arc::clone(&schema), vec![Arc::new(Int32Array::from(vec![1]))])?;
    let mut buffer = Vec::new();
    let mut writer = AsyncArrowWriter::try_new(&mut buffer, schema, None)?;
    writer.write(&batch).await?;
    writer.close().await?;
    let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(buffer))).await?;
    let got = lookup::<KeyOnly, _, _, _>(builder, Scan::default(), "id", [ItemUuid::from_bytes([1; 16])]).await.err();
    assert_matches!(got, Some(TablesError::Columns { columns, .. }) if columns.iter().all(|(field, error)| field.name() == "id" && matches!(error, ArrowError::SchemaError(_))));
    Ok(())
}

#[tokio::test]
async fn lookup_does_not_use_legacy_signed_statistics_to_exclude_unsigned_uuid() -> Result<(), Failure> {
    let key_schema = KeyOnly::schema();
    let keys = [[0x01; 16], [0x80; 16]];
    let raw_bytes = FixedSizeBinaryArray::try_from_iter(keys.iter().map(<[u8; 16]>::as_slice))?;
    let batch = RecordBatch::try_new(Arc::clone(&key_schema), vec![Arc::new(raw_bytes)])?;
    let mut bytes = Vec::new();
    let mut writer = AsyncArrowWriter::try_new(&mut bytes, key_schema, Some(WriterProperties::builder().set_statistics_enabled(EnabledStatistics::Chunk).build()))?;
    writer.write(&batch).await?;
    let meta = writer.close().await?;
    let original = meta.file_metadata();
    let legacy = FileMetaData::new(original.version(), original.num_rows(), original.created_by().map(str::to_owned), original.key_value_metadata().cloned(), original.schema_descr_ptr(), None);
    let group = meta.row_group(0).clone();
    let signed_stat = Statistics::fixed_len_byte_array(Some(keys[1].to_vec().into()), Some(keys[0].to_vec().into()), None, Some(0), true);
    let legacy_group = group.clone().into_builder().set_column_metadata(vec![group.column(0).clone().into_builder().set_statistics(signed_stat).build()?]).build()?;
    let legacy = Arc::new(ParquetMetaData::new(legacy, vec![legacy_group]));
    assert_eq!(legacy.file_metadata().column_order(0), ColumnOrder::UNDEFINED);
    let reader = ArrowReaderMetadata::try_new(legacy, ArrowReaderOptions::new())?;
    let builder = ParquetRecordBatchStreamBuilder::new_with_metadata(Cursor::new(Bytes::from(bytes)), reader);
    let got = lookup::<KeyOnly, _, _, _>(builder, Scan::default(), "id", [ItemUuid::from_bytes(keys[0])]).await?.try_collect::<Vec<_>>().await?.into_iter().flatten().collect::<Vec<_>>();
    assert_eq!(got, [KeyOnly { id: ItemUuid::from_bytes(keys[0]) }]);
    Ok(())
}

#[property_test]
fn lookup_matches_brute_force_filter_across_multi_row_group_parquet(
    #[strategy = prop::collection::vec(0_u8..32, 1..40)] indices: Vec<u8>,
    #[strategy = prop::collection::vec(0_u8..36, 0..10)] query_indices: Vec<u8>,
) -> Result<(), TestCaseError> {
    let rows = indices.into_iter().map(sample_row).collect::<Vec<_>>();
    let queries = query_indices.into_iter().map(|idx| sample_row(idx).id).collect::<Vec<_>>();
    let wanted = queries.iter().copied().collect::<BTreeSet<_>>();
    let expected = rows.iter().filter(|row| wanted.contains(&row.id)).cloned().collect::<Vec<_>>();

    let runtime = RUNTIME.as_ref().map_err(|error| TestCaseError::fail(error.to_string()))?;
    let got = runtime
        .block_on(async {
            let props = WriterProperties::builder()
                .set_max_row_group_row_count(Some(7))
                .set_data_page_row_count_limit(3)
                .set_write_batch_size(3)
                .set_statistics_enabled(EnabledStatistics::Page)
                .set_column_bloom_filter_enabled(ColumnPath::from("id"), true)
                .build();
            let bytes = external_parquet(&rows, props).await?;

            let lookup_builder = ParquetRecordBatchStreamBuilder::new_with_options(Cursor::new(bytes), ArrowReaderOptions::new().with_page_index_policy(PageIndexPolicy::from(true))).await?;
            let found = lookup::<Sample, _, _, _>(lookup_builder, Scan::default(), "id", queries).await?.try_collect::<Vec<_>>().await?.into_iter().flatten().collect::<Vec<_>>();
            Ok::<_, Failure>(found)
        })
        .map_err(|error| TestCaseError::fail(error.to_string()))?;

    prop_assert_eq!(got, expected);
    Ok(())
}
