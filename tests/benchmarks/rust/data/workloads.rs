use core::hint::black_box;
use core::num::TryFromIntError;
use core::ops::Range;
use std::collections::BTreeMap;
use std::io::Cursor;
use std::sync::Arc;

use arrow::array::{Int64Array, StringDictionaryBuilder};
use arrow::datatypes::{DataType, Field, Int32Type, Schema, SchemaRef};
use arrow::ipc::reader::StreamReader;
use arrow::ipc::writer::StreamWriter;
use arrow::record_batch::RecordBatch;
use bytes::Bytes;
use futures::executor::block_on;
use futures::{TryStreamExt as _, stream};
use newtype_uuid::{TypedUuid, TypedUuidKind, TypedUuidTag};
use parquet::arrow::ParquetRecordBatchStreamBuilder;
use parquet::arrow::arrow_reader::ArrowReaderOptions;
use parquet::file::metadata::PageIndexPolicy;
use parquet::file::properties::{EnabledStatistics, WriterProperties};
use parquet::schema::types::ColumnPath;
use rasm_arrow::{Column as _, Key, Record, Scan, TablesError, decode, lookup, read, write};
use rasm_bench::{BenchError, assert_digest};
use serde::{Deserialize, Serialize};
use serde_with::serde_as;
use xxhash_rust::xxh3::Xxh3;

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) type BenchResult<T> = Result<T, DataError>;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SensorKind {}

impl TypedUuidKind for SensorKind {
    fn tag() -> TypedUuidTag {
        const TAG: TypedUuidTag = TypedUuidTag::new("sensor");
        TAG
    }
}

type SensorUuid = TypedUuid<SensorKind>;

#[derive(Debug, Clone, Copy)]
pub(crate) enum Regime {
    Easy,
    Hard,
}

