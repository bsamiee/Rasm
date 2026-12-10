use core::assert_matches;
use std::collections::{BTreeSet, HashMap};
use std::io::{self, Cursor};
use std::sync::{Arc, LazyLock};

use arrow::array::{BinaryArray, FixedSizeBinaryArray, Float64Array, Int32Array};
use arrow::datatypes::{DataType, Field, Schema};
use arrow::record_batch::RecordBatch;
use arrow_schema::extension::{EXTENSION_TYPE_NAME_KEY, ExtensionType as _, Uuid};
use bytes::Bytes;
use futures::{TryStreamExt as _, stream};
use jiff::Timestamp;
use parquet::arrow::arrow_reader::{ArrowPredicateFn, ArrowReaderOptions, RowFilter, RowSelection, RowSelector};
use parquet::arrow::{AsyncArrowWriter, ParquetRecordBatchStreamBuilder, ProjectionMask};
use parquet::errors::ParquetError;
use parquet::file::metadata::PageIndexPolicy;
use parquet::file::properties::{EnabledStatistics, WriterProperties};
use proptest::prelude::*;
use proptest::property_test;
use rasm_arrow::{Record as _, Scan, TablesError, lookup, properties, read, write};
use rstest::rstest;
use serde::{Deserialize, Serialize};
use serde_with::serde_as;
use tokio::runtime::{Builder, Runtime};
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::{Failure, ItemUuid, OptionalRecord, Sample};

// --- [CONSTANTS] -----------------------------------------------------------------------

static RUNTIME: LazyLock<io::Result<Runtime>> = LazyLock::new(|| Builder::new_current_thread().build());

// --- [MODELS] --------------------------------------------------------------------------

#[serde_as]
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct KeyOnly {
    #[serde_as(as = "rasm_arrow::Key")]
    id: ItemUuid,
}

impl rasm_arrow::Record for KeyOnly {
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

async fn write_parquet(rows: &[Sample], props: WriterProperties, use_arrow_props: bool) -> Result<Bytes, Failure> {
    let mut buffer = Vec::new();
    if use_arrow_props {
        let _meta = write::<Sample, _, _, TablesError>(&mut buffer, stream::iter([Ok(rows.to_vec())]), &props).await?;
    } else {
        let schema = Sample::schema();
        let mut writer = AsyncArrowWriter::try_new(&mut buffer, Arc::clone(&schema), Some(props))?;
        for chunk in rows.chunks(8) {
            let mut builder = serde_arrow::ArrayBuilder::from_arrow(schema.fields())?;
            builder.extend(chunk)?;
            writer.write(&builder.to_record_batch()?).await?;
            writer.flush().await?;
        }
        let _meta = writer.close().await?;
    }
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
        .set_statistics_enabled(stats)
        .set_bloom_filter_enabled(with_bloom)
        .build();
    let bytes = write_parquet(&rows, props, with_bloom).await?;

    let targets = [rows[0].id, rows[15].id, rows[47].id, ItemUuid::from_bytes([0xFF; 16])];
    let reader_opts = ArrowReaderOptions::new().with_page_index_policy(PageIndexPolicy::from(with_page_index));
    let builder = ParquetRecordBatchStreamBuilder::new_with_options(Cursor::new(bytes), reader_opts).await?;
    let found = lookup::<Sample, _, _, _>(builder, Scan::default(), "id", targets).await?.try_collect::<Vec<_>>().await?.into_iter().flatten().collect::<Vec<_>>();
    assert_eq!(found, vec![rows[0].clone(), rows[15].clone(), rows[47].clone()]);
    Ok(())
}

#[tokio::test]
async fn lookup_refuses_non_uuid_column_and_out_of_bounds_row_group() -> Result<(), Failure> {
    let rows = (0_u8..4).map(sample_row).collect::<Vec<_>>();
    let bytes = write_parquet(&rows, WriterProperties::default(), true).await?;

    let col_builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(bytes.clone())).await?;
    let bad_col = lookup::<Sample, _, _, _>(col_builder, Scan::default(), "label", [rows[0].id]).await.err();
    assert_matches!(bad_col, Some(TablesError::KeyColumn { column }) if column == "label");

    let rg_builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(bytes)).await?;
    let bad_rg = lookup::<Sample, _, _, _>(rg_builder, Scan { row_groups: Some(vec![99]), .. }, "id", [rows[0].id]).await.err();
    assert_matches!(bad_rg, Some(TablesError::Parquet(ParquetError::IndexOutOfBound(99, 1))));
    Ok(())
}

