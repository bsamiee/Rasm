use core::assert_matches;
use std::io::Cursor;
use std::sync::Arc;

use arrow::array::{ArrayRef, FixedSizeBinaryArray, Float64Array, Int32Array, ListArray, StringArray, TimestampNanosecondArray};
use arrow::buffer::OffsetBuffer;
use arrow::datatypes::{DataType, Field, Schema, SchemaRef};
use arrow::record_batch::RecordBatch;
use bytes::Bytes;
use futures::executor::block_on;
use futures::{TryStreamExt as _, stream};
use jiff::Timestamp;
use parquet::arrow::ParquetRecordBatchStreamBuilder;
use parquet::arrow::arrow_reader::ParquetRecordBatchReaderBuilder;
use parquet::file::properties::WriterProperties;
use parquet::schema::types::ColumnPath;
use proptest::arbitrary::any;
use proptest::strategy::Strategy;
use proptest::{prop_assert_eq, property_test};
use rasm_arrow::storage::{properties, read, write};
use rasm_arrow::{Record, RecordError};
use serde::Deserialize;
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::errors::Failure;
use crate::fixtures::{ItemUuid, Sample, assert_refused, parquet_batch};

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Debug, PartialEq, Deserialize)]
struct Projection {
    count: i64,
    note: Option<String>,
}

impl Record for Projection {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new("count", DataType::Int64, false), Field::new("note", DataType::Utf8, true)])) }
}

