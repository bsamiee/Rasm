use std::io::Cursor;
use std::sync::Arc;

use arrow::array::{ArrayRef, DictionaryArray, Int64Array};
use arrow::datatypes::{DataType, Field, Int32Type, Schema, SchemaRef};
use arrow::record_batch::RecordBatch;
use bytes::Bytes;
use futures::executor::block_on;
use futures::{TryStreamExt as _, stream};
use itertools::{Itertools as _, iproduct};
use newtype_uuid::{TypedUuid, TypedUuidKind, TypedUuidTag};
use parquet::arrow::ParquetRecordBatchStreamBuilder;
use parquet::arrow::arrow_reader::{ArrowReaderMetadata, ArrowReaderOptions};
use parquet::file::metadata::{PageIndexPolicy, ParquetMetaData};
use parquet::file::properties::{EnabledStatistics, WriterProperties};
use parquet::schema::types::ColumnPath;
use rand::rngs::ChaCha8Rng;
use rand::seq::index;
use rand::{RngExt as _, SeedableRng as _};
use rasm_arrow::{Column as _, Key, Record, Scan, TablesError, decode, lookup, read, write};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_with::serde_as;
use strum::{IntoStaticStr, VariantArray};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SensorKind {}

impl TypedUuidKind for SensorKind {
    fn tag() -> TypedUuidTag {
        const TAG: TypedUuidTag = TypedUuidTag::new("sensor");
        TAG
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Cardinality {
    LowCardinality,
    HighCardinality,
}

impl Cardinality {
    const fn groups(self, rows: u32) -> u32 {
        match self {
            Self::LowCardinality => LABELS,
            Self::HighCardinality => rows / 2,
        }
    }

    fn rows(self, count: u32) -> Vec<SensorRow> {
        let groups = self.groups(count);
        let mut generator = ChaCha8Rng::seed_from_u64(SEED);
        (0..count)
            .map(|index| SensorRow {
                id: TypedUuid::from_bytes(u128::from(index).to_be_bytes()),
                reading: Reading { energy_wh: generator.random_range(0..10_000), label: generator.random_ratio(19, 20).then(|| format!("zone-{:07}", generator.random_range(0..groups))) },
            })
            .collect()
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Keys {
    Clustered,
    Scattered,
}

impl Keys {
    fn selected(self, count: u32) -> Vec<usize> {
        let [stored, count] = [STORED, count].map(|rows| must(usize::try_from(rows)));
        match self {
            Self::Clustered => ((stored - count) / 2..(stored + count) / 2).collect(),
            Self::Scattered => index::sample(&mut ChaCha8Rng::seed_from_u64(SEED), stored, count).into_iter().sorted_unstable().collect(),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROWS: [u32; 2] = [100_000, 5_000_000];
const KEYS: [u32; 2] = [1_000, 100_000];
const STORED: u32 = 1_000_000;
const CHUNK: usize = 16_384;
const PAGE_ROWS: usize = 1_024;
const LABELS: u32 = 32;
const KEY: &str = "id";
const SEED: u64 = 7;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
struct Reading {
    energy_wh: i64,
    label: Option<String>,
}

impl Record for Reading {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new("energy_wh", DataType::Int64, false), Field::new("label", DataType::Utf8, true)])) }
}

impl Reading {
    fn encoded(&self) -> Vec<u8> { [self.energy_wh.to_le_bytes().as_slice(), &[u8::from(self.label.is_some())], self.label.as_deref().unwrap_or_default().as_bytes()].concat() }
}

#[serde_as]
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
struct SensorRow {
    #[serde_as(as = "Key")]
    id: TypedUuid<SensorKind>,
    #[serde(flatten)]
    reading: Reading,
}

impl Record for SensorRow {
    fn schema() -> SchemaRef { Arc::new(Schema::new(core::iter::once(Arc::new(TypedUuid::<SensorKind>::field(KEY.to_owned()))).chain(Reading::schema().fields().iter().cloned()).collect::<Vec<_>>())) }
}

impl SensorRow {
    fn encoded(&self) -> Vec<u8> { [self.id.as_bytes().as_slice(), &self.reading.encoded()].concat() }
}

struct Table {
    rows: Vec<SensorRow>,
    settings: WriterProperties,
    expected: u64,
}

impl Table {
    fn new(cardinality: Cardinality, count: u32) -> Self {
        let rows = cardinality.rows(count);
        Self { expected: digest(rows.iter().map(SensorRow::encoded)), settings: settings(), rows }
    }

    fn written(&self) -> (Vec<u8>, Result<ParquetMetaData, TablesError>) {
        let mut buffer = Vec::new();
        let metadata = block_on(write::<SensorRow, _, _, TablesError>(&mut buffer, stream::iter(self.rows.chunks(CHUNK).map(Ok)), Some(&self.settings)));
        (buffer, metadata)
    }

    fn read_back(&self, (bytes, metadata): &(Vec<u8>, Result<ParquetMetaData, TablesError>)) -> Result<u64, Refused> {
        let written = metadata.as_ref().or_refuse("parquet write")?.file_metadata().num_rows();
        Refused::equal(written, i64::try_from(self.rows.len()).or_refuse("row count fits the footer")?, "written row count")?;
        let builder = block_on(ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(bytes.clone())))).or_refuse("written footer")?;
        let actual = digest(scanned::<SensorRow>(builder).or_refuse("read back")?.iter().map(SensorRow::encoded));
        Refused::equal(actual, self.expected, "read-back rows equal the generator's").map(|()| actual)
    }
}

struct Stored {
    bytes: Bytes,
    metadata: ArrowReaderMetadata,
    rows: usize,
    expected: u64,
}

impl Stored {
    fn new(cardinality: Cardinality, count: u32) -> Self {
        let rows = cardinality.rows(count);
        let bytes = stored(&rows);
        Self { metadata: opened(&bytes, ArrowReaderOptions::new()), rows: rows.len(), expected: digest(rows.iter().map(|row| row.reading.encoded())), bytes }
    }

