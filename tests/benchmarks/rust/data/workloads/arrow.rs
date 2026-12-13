use core::iter;
use std::io::Cursor;
use std::sync::Arc;

use arrow::array::{ArrayRef, DictionaryArray, Int64Array, LargeListArray, StructArray};
use arrow::datatypes::{DataType, Field, Fields, Int32Type, Int64Type, Schema, SchemaRef};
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

#[derive(Clone, Copy, IntoStaticStr)]
#[strum(serialize_all = "kebab-case")]
enum Nesting {
    Flat,
    Nested,
}

trait Reading: Record + PartialEq + Serialize + DeserializeOwned + 'static {
    const NESTING: Nesting;

    fn generated(generator: &mut ChaCha8Rng) -> Self;

    fn encoded(&self) -> Vec<u8>;

    fn columns(rows: &[SensorRow<Self>]) -> [(&'static str, ArrayRef, bool); 2];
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
            Self::Clustered => ((stored - count) / 2..).take(count).collect(),
            Self::Scattered => index::sample(&mut ChaCha8Rng::seed_from_u64(SEED), stored, count).into_iter().sorted_unstable().collect(),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROWS: [u32; 2] = [20_000, 2_000_000];
const KEYS: [u32; 2] = [1_000, 100_000];
const STORED: u32 = 1_000_000;
const CHUNK: usize = 16_384;
const PAGE_ROWS: usize = 1_024;
const LABELS: u32 = 32;
const SAMPLES: usize = 8;
const KEY: &str = "id";
const SEED: u64 = 7;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
struct Metered {
    energy_wh: i64,
    label: Option<String>,
}

impl Record for Metered {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![Field::new("energy_wh", DataType::Int64, false), Field::new("label", DataType::Utf8, true)])) }
}

impl Reading for Metered {
    const NESTING: Nesting = Nesting::Flat;

    fn generated(generator: &mut ChaCha8Rng) -> Self { Self { energy_wh: generator.random_range(0..10_000), label: zone(generator) } }

    fn encoded(&self) -> Vec<u8> { [self.energy_wh.to_le_bytes().as_slice(), &tagged(self.label.as_deref())].concat() }

