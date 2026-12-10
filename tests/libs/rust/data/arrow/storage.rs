use core::assert_matches;
use std::io::{self, Cursor};
use std::sync::{Arc, LazyLock};

use arrow::array::{AsArray as _, Int32Array, StringArray};
use arrow::datatypes::{DataType, Field, Float64Type, Int32Type, Schema, SchemaRef, TimestampNanosecondType};
use arrow::error::ArrowError;
use arrow::record_batch::RecordBatch;
use bytes::Bytes;
use futures::{TryStreamExt as _, stream};
use jiff::Timestamp;
use parquet::arrow::arrow_reader::ParquetRecordBatchReaderBuilder;
use parquet::arrow::{AsyncArrowWriter, ParquetRecordBatchStreamBuilder};
use parquet::file::properties::WriterProperties;
use parquet::schema::types::ColumnPath;
use proptest::prelude::*;
use proptest::property_test;
use rasm_arrow::{Record, TablesError, properties, read, write};
use rstest::rstest;
use serde::Deserialize;
use tokio::runtime::{Builder, Runtime};
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::fixtures::{Failure, ItemUuid, Sample};

// --- [CONSTANTS] -----------------------------------------------------------------------

static RUNTIME: LazyLock<io::Result<Runtime>> = LazyLock::new(|| Builder::new_current_thread().build());

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, PartialEq, Deserialize)]
struct Projection {
    count: i64,
    note: Option<String>,
}

impl Record for Projection {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new("count", DataType::Int64, false), Field::new("note", DataType::Utf8, true)])) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sample_strategy() -> impl Strategy<Value = Sample> {
    (any::<[u8; 16]>(), 0_i64..2_000_000_000_000_i64, -1_000.0_f64..1_000.0_f64, prop::option::of("[a-z0-9]{0,8}"), prop::collection::vec(-100_i32..100, 0..4)).prop_map(
        |(bytes, millis, meters, label, tags)| Sample {
            id: ItemUuid::from_bytes(bytes),
            recorded_at: Timestamp::from_millisecond(millis).unwrap_or(Timestamp::UNIX_EPOCH),
            span: Length::new::<meter>(meters),
            label,
            tags,
        },
    )
}

#[test]
fn properties_enables_uuid_bloom_filters_and_preserves_caller_fpp() -> Result<(), Failure> {
    let schema = Sample::schema();
    let default_props = properties(&schema, None)?;
    assert!(default_props.bloom_filter_properties(&ColumnPath::from("id")).is_some(), "UUID column receives bloom filter");
    assert!(default_props.bloom_filter_properties(&ColumnPath::from("label")).is_none(), "non-UUID column stays without bloom filter");

    let custom = WriterProperties::builder().set_column_bloom_filter_fpp(ColumnPath::from("id"), 0.001).build();
    let preserved = properties(&schema, Some(&custom))?;
    let bloom = preserved.bloom_filter_properties(&ColumnPath::from("id")).ok_or_else(|| parquet::errors::ParquetError::General("missing bloom".to_owned()))?;
    approx::assert_abs_diff_eq!(bloom.fpp(), 0.001, epsilon = 1.0e-12);
    Ok(())
}

#[tokio::test]
async fn write_honors_explicit_bloom_configuration_in_file_metadata() -> Result<(), Failure> {
    let row = Sample { id: ItemUuid::from_bytes([91; 16]), recorded_at: Timestamp::UNIX_EPOCH, span: Length::new::<meter>(17.0), label: Some("row".to_owned()), tags: vec![] };
    let settings = WriterProperties::builder().set_column_bloom_filter_enabled(ColumnPath::from("id"), false).set_column_bloom_filter_enabled(ColumnPath::from("label"), true).build();
    let mut buffer = Vec::new();
    let metadata = write::<Sample, _, _, TablesError>(&mut buffer, stream::iter([Ok(vec![row])]), Some(&settings)).await?;
    assert_eq!(metadata.row_group(0).column(0).bloom_filter_offset(), None);
    assert!(metadata.row_group(0).column(3).bloom_filter_offset().is_some(), "caller-selected non-UUID bloom filter is written");
    Ok(())
}