    fn scan(&self) -> Result<Vec<Reading>, TablesError> { scanned(reader(&self.bytes, &self.metadata)) }

    fn generated(&self, readings: &Result<Vec<Reading>, TablesError>) -> Result<u64, Refused> {
        let readings = readings.as_ref().or_refuse("parquet scan")?;
        Refused::equal(readings.len(), self.rows, "scanned row count")?;
        let actual = digest(readings.iter().map(Reading::encoded));
        Refused::equal(actual, self.expected, "scanned readings equal the generator's").map(|()| actual)
    }
}

struct Probe {
    bytes: Bytes,
    metadata: ArrowReaderMetadata,
    keys: Vec<TypedUuid<SensorKind>>,
    expected: u64,
}

impl Probe {
    fn new(keys: Keys, count: u32) -> Self {
        let rows = Cardinality::LowCardinality.rows(STORED);
        let bytes = stored(&rows);
        let chosen = keys.selected(count).into_iter().filter_map(|index| rows.get(index)).collect::<Vec<_>>();
        Self {
            metadata: opened(&bytes, ArrowReaderOptions::new().with_page_index_policy(PageIndexPolicy::Required)),
            keys: chosen.iter().map(|row| row.id).collect(),
            expected: digest(chosen.iter().copied().map(SensorRow::encoded)),
            bytes,
        }
    }

    fn matched(&self) -> Result<Vec<SensorRow>, TablesError> {
        block_on(async { lookup::<SensorRow, _, _, _>(reader(&self.bytes, &self.metadata), Scan::default(), KEY, &self.keys).await?.try_concat().await })
    }

    fn exact(&self, rows: &Result<Vec<SensorRow>, TablesError>) -> Result<u64, Refused> {
        let rows = rows.as_ref().or_refuse("parquet lookup")?;
        Refused::equal(rows.len(), self.keys.len(), "matched row count")?;
        let actual = digest(rows.iter().map(SensorRow::encoded));
        Refused::equal(actual, self.expected, "lookup returns exactly the matching rows").map(|()| actual)
    }
}

struct Batches {
    batches: Vec<RecordBatch>,
    rows: usize,
    expected: u64,
}

impl Batches {
    fn new(cardinality: Cardinality, count: u32) -> Self {
        let rows = cardinality.rows(count);
        let schema = Arc::new(Schema::new(vec![
            Field::new("energy_wh", DataType::Int64, false),
            Field::new("label", DataType::Dictionary(Box::new(DataType::Int32), Box::new(DataType::Utf8)), true),
        ]));
        Self {
            batches: rows
                .chunks(CHUNK)
                .map(|chunk| {
                    let energy = Int64Array::from_iter_values(chunk.iter().map(|row| row.reading.energy_wh));
                    let labels = chunk.iter().map(|row| row.reading.label.as_deref()).collect::<DictionaryArray<Int32Type>>();
                    must(RecordBatch::try_new(Arc::clone(&schema), vec![Arc::new(energy) as ArrayRef, Arc::new(labels)]))
                })
                .collect(),
            rows: rows.len(),
            expected: digest(rows.iter().map(|row| row.reading.encoded())),
        }
    }