    fn columns(rows: &[SensorRow<Self>]) -> [(&'static str, ArrayRef, bool); 2] {
        [
            ("energy_wh", Arc::new(Int64Array::from_iter_values(rows.iter().map(|row| row.reading.energy_wh))), false),
            ("label", Arc::new(rows.iter().map(|row| row.reading.label.as_deref()).collect::<DictionaryArray<Int32Type>>()), true),
        ]
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
struct Location {
    level: i64,
    zone: Option<String>,
}

impl Location {
    fn fields(zone: DataType) -> Fields { Fields::from(vec![Field::new("level", DataType::Int64, false), Field::new("zone", zone, true)]) }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
struct Profiled {
    location: Location,
    samples: Vec<i64>,
}

impl Record for Profiled {
    fn schema() -> SchemaRef {
        Arc::new(Schema::new(vec![Field::new("location", DataType::Struct(Location::fields(DataType::Utf8)), false), Field::new_list("samples", Field::new_list_field(DataType::Int64, false), false)]))
    }
}

impl Reading for Profiled {
    const NESTING: Nesting = Nesting::Nested;

    fn generated(generator: &mut ChaCha8Rng) -> Self {
        let held = generator.random_range(0..=SAMPLES);
        Self { location: Location { level: generator.random_range(-2..40), zone: zone(generator) }, samples: generator.random_iter::<u16>().take(held).map(i64::from).collect() }
    }

    fn encoded(&self) -> Vec<u8> {
        [
            self.location.level.to_le_bytes().as_slice(),
            &tagged(self.location.zone.as_deref()),
            &self.samples.len().to_le_bytes(),
            self.samples.iter().copied().flat_map(i64::to_le_bytes).collect::<Vec<_>>().as_slice(),
        ]
        .concat()
    }

    fn columns(rows: &[SensorRow<Self>]) -> [(&'static str, ArrayRef, bool); 2] {
        let levels = Int64Array::from_iter_values(rows.iter().map(|row| row.reading.location.level));
        let zones = rows.iter().map(|row| row.reading.location.zone.as_deref()).collect::<DictionaryArray<Int32Type>>();
        let dictionary = DataType::Dictionary(Box::new(DataType::Int32), Box::new(DataType::Utf8));
        [
            ("location", Arc::new(StructArray::new(Location::fields(dictionary), vec![Arc::new(levels), Arc::new(zones)], None)), false),
            ("samples", Arc::new(LargeListArray::from_iter_primitive::<Int64Type, _, _>(rows.iter().map(|row| Some(row.reading.samples.iter().copied().map(Some))))), false),
        ]
    }
}

#[serde_as]
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
struct SensorRow<R> {
    #[serde_as(as = "Key")]
    id: TypedUuid<SensorKind>,
    #[serde(flatten)]
    reading: R,
}

impl<R> Record for SensorRow<R>
where R: Record
{
    fn schema() -> SchemaRef { Arc::new(Schema::new(iter::once(Arc::new(TypedUuid::<SensorKind>::field(KEY.to_owned()))).chain(R::schema().fields().iter().cloned()).collect::<Vec<_>>())) }
}

impl<R> SensorRow<R>
where R: Reading
{
    fn generated(count: u32) -> Vec<Self> {
        let mut generator = ChaCha8Rng::seed_from_u64(SEED);
        (0..count).map(|index| Self { id: TypedUuid::from_bytes(u128::from(index).to_be_bytes()), reading: R::generated(&mut generator) }).collect()
    }

    fn encoded(&self) -> Vec<u8> { [self.id.as_bytes().as_slice(), &self.reading.encoded()].concat() }
}

struct Table<R> {
    expected: u64,
    settings: WriterProperties,
    rows: Vec<SensorRow<R>>,
}

impl<R> Table<R>
where R: Reading
{
    fn new(count: u32) -> Self {
        let rows = SensorRow::generated(count);
        Self { expected: digest(rows.iter().map(SensorRow::encoded)), settings: settings(), rows }
    }

    fn written(&self) -> (Vec<u8>, Result<ParquetMetaData, TablesError>) {
        let mut buffer = Vec::new();
        let metadata = block_on(write::<SensorRow<R>, _, _, TablesError>(&mut buffer, stream::iter(self.rows.chunks(CHUNK).map(Ok)), Some(&self.settings)));
        (buffer, metadata)
    }

    fn read_back(&self, (bytes, metadata): &(Vec<u8>, Result<ParquetMetaData, TablesError>)) -> Result<u64, Refused> {
        let written = metadata.as_ref().or_refuse("parquet write")?.file_metadata().num_rows();
        Refused::equal(written, i64::try_from(self.rows.len()).or_refuse("row count fits the footer")?, "written row count")?;
        let builder = block_on(ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(bytes.clone())))).or_refuse("written footer")?;
        let actual = digest(scanned::<SensorRow<R>>(builder).or_refuse("read back")?.iter().map(SensorRow::encoded));
        Refused::equal(actual, self.expected, "read-back rows equal the generator's").map(|()| actual)
    }

    fn case(count: u32) -> Case {
        let (size, throughput) = extent(count);
        Case::new(Id::new("parquet-write", R::NESTING.into(), size), throughput, move || Self::new(count), Self::written, Self::read_back).concurrent()
    }
}

struct Stored<R> {
    metadata: ArrowReaderMetadata,
    bytes: Bytes,
    readings: Vec<R>,
}

impl<R> Stored<R>
where R: Reading
{
    fn new(count: u32) -> Self {
        let rows = SensorRow::<R>::generated(count);
        let bytes = stored(&rows);
        Self { metadata: opened(&bytes, ArrowReaderOptions::new()), bytes, readings: rows.into_iter().map(|row| row.reading).collect() }
    }

    fn scan(&self) -> Result<Vec<R>, TablesError> { scanned(reader(&self.bytes, &self.metadata)) }

    fn generated(&self, readings: &Result<Vec<R>, TablesError>) -> Result<u64, Refused> {
        let readings = readings.as_ref().or_refuse("parquet scan")?;
        Refused::equal(readings.len(), self.readings.len(), "scanned row count")?;
        Refused::unless(*readings == self.readings, "scanned readings equal the generator's").map(|()| digest(readings.iter().map(R::encoded)))
    }

    fn case(count: u32) -> Case {
        let (size, throughput) = extent(count);
        Case::new(Id::new("parquet-scan", R::NESTING.into(), size), throughput, move || Self::new(count), Self::scan, Self::generated)
    }
}

struct Probe {
    metadata: ArrowReaderMetadata,
    keys: Vec<TypedUuid<SensorKind>>,
    expected: u64,
    bytes: Bytes,
}

impl Probe {
    fn new(keys: Keys, count: u32) -> Self {
        let rows = SensorRow::<Metered>::generated(STORED);
        let bytes = stored(&rows);
        let chosen = keys.selected(count).into_iter().filter_map(|index| rows.get(index)).collect::<Vec<_>>();
        Self {
            metadata: opened(&bytes, ArrowReaderOptions::new().with_page_index_policy(PageIndexPolicy::Required)),
            keys: chosen.iter().map(|row| row.id).collect(),
            expected: digest(chosen.iter().copied().map(SensorRow::encoded)),
            bytes,
        }
    }

    fn matched(&self) -> Result<Vec<SensorRow<Metered>>, TablesError> {
        block_on(async { lookup::<SensorRow<Metered>, _, _, _>(reader(&self.bytes, &self.metadata), Scan::default(), KEY, &self.keys).await?.try_concat().await })
    }

    fn exact(&self, rows: &Result<Vec<SensorRow<Metered>>, TablesError>) -> Result<u64, Refused> {
        let rows = rows.as_ref().or_refuse("parquet lookup")?;
        Refused::equal(rows.len(), self.keys.len(), "matched row count")?;
        let actual = digest(rows.iter().map(SensorRow::encoded));
        Refused::equal(actual, self.expected, "lookup returns exactly the matching rows").map(|()| actual)
    }
}

struct Arrival<R> {
    batches: Vec<RecordBatch>,
    readings: Vec<R>,
}

impl<R> Arrival<R>
where R: Reading
{
    fn new(count: u32) -> Self {
        let rows = SensorRow::<R>::generated(count);
        Self { batches: rows.chunks(CHUNK).map(|chunk| must(RecordBatch::try_from_iter_with_nullable(R::columns(chunk)))).collect(), readings: rows.into_iter().map(|row| row.reading).collect() }
    }

    fn decoded(&self) -> Result<Vec<Vec<R>>, TablesError> { Iterator::try_collect(&mut self.batches.iter().map(decode::<R>)) }

    fn generated(&self, decoded: &Result<Vec<Vec<R>>, TablesError>) -> Result<u64, Refused> {
        let batches = decoded.as_ref().or_refuse("batch decode")?;
        Refused::unless(batches.iter().flatten().eq(&self.readings), "decoded readings equal the generator's").map(|()| digest(batches.iter().flatten().map(R::encoded)))
    }

    fn case(count: u32) -> Case {
        let (size, throughput) = extent(count);
        Case::new(Id::new("batch-decode", R::NESTING.into(), size), throughput, move || Self::new(count), Self::decoded, Self::generated)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn extent(rows: u32) -> (Size, Throughput) { (Size::new(u64::from(rows), "rows"), Throughput::Elements(u64::from(rows))) }

fn zone(generator: &mut ChaCha8Rng) -> Option<String> { generator.random_ratio(19, 20).then(|| format!("zone-{:07}", generator.random_range(0..LABELS))) }

fn tagged(text: Option<&str>) -> Vec<u8> { [[u8::from(text.is_some())].as_slice(), text.unwrap_or_default().as_bytes()].concat() }

fn settings() -> WriterProperties {
    WriterProperties::builder()
        .set_max_row_group_row_count(Some(CHUNK))
        .set_data_page_row_count_limit(PAGE_ROWS)
        .set_statistics_enabled(EnabledStatistics::Page)
        .set_column_bloom_filter_enabled(ColumnPath::from(KEY), true)
        .set_column_bloom_filter_max_ndv(ColumnPath::from(KEY), must(u64::try_from(CHUNK)))
        .build()
}

fn stored<R>(rows: &[SensorRow<R>]) -> Bytes
where R: Reading {
    let mut buffer = Vec::new();
    drop(must(block_on(write::<SensorRow<R>, _, _, TablesError>(&mut buffer, stream::iter(rows.chunks(CHUNK).map(Ok)), Some(&settings())))));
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
    let crossed = |shapes: [fn(u32) -> Case; 2]| iproduct!(shapes, ROWS).map(|(case, count)| case(count));
    crossed([Table::<Metered>::case, Table::<Profiled>::case])
        .chain(crossed([Stored::<Metered>::case, Stored::<Profiled>::case]))
        .chain(iproduct!(Keys::VARIANTS, KEYS).map(|(&keys, count)| {
            Case::new(
                Id::new("parquet-lookup", keys.into(), Size::new(u64::from(count), "keys")),
                Throughput::Elements(u64::from(count)),
                move || Probe::new(keys, count),
                Probe::matched,
                Probe::exact,
            )
            .concurrent()
        }))
        .chain(crossed([Arrival::<Metered>::case, Arrival::<Profiled>::case]))
}