impl Regime {
    const fn name(self) -> &'static str {
        match self {
            Self::Easy => "easy",
            Self::Hard => "hard",
        }
    }

    const fn cardinality(self, rows: u32) -> u32 {
        match self {
            Self::Easy => 32,
            Self::Hard => rows / 2,
        }
    }

    const fn row(self, rows: u32, position: u32) -> u32 {
        match self {
            Self::Easy => position,
            Self::Hard => (position % 1000) * (rows / 1000) + position / 1000,
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub(crate) enum Workload {
    ParquetScan,
    ParquetLookup,
    IpcGroupBy,
}

impl Workload {
    #[must_use]
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::ParquetScan => "parquet-scan",
            Self::ParquetLookup => "parquet-lookup",
            Self::IpcGroupBy => "ipc-dictionary-group-by",
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CHUNK: u32 = 16_384;
pub(crate) const LOOKUP_KEYS: u32 = 256;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(crate) struct Scenario {
    pub(crate) regime: Regime,
    pub(crate) rows: u32,
    pub(crate) workload: Workload,
}

impl Scenario {
    pub(crate) fn all() -> impl Iterator<Item = Self> {
        const SCALES: [u32; 3] = [100_000, 1_000_000, 5_000_000];
        SCALES.into_iter().flat_map(|rows| {
            [Regime::Easy, Regime::Hard]
                .into_iter()
                .flat_map(move |regime| [Workload::ParquetScan, Workload::ParquetLookup, Workload::IpcGroupBy].into_iter().map(move |workload| Self { regime, rows, workload }))
        })
    }

    #[must_use]
    pub(crate) fn parameter(self) -> String { format!("{}/{}", self.regime.name(), self.rows) }

    const fn cardinality(self) -> u32 { self.regime.cardinality(self.rows) }

    fn indices(self, positions: Range<u32>) -> impl Iterator<Item = u32> { positions.map(move |position| self.regime.row(self.rows, position)) }

    fn reading(self, index: u32) -> Reading { Reading { energy_wh: energy_wh(index), label: (index % 20 != 0).then(|| label(index % self.cardinality())) } }

    fn chunk(self, start: u32) -> impl Iterator<Item = u32> { self.indices(start..self.rows.min(start + CHUNK)) }

    fn expected(self) -> BenchResult<u64> {
        Ok(match self.workload {
            Workload::ParquetScan => self.indices(0..self.rows).map(|index| self.reading(index)).fold(ReadingDigest::default(), |held, reading| held.record(&reading)).finish(),
            Workload::ParquetLookup => self
                .indices(0..self.rows)
                .filter(|&index| index < LOOKUP_KEYS)
                .map(|index| SensorRow { id: sensor_id(index), reading: self.reading(index) })
                .fold(ReadingDigest::default(), |held, row| held.identified(&row))
                .finish(),
            Workload::IpcGroupBy => {
                let absent = (0..self.rows).step_by(20).map(energy_wh).fold(Totals::default(), Totals::record);
                let cardinality = usize::try_from(self.cardinality())?;
                let groups = (0..self.cardinality()).map(|group| {
                    let total = (group..self.rows).step_by(cardinality).filter(|index| index % 20 != 0).map(energy_wh).fold(Totals::default(), Totals::record);
                    (Some(label(group)), total)
                });
                core::iter::once((None, absent)).chain(groups.filter(|(_, total)| total.rows != 0)).fold(ReadingDigest::default(), |held, (key, total)| held.group(key.as_deref(), total)).finish()
            }
        })
    }

    pub(crate) fn prepare(self) -> BenchResult<Prepared> {
        let fixture = match self.workload {
            Workload::ParquetScan | Workload::ParquetLookup => {
                let mut buffer = Vec::new();
                let settings = WriterProperties::builder()
                    .set_max_row_group_row_count(Some(usize::try_from(CHUNK)?))
                    .set_data_page_row_count_limit(1024)
                    .set_statistics_enabled(EnabledStatistics::Page)
                    .set_column_bloom_filter_enabled(ColumnPath::from("id"), true)
                    .set_column_bloom_filter_max_ndv(ColumnPath::from("id"), u64::from(CHUNK))
                    .build();
                let chunks = stream::iter(
                    (0..self.rows)
                        .step_by(usize::try_from(CHUNK)?)
                        .map(|start| Ok(self.chunk(start).map(|index| SensorRow { id: sensor_id(index), reading: self.reading(index) }).collect::<Vec<_>>())),
                );
                let metadata = block_on(write::<SensorRow, _, _, TablesError>(&mut buffer, chunks, Some(&settings)))?;
                assert_eq!(u32::try_from(metadata.file_metadata().num_rows())?, self.rows, "Parquet fixture row count");
                Bytes::from(buffer)
            }
            Workload::IpcGroupBy => ipc(self)?,
        };
        let prepared = Prepared { workload: self.workload, fixture, lookup_keys: (0..LOOKUP_KEYS).map(sensor_id).collect(), expected: self.expected()? };
        assert_digest(prepared.expected, prepared.run()?)?;
        Ok(prepared)
    }
}

#[derive(Debug, Deserialize, Serialize)]
struct Reading {
    energy_wh: i64,
    label: Option<String>,
}

impl Record for Reading {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new("energy_wh", DataType::Int64, false), Field::new("label", DataType::Utf8, true)])) }
}

#[serde_as]
#[derive(Debug, Serialize, Deserialize)]
struct SensorRow {
    #[serde_as(as = "Key")]
    id: SensorUuid,
    #[serde(flatten)]
    reading: Reading,
}

impl Record for SensorRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(core::iter::once(Arc::new(SensorUuid::field("id".to_owned()))).chain(Reading::schema().fields().iter().cloned()).collect::<Vec<_>>())) }
}

#[derive(Debug, Default, Clone, Copy)]
struct Totals {
    rows: u64,
    wh: i64,
}

impl Totals {
    const fn record(self, wh: i64) -> Self { Self { rows: self.rows + 1, wh: self.wh + wh } }
}

#[derive(Default)]
struct ReadingDigest {
    hash: Xxh3,
    rows: u64,
    wh: i64,
}

impl ReadingDigest {
    fn identified(mut self, row: &SensorRow) -> Self {
        self.hash.update(row.id.as_bytes());
        self.record(&row.reading)
    }

    fn record(self, reading: &Reading) -> Self { self.group(reading.label.as_deref(), Totals { rows: 1, wh: reading.energy_wh }) }

