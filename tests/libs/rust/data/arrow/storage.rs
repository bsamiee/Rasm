use core::assert_matches;
use std::io::{self, Cursor};
use std::sync::{Arc, LazyLock};

use arrow::array::{Int32Array, StringArray};
use arrow::datatypes::{DataType, Field, Schema};
use arrow::record_batch::RecordBatch;
use bytes::Bytes;
use futures::{TryStreamExt as _, stream};
use jiff::Timestamp;
use parquet::arrow::{AsyncArrowWriter, ParquetRecordBatchStreamBuilder};
use parquet::file::properties::WriterProperties;
use parquet::schema::types::ColumnPath;
use proptest::prelude::*;
use proptest::property_test;
use rasm_arrow::{Record as _, TablesError, properties, read, write};
use rstest::rstest;
use tokio::runtime::{Builder, Runtime};
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::{Failure, ItemUuid, Sample};

// --- [CONSTANTS] -----------------------------------------------------------------------

static RUNTIME: LazyLock<io::Result<Runtime>> = LazyLock::new(|| Builder::new_current_thread().build());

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
    let default_props = properties(&schema, &WriterProperties::default())?;
    assert!(default_props.bloom_filter_properties(&ColumnPath::from("id")).is_some(), "UUID column receives bloom filter");
    assert!(default_props.bloom_filter_properties(&ColumnPath::from("label")).is_none(), "non-UUID column stays without bloom filter");

    let custom = WriterProperties::builder().set_column_bloom_filter_fpp(ColumnPath::from("id"), 0.001).build();
    let preserved = properties(&schema, &custom)?;
    let bloom = preserved.bloom_filter_properties(&ColumnPath::from("id")).ok_or_else(|| parquet::errors::ParquetError::General("missing bloom".to_owned()))?;
    approx::assert_abs_diff_eq!(bloom.fpp(), 0.001, epsilon = 1e-12);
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
    let _meta = write::<Sample, _, _, TablesError>(&mut buffer, stream::iter(grouped.into_iter().map(Ok)), &WriterProperties::default()).await?;

    let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(buffer))).await?;
    let loaded = read::<Sample, _>(builder)?.try_collect::<Vec<_>>().await?.into_iter().flatten().collect::<Vec<_>>();
    assert_eq!(loaded, expected);
    Ok(())
}

#[tokio::test]
async fn read_projects_extra_columns_and_refuses_schema_mismatch_eagerly() -> Result<(), Failure> {
    let extra_schema = Arc::new(Schema::new(vec![Field::new("count", DataType::Int32, false), Field::new("extra", DataType::Utf8, false)]));
    let batch = RecordBatch::try_new(Arc::clone(&extra_schema), vec![Arc::new(Int32Array::from(vec![1, 2])), Arc::new(StringArray::from(vec!["a", "b"]))])?;
    let mut buffer = Vec::new();
    let mut writer = AsyncArrowWriter::try_new(&mut buffer, extra_schema, None)?;
    writer.write(&batch).await?;
    let _meta = writer.close().await?;

    let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(buffer))).await?;
    let outcome = read::<Sample, _>(builder).err();
    assert_matches!(outcome, Some(TablesError::Columns { columns, .. }) if columns.len().get() >= 3);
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
            let _meta = write::<Sample, _, _, TablesError>(&mut buffer, stream::iter(chunks.into_iter().map(Ok)), &WriterProperties::default()).await?;
            let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(buffer))).await?;
            let batches = read::<Sample, _>(builder)?.try_collect::<Vec<_>>().await?;
            Ok::<_, Failure>(batches.into_iter().flatten().collect::<Vec<_>>())
        })
        .map_err(|error| TestCaseError::fail(error.to_string()))?;
    prop_assert_eq!(loaded, rows);
    Ok(())
}