#[tokio::test]
async fn write_returns_failed_input_stream_item_unchanged() -> Result<(), Failure> {
    let mut buffer = Vec::new();
    let rejected = Failure::Tables(TablesError::KeyColumn { column: "input failure".to_owned() });
    let chunks = stream::iter([Ok(Vec::<Sample>::new()), Err(rejected)]);
    let got = write::<Sample, _, _, Failure>(&mut buffer, chunks, None).await;
    assert_matches!(got, Err(Failure::Tables(TablesError::KeyColumn { column })) if column == "input failure");
    Ok(())
}

#[rstest]
#[case::empty_stream(vec![])]
#[case::empty_chunk_only(vec![vec![]])]
#[case::mixed_empty_and_non_empty(vec![vec![], vec![0], vec![], vec![1, 2]])]
#[tokio::test]
async fn parquet_write_and_read_preserves_rows_across_empty_and_multi_chunks(#[case] chunks: Vec<Vec<u8>>) -> Result<(), Failure> {
    let make_row = |seed: u8| Sample {
        id: ItemUuid::from_bytes([seed; 16]),
        recorded_at: Timestamp::from_millisecond(1_700_000_000_000 + i64::from(seed)).unwrap_or(Timestamp::UNIX_EPOCH),
        span: Length::new::<meter>(f64::from(seed) * 1.25),
        label: (seed % 2 == 0).then(|| format!("row-{seed}")),
        tags: vec![i32::from(seed), i32::from(seed) + 1],
    };
    let grouped = chunks.iter().map(|group| group.iter().copied().map(make_row).collect::<Vec<_>>()).collect::<Vec<_>>();
    let expected = grouped.iter().flatten().cloned().collect::<Vec<_>>();

    let mut buffer = Vec::new();
    let _meta = write::<Sample, _, _, TablesError>(&mut buffer, stream::iter(grouped.into_iter().map(Ok)), None).await?;

    let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(buffer))).await?;
    let loaded = read::<Sample, _>(builder)?.try_collect::<Vec<_>>().await?.into_iter().flatten().collect::<Vec<_>>();
    assert_eq!(loaded, expected);
    Ok(())
}

#[tokio::test]
async fn read_refuses_schema_mismatch_eagerly() -> Result<(), Failure> {
    let extra_schema = Arc::new(Schema::new(vec![Field::new("count", DataType::Int32, false), Field::new("extra", DataType::Utf8, false)]));
    let batch = RecordBatch::try_new(Arc::clone(&extra_schema), vec![Arc::new(Int32Array::from(vec![1, 2])), Arc::new(StringArray::from(vec!["a", "b"]))])?;
    let mut buffer = Vec::new();
    let mut writer = AsyncArrowWriter::try_new(&mut buffer, extra_schema, None)?;
    writer.write(&batch).await?;
    let _meta = writer.close().await?;

    let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(buffer))).await?;
    let outcome = read::<Sample, _>(builder).err();
    assert_matches!(outcome, Some(TablesError::Columns { columns, .. }) if matches!(
        columns.iter().map(|(field, error)| (field.name().as_str(), error)).collect::<Vec<_>>().as_slice(),
        [("id", ArrowError::SchemaError(_)), ("recorded_at", ArrowError::SchemaError(_)), ("span", ArrowError::SchemaError(_)), ("tags", ArrowError::SchemaError(_))]
    ));
    Ok(())
}