fn sample_strategy() -> impl Strategy<Value = Result<Sample, jiff::Error>> {
    (any::<[u8; 16]>(), 0_i64..2_000_000_000_000_i64, -1_000.0_f64..1_000.0_f64, proptest::option::of("[a-z0-9]{0,8}"), proptest::collection::vec(-100_i32..100, 0..4)).prop_map(
        |(bytes, millis, meters, label, tags)| Ok(Sample { id: ItemUuid::from_bytes(bytes), recorded_at: Timestamp::from_millisecond(millis)?, span: Length::new::<meter>(meters), label, tags }),
    )
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [WRITING]

#[test]
fn properties_enables_uuid_bloom_filters_and_preserves_caller_fpp() -> Result<(), Failure> {
    let schema = Sample::schema();
    let default_props = properties(&schema, None)?;
    assert!(default_props.bloom_filter_properties(&ColumnPath::from("id")).is_some(), "UUID column receives bloom filter");
    assert!(default_props.bloom_filter_properties(&ColumnPath::from("label")).is_none(), "non-UUID column stays without bloom filter");

    let custom = WriterProperties::builder().set_column_bloom_filter_fpp(ColumnPath::from("id"), 0.001).build();
    let preserved = properties(&schema, Some(&custom))?;
    assert_matches!(preserved.bloom_filter_properties(&ColumnPath::from("id")), Some(bloom) if approx::abs_diff_eq!(bloom.fpp(), 0.001, epsilon = 1.0e-12));
    Ok(())
}

#[tokio::test]
async fn write_honors_explicit_bloom_configuration_in_file_metadata() -> Result<(), Failure> {
    let row = Sample { id: ItemUuid::from_bytes([91; 16]), recorded_at: Timestamp::UNIX_EPOCH, span: Length::new::<meter>(17.0), label: Some("row".to_owned()), tags: vec![] };
    let settings = WriterProperties::builder().set_column_bloom_filter_enabled(ColumnPath::from("id"), false).set_column_bloom_filter_enabled(ColumnPath::from("label"), true).build();
    let mut buffer = Vec::new();
    let metadata = write::<Sample, _, _, RecordError>(&mut buffer, stream::iter([Ok(vec![row])]), Some(&settings)).await?;
    assert_eq!(metadata.row_group(0).column(0).bloom_filter_offset(), None);
    assert_matches!(metadata.row_group(0).column(3).bloom_filter_offset(), Some(_), "caller-selected non-UUID bloom filter is written");
    Ok(())
}

#[tokio::test]
async fn write_produces_canonical_uuid_bytes_timestamp_quantity_and_nulls_for_external_parquet_reader() -> Result<(), Failure> {
    let id = [0xF0, 0x01, 0x24, 0x97, 0x02, 0x13, 0x84, 0x35, 0x16, 0x07, 0x18, 0x29, 0x3A, 0x4B, 0x5C, 0x6D];
    let rows = [Sample { id: ItemUuid::from_bytes(id), recorded_at: "1970-01-01T00:00:00.123456789Z".parse()?, span: Length::new::<meter>(-3.75), label: None, tags: vec![12, -8] }];

    let mut bytes = Vec::new();
    let metadata = write::<Sample, _, _, RecordError>(&mut bytes, stream::iter([Ok(&[][..]), Ok(rows.as_slice()), Ok(&[][..])]), None).await?;
    assert_eq!(metadata.file_metadata().num_rows(), 1);
    assert_matches!(metadata.row_group(0).column(0).bloom_filter_offset(), Some(_), "default write creates UUID bloom filter");
    assert_eq!(metadata.row_group(0).column(3).bloom_filter_offset(), None);

    let tags = [12, -8];
    let expected = RecordBatch::try_new(Sample::schema(), vec![
        Arc::new(FixedSizeBinaryArray::try_from_iter([id].into_iter())?),
        Arc::new(TimestampNanosecondArray::from_iter_values([123_456_789]).with_timezone("UTC")),
        Arc::new(Float64Array::from_iter_values([-3.75])),
        Arc::new(StringArray::from_iter([None::<&str>])),
        Arc::new(ListArray::try_new(Arc::new(Field::new_list_field(DataType::Int32, false)), OffsetBuffer::from_lengths([tags.len()]), Arc::new(Int32Array::from_iter_values(tags)), None)?),
    ])?;
    assert_eq!(ParquetRecordBatchReaderBuilder::try_new(Bytes::from(bytes))?.build()?.collect::<Result<Vec<_>, _>>()?, [expected]);
    Ok(())
}

#[tokio::test]
async fn write_returns_failed_input_stream_item_unchanged() -> Result<(), Failure> {
    let mut buffer = Vec::new();
    let column = "input failure";
    let rejected = Failure::Record(RecordError::KeyColumn { column: column.to_owned() });
    let chunks = stream::iter([Ok(Vec::<Sample>::new()), Err(rejected)]);
    let got = write::<Sample, _, _, Failure>(&mut buffer, chunks, None).await;
    assert_matches!(got, Err(Failure::Record(RecordError::KeyColumn { column: refused })) if refused == column);
    Ok(())
}

// --- [READING]

#[tokio::test]
async fn read_projects_external_parquet_and_fills_missing_nullable_column() -> Result<(), Failure> {
    let batch = RecordBatch::try_from_iter([("discard", Arc::new(StringArray::from(vec!["a", "b"])) as ArrayRef), ("count", Arc::new(Int32Array::from(vec![-9, 31])) as ArrayRef)])?;
    let builder = ParquetRecordBatchStreamBuilder::new(parquet_batch(&batch, None)?.0).await?;
    let got = read::<Projection, _>(builder)?.try_concat().await?;
    assert_eq!(got, [Projection { count: -9, note: None }, Projection { count: 31, note: None }]);
    Ok(())
}

#[tokio::test]
async fn read_refuses_schema_mismatch_eagerly() -> Result<(), Failure> {
    let batch = RecordBatch::try_from_iter([("count", Arc::new(Int32Array::from(vec![1, 2])) as ArrayRef), ("extra", Arc::new(StringArray::from(vec!["a", "b"])) as ArrayRef)])?;
    let builder = ParquetRecordBatchStreamBuilder::new(parquet_batch(&batch, None)?.0).await?;
    assert_refused!(read::<Sample, _>(builder).map(|_| ()), [("id", RecordError::Absent), ("recorded_at", RecordError::Absent), ("span", RecordError::Absent), ("tags", RecordError::Absent)]);
    Ok(())
}

// --- [ROUND_TRIPS]

#[property_test]
fn parquet_preserves_row_order_across_uneven_and_empty_chunks(
    #[strategy = proptest::collection::vec(proptest::collection::vec(sample_strategy(), 0..7), 0..8)] chunks: Vec<Vec<Result<Sample, jiff::Error>>>,
) -> proptest::test_runner::TestCaseResult {
    let chunks = chunks.into_iter().map(|chunk| chunk.into_iter().collect::<Result<Vec<_>, _>>()).collect::<Result<Vec<_>, _>>()?;
    let loaded = block_on(async {
        let mut buffer = Vec::new();
        write::<Sample, _, _, RecordError>(&mut buffer, stream::iter(chunks.iter().map(|chunk| Ok(chunk.as_slice()))), None).await?;
        let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(buffer))).await?;
        read::<Sample, _>(builder)?.try_concat().await.map_err(Failure::from)
    })?;
    prop_assert_eq!(loaded, chunks.into_iter().flatten().collect::<Vec<_>>());
    Ok(())
}