    fn group(mut self, label: Option<&str>, totals: Totals) -> Self {
        match label {
            Some(value) => {
                self.hash.update(&[1]);
                self.hash.update(value.as_bytes());
            }
            None => self.hash.update(&[0]),
        }
        self.hash.update(&totals.rows.to_le_bytes());
        self.hash.update(&totals.wh.to_le_bytes());
        Self { rows: self.rows + totals.rows, wh: self.wh + totals.wh, ..self }
    }

    fn finish(mut self) -> u64 {
        self.hash.update(&self.rows.to_le_bytes());
        self.hash.update(&self.wh.to_le_bytes());
        self.hash.digest()
    }
}

#[derive(Debug)]
pub(crate) struct Prepared {
    workload: Workload,
    fixture: Bytes,
    lookup_keys: Vec<SensorUuid>,
    pub(crate) expected: u64,
}

impl Prepared {
    pub(crate) fn run(&self) -> BenchResult<u64> {
        match self.workload {
            Workload::ParquetScan => block_on(async {
                let builder = ParquetRecordBatchStreamBuilder::new(Cursor::new(black_box(&self.fixture).clone())).await?;
                let digest = read::<Reading, _>(builder)?.try_fold(ReadingDigest::default(), async |held, rows| Ok(rows.iter().fold(held, ReadingDigest::record))).await?;
                Ok(digest.finish())
            }),
            Workload::ParquetLookup => block_on(async {
                let builder =
                    ParquetRecordBatchStreamBuilder::new_with_options(Cursor::new(black_box(&self.fixture).clone()), ArrowReaderOptions::new().with_page_index_policy(PageIndexPolicy::Required))
                        .await?;
                let digest = lookup::<SensorRow, _, _, _>(builder, Scan::default(), "id", black_box(&self.lookup_keys))
                    .await?
                    .try_fold(ReadingDigest::default(), async |held, rows| Ok(rows.iter().fold(held, ReadingDigest::identified)))
                    .await?;
                Ok(digest.finish())
            }),
            Workload::IpcGroupBy => group_by(black_box(&self.fixture)),
        }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum DataError {
    #[error(transparent)]
    Bench(#[from] BenchError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Arrow(#[from] arrow::error::ArrowError),
    #[error(transparent)]
    Parquet(#[from] parquet::errors::ParquetError),
    #[error(transparent)]
    Tables(#[from] TablesError),
    #[error(transparent)]
    Int(#[from] TryFromIntError),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn label(group: u32) -> String { format!("zone-{group:07}") }

fn energy_wh(index: u32) -> i64 { i64::from(index % 1000) + 500 }

fn sensor_id(index: u32) -> SensorUuid { TypedUuid::from_bytes(u128::from(index).to_be_bytes()) }

fn ipc(scenario: Scenario) -> BenchResult<Bytes> {
    let schema = Arc::new(Schema::new(vec![Field::new("energy_wh", DataType::Int64, false), Field::new("label", DataType::Dictionary(Box::new(DataType::Int32), Box::new(DataType::Utf8)), true)]));
    let mut buffer = Vec::new();
    let mut writer = StreamWriter::try_new(&mut buffer, &schema)?;
    for start in (0..scenario.rows).step_by(usize::try_from(CHUNK)?) {
        let rows = scenario.chunk(start).map(|index| scenario.reading(index)).collect::<Vec<_>>();
        let mut dictionary = StringDictionaryBuilder::<Int32Type>::new();
        for row in &rows {
            dictionary.append_option(row.label.as_deref());
        }
        let values = Int64Array::from_iter_values(rows.into_iter().map(|row| row.energy_wh));
        writer.write(&RecordBatch::try_new(Arc::clone(&schema), vec![Arc::new(values), Arc::new(dictionary.finish())])?)?;
    }
    writer.finish()?;
    drop(writer);
    Ok(Bytes::from(buffer))
}

fn group_by(bytes: &Bytes) -> BenchResult<u64> {
    let mut groups = BTreeMap::<Option<String>, Totals>::new();
    StreamReader::try_new(Cursor::new(bytes), None)?.try_for_each(|batch| -> BenchResult<()> {
        for row in decode::<Reading>(&batch?)? {
            let total = groups.entry(row.label).or_default();
            *total = total.record(row.energy_wh);
        }
        Ok(())
    })?;
    Ok(groups.into_iter().fold(ReadingDigest::default(), |held, (key, total)| held.group(key.as_deref(), total)).finish())
}