#[tokio::test]
async fn read_projects_external_parquet_and_fills_missing_nullable_column() -> Result<(), Failure> {
    let schema = Arc::new(Schema::new(vec![Field::new("discard", DataType::Utf8, false), Field::new("count", DataType::Int32, false)]));
    let batch = RecordBatch::try_new(Arc::clone(&schema), vec![Arc::new(StringArray::from(vec!["a", "b"])), Arc::new(Int32Array::from(vec![-9, 31]))])?;
    let mut bytes = Vec::new();
    let mut writer = AsyncArrowWriter::try_new(&mut bytes, schema, None)?;
    writer.write(&batch).await?;
    writer.close().await?;
    let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(bytes))).await?;
    let got = read::<Projection, _>(builder)?.try_collect::<Vec<_>>().await?.into_iter().flatten().collect::<Vec<_>>();
    assert_eq!(got, [Projection { count: -9, note: None }, Projection { count: 31, note: None }]);
    Ok(())
}

#[tokio::test]
async fn write_produces_canonical_uuid_bytes_timestamp_quantity_and_nulls_for_external_parquet_reader() -> Result<(), Failure> {
    let id = [0xF0, 0x01, 0x24, 0x97, 0x02, 0x13, 0x84, 0x35, 0x16, 0x07, 0x18, 0x29, 0x3A, 0x4B, 0x5C, 0x6D];
    let rows = vec![Sample { id: ItemUuid::from_bytes(id), recorded_at: "1970-01-01T00:00:00.123456789Z".parse()?, span: Length::new::<meter>(-3.75), label: None, tags: vec![12, -8] }];
    let mut bytes = Vec::new();
    let metadata = write::<Sample, _, _, TablesError>(&mut bytes, stream::iter([Ok(rows)]), None).await?;
    assert_eq!(metadata.file_metadata().num_rows(), 1);
    assert!(metadata.row_group(0).column(0).bloom_filter_offset().is_some(), "default write creates UUID bloom filter");
    assert_eq!(metadata.row_group(0).column(3).bloom_filter_offset(), None);
    let batches = ParquetRecordBatchReaderBuilder::try_new(Bytes::from(bytes))?.build()?.collect::<Result<Vec<_>, _>>()?;
    let batch = &batches[0];
    assert_eq!(batch.column(0).as_fixed_size_binary().iter().collect::<Vec<_>>(), [Some(id.as_slice())]);
    assert_eq!(batch.column(1).as_primitive::<TimestampNanosecondType>().iter().collect::<Vec<_>>(), [Some(123_456_789)]);
    assert_eq!(batch.column(2).as_primitive::<Float64Type>().iter().collect::<Vec<_>>(), [Some(-3.75)]);
    assert_eq!(batch.column(3).as_string::<i32>().iter().collect::<Vec<_>>(), [None]);
    assert_eq!(batch.column(4).as_list::<i32>().value(0).as_primitive::<Int32Type>().iter().collect::<Vec<_>>(), [Some(12), Some(-8)]);
    Ok(())
}

#[property_test]
fn parquet_round_trip_preserves_arbitrary_rows_and_chunkings(
    #[strategy = prop::collection::vec(sample_strategy(), 0..24)] rows: Vec<Sample>,
    #[strategy = 1_usize..=7] chunk_size: usize,
) -> Result<(), TestCaseError> {
    let chunks = rows.chunks(chunk_size).map(<[Sample]>::to_vec).collect::<Vec<_>>();
    let runtime = RUNTIME.as_ref().map_err(|error| TestCaseError::fail(error.to_string()))?;
    let loaded = runtime
        .block_on(async {
            let mut buffer = Vec::new();
            let _meta = write::<Sample, _, _, TablesError>(&mut buffer, stream::iter(chunks.into_iter().map(Ok)), None).await?;
            let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(buffer))).await?;
            let batches = read::<Sample, _>(builder)?.try_collect::<Vec<_>>().await?;
            Ok::<_, Failure>(batches.into_iter().flatten().collect::<Vec<_>>())
        })
        .map_err(|error| TestCaseError::fail(error.to_string()))?;
    prop_assert_eq!(loaded, rows);
    Ok(())
}