#[tokio::test]
async fn lookup_handles_missing_nullable_key_column_and_composes_scan_selection_and_filter() -> Result<(), Failure> {
    let span_only_schema = Arc::new(Schema::new(vec![<Length as rasm_arrow::Column>::field("span".to_owned()).with_nullable(true)]));
    let batch = RecordBatch::try_new(Arc::clone(&span_only_schema), vec![Arc::new(Float64Array::from(vec![Some(1.0), Some(2.0)]))])?;
    let mut buffer = Vec::new();
    let mut writer = AsyncArrowWriter::try_new(&mut buffer, span_only_schema, None)?;
    writer.write(&batch).await?;
    let _meta = writer.close().await?;

    let missing_builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(buffer))).await?;
    let missing_empty = lookup::<OptionalRecord, _, _, _>(missing_builder, Scan::default(), "id", [ItemUuid::from_bytes([1; 16])])
        .await?
        .try_collect::<Vec<_>>()
        .await?
        .into_iter()
        .flatten()
        .next()
        .is_none();
    assert!(missing_empty, "absent nullable key column yields empty stream");

    let rows = (0_u8..12).map(sample_row).collect::<Vec<_>>();
    let bytes = write_parquet(&rows, WriterProperties::default(), true).await?;
    let filter_builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(bytes)).await?;
    let span_leaf = ProjectionMask::roots(filter_builder.parquet_schema(), [2]);
    let predicate = ArrowPredicateFn::new(span_leaf, |slice: RecordBatch| {
        let spans = slice.column(0).as_any().downcast_ref::<Float64Array>().ok_or_else(|| arrow::error::ArrowError::InvalidArgumentError("expected f64".to_owned()))?;
        Ok(spans.iter().map(|value| value.map(|meters| meters >= 5.0)).collect())
    });
    let selection = RowSelection::from(vec![RowSelector::skip(2), RowSelector::select(8), RowSelector::skip(2)]);
    let scan = Scan { row_groups: None, selection: Some(selection), filter: Some(RowFilter::new(vec![Box::new(predicate)])) };
    let targets = [rows[1].id, rows[3].id, rows[6].id, rows[11].id];
    let found = lookup::<Sample, _, _, _>(filter_builder, scan, "id", targets).await?.try_collect::<Vec<_>>().await?.into_iter().flatten().collect::<Vec<_>>();
    assert_eq!(found, vec![rows[6].clone()], "intersection of lookup keys, selection [2..10), and span >= 5.0");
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
    assert_matches!(outcome, Err(TablesError::Parquet(_)), "malformed 5-byte binary entry must fail cast strictly");
    Ok(())
}

#[tokio::test]
async fn lookup_handles_missing_required_key_column_and_legacy_unordered_statistics() -> Result<(), Failure> {
    let schema = Arc::new(Schema::new(vec![Field::new("other", DataType::Int32, false)]));
    let batch = RecordBatch::try_new(Arc::clone(&schema), vec![Arc::new(Int32Array::from(vec![1]))])?;
    let mut buffer = Vec::new();
    let mut writer = AsyncArrowWriter::try_new(&mut buffer, schema, None)?;
    writer.write(&batch).await?;
    let _first_meta = writer.close().await?;

    let missing_builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(buffer))).await?;
    let outcome = lookup::<KeyOnly, _, _, _>(missing_builder, Scan::default(), "id", [ItemUuid::from_bytes([1; 16])]).await.err();
    assert_matches!(outcome, Some(TablesError::Columns { .. }));

    let key_schema = KeyOnly::schema();
    let raw_bytes = FixedSizeBinaryArray::try_from_iter([[1_u8; 16].as_slice(), [2_u8; 16].as_slice()].into_iter())?;
    let key_batch = RecordBatch::try_new(Arc::clone(&key_schema), vec![Arc::new(raw_bytes)])?;
    let mut raw_buf = Vec::new();
    let mut raw_writer = AsyncArrowWriter::try_new(&mut raw_buf, key_schema, Some(properties(&KeyOnly::schema(), &WriterProperties::builder().set_statistics_enabled(EnabledStatistics::None).build())?))?;
    raw_writer.write(&key_batch).await?;
    let _raw_meta = raw_writer.close().await?;

    let raw_builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(raw_buf))).await?;
    let found = lookup::<KeyOnly, _, _, _>(raw_builder, Scan::default(), "id", [ItemUuid::from_bytes([2; 16])]).await?.try_collect::<Vec<_>>().await?.into_iter().flatten().collect::<Vec<_>>();
    assert_eq!(found, vec![KeyOnly { id: ItemUuid::from_bytes([2; 16]) }]);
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

    let runtime = RUNTIME.as_ref().map_err(|error| TestCaseError::fail(error.to_string()))?;
    let (got, brute) = runtime
        .block_on(async {
            let props = WriterProperties::builder().set_max_row_group_row_count(Some(7)).set_data_page_row_count_limit(3).set_statistics_enabled(EnabledStatistics::Page).build();
            let bytes = write_parquet(&rows, props, true).await?;

            let read_builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(bytes.clone())).await?;
            let expected = read::<Sample, _>(read_builder)?.try_collect::<Vec<_>>().await?.into_iter().flatten().filter(|row| wanted.contains(&row.id)).collect::<Vec<_>>();

            let lookup_builder = ParquetRecordBatchStreamBuilder::new_with_options(Cursor::new(bytes), ArrowReaderOptions::new().with_page_index_policy(PageIndexPolicy::from(true))).await?;
            let found = lookup::<Sample, _, _, _>(lookup_builder, Scan::default(), "id", queries).await?.try_collect::<Vec<_>>().await?.into_iter().flatten().collect::<Vec<_>>();
            Ok::<_, Failure>((found, expected))
        })
        .map_err(|error| TestCaseError::fail(error.to_string()))?;

    prop_assert_eq!(got, brute);
    Ok(())
}