    fn decoded(&self) -> Result<Vec<Vec<Reading>>, TablesError> { self.batches.iter().map(decode::<Reading>).try_collect() }

    fn generated(&self, decoded: &Result<Vec<Vec<Reading>>, TablesError>) -> Result<u64, Refused> {
        let readings = decoded.as_ref().or_refuse("batch decode")?.iter().flatten().collect::<Vec<_>>();
        Refused::equal(readings.len(), self.rows, "decoded row count")?;
        let actual = digest(readings.into_iter().map(Reading::encoded));
        Refused::equal(actual, self.expected, "decoded readings equal the generator's").map(|()| actual)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn settings() -> WriterProperties {
    WriterProperties::builder()
        .set_max_row_group_row_count(Some(CHUNK))
        .set_data_page_row_count_limit(PAGE_ROWS)
        .set_statistics_enabled(EnabledStatistics::Page)
        .set_column_bloom_filter_enabled(ColumnPath::from(KEY), true)
        .set_column_bloom_filter_max_ndv(ColumnPath::from(KEY), must(u64::try_from(CHUNK)))
        .build()
}

fn stored(rows: &[SensorRow]) -> Bytes {
    let mut buffer = Vec::new();
    _ = must(block_on(write::<SensorRow, _, _, TablesError>(&mut buffer, stream::iter(rows.chunks(CHUNK).map(Ok)), Some(&settings()))));
    Bytes::from(buffer)
}

fn opened(bytes: &Bytes, options: ArrowReaderOptions) -> ArrowReaderMetadata { must(block_on(ArrowReaderMetadata::load_async(&mut Cursor::new(bytes.clone()), options))) }

fn reader(bytes: &Bytes, metadata: &ArrowReaderMetadata) -> ParquetRecordBatchStreamBuilder<Cursor<Bytes>> {
    ParquetRecordBatchStreamBuilder::new_with_metadata(Cursor::new(bytes.clone()), metadata.clone())
}

fn scanned<T>(builder: ParquetRecordBatchStreamBuilder<Cursor<Bytes>>) -> Result<Vec<T>, TablesError>
where T: Record + DeserializeOwned {
    block_on(read::<T, _>(builder)?.try_concat())
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let rows = |count: u32| (Size::new(u64::from(count), "rows"), Throughput::Elements(u64::from(count)));
    iproduct!(Cardinality::VARIANTS, ROWS)
        .map(move |(&cardinality, count)| {
            let (size, throughput) = rows(count);
            Case::new(Id::new("parquet-write", cardinality.into(), size), throughput, move || Table::new(cardinality, count), Table::written, Table::read_back)
        })
        .chain(iproduct!(Cardinality::VARIANTS, ROWS).map(move |(&cardinality, count)| {
            let (size, throughput) = rows(count);
            Case::new(Id::new("parquet-scan", cardinality.into(), size), throughput, move || Stored::new(cardinality, count), Stored::scan, Stored::generated)
        }))
        .chain(iproduct!(Keys::VARIANTS, KEYS).map(|(&keys, count)| {
            Case::new(Id::new("parquet-lookup", keys.into(), Size::new(u64::from(count), "keys")), Throughput::Elements(u64::from(count)), move || Probe::new(keys, count), Probe::matched, Probe::exact)
        }))
        .chain(iproduct!(Cardinality::VARIANTS, ROWS).map(move |(&cardinality, count)| {
            let (size, throughput) = rows(count);
            Case::new(Id::new("batch-decode", cardinality.into(), size), throughput, move || Batches::new(cardinality, count), Batches::decoded, Batches::generated)
        }))
}
