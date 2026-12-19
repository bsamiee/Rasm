use core::iter;
use std::io::Cursor;
use std::sync::Arc;

use arrow::array::{Array as _, ArrayRef, DictionaryArray, Int64Array, LargeListArray, StructArray};
use arrow::datatypes::{DataType, Field, Fields, Int32Type, Int64Type, Schema, SchemaRef};
use arrow::record_batch::RecordBatch;
use bytes::Bytes;
use futures::executor::block_on;
use futures::{TryStreamExt as _, stream};
use itertools::{Either, Itertools as _, iproduct};
use newtype_uuid::{TypedUuid, TypedUuidKind, TypedUuidTag};
use parquet::arrow::ParquetRecordBatchStreamBuilder;
use parquet::arrow::arrow_reader::{ArrowReaderMetadata, ArrowReaderOptions};
use parquet::file::metadata::{PageIndexPolicy, ParquetMetaData};
use parquet::file::properties::{EnabledStatistics, WriterProperties};
use parquet::schema::types::ColumnPath;
use rand::rngs::ChaCha8Rng;
use rand::seq::index;
use rand::{RngExt as _, SeedableRng as _};
use rasm_arrow::columns::{Column as _, Key};
use rasm_arrow::storage::{Scan, lookup, read, write};
use rasm_arrow::{Record, RecordError};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, must};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_with::serde_as;
use strum::{IntoStaticStr, VariantArray};
use xxhash_rust::xxh3::Xxh3;

// --- [TYPES] ---------------------------------------------------------------------------

enum SensorKind {}

impl TypedUuidKind for SensorKind {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("sensor") } }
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

    fn hash(&self, hash: &mut Xxh3);

    fn digest<'reading>(readings: impl IntoIterator<Item = &'reading Self>) -> u64 {
        let mut hash = Xxh3::new();
        readings.into_iter().for_each(|reading| reading.hash(&mut hash));
        hash.digest()
    }

    fn columns(rows: &[SensorRow<Self>]) -> [ArrayRef; 2];
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Keys {
    Clustered,
    Scattered,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROWS: [u32; 2] = [20_000, 2_000_000];
const CHUNK: usize = 16_384;
const KEY: &str = "id";
const SEED: u64 = 7;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(PartialEq, Deserialize, Serialize)]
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

    fn hash(&self, hash: &mut Xxh3) {
        hash.update(&self.energy_wh.to_le_bytes());
        hash.update(&[u8::from(self.label.is_some())]);
        self.label.iter().for_each(|label| hash.update(label.as_bytes()));
    }

    fn columns(rows: &[SensorRow<Self>]) -> [ArrayRef; 2] {
        [Arc::new(Int64Array::from_iter_values(rows.iter().map(|row| row.reading.energy_wh))), Arc::new(rows.iter().map(|row| row.reading.label.as_deref()).collect::<DictionaryArray<Int32Type>>())]
    }
}

#[derive(PartialEq, Deserialize, Serialize)]
struct Location {
    level: i64,
    zone: Option<String>,
}

impl Location {
    fn fields(zone: DataType) -> Fields { Fields::from(vec![Field::new("level", DataType::Int64, false), Field::new("zone", zone, true)]) }
}

#[derive(PartialEq, Deserialize, Serialize)]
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
        let held = generator.random_range(0..=8);
        Self { location: Location { level: generator.random_range(-2..40), zone: zone(generator) }, samples: generator.random_iter::<u16>().take(held).map(i64::from).collect() }
    }

    fn hash(&self, hash: &mut Xxh3) {
        hash.update(&self.location.level.to_le_bytes());
        hash.update(&[u8::from(self.location.zone.is_some())]);
        self.location.zone.iter().for_each(|zone| hash.update(zone.as_bytes()));
        hash.update(&self.samples.len().to_le_bytes());
        self.samples.iter().for_each(|sample| hash.update(&sample.to_le_bytes()));
    }

    fn columns(rows: &[SensorRow<Self>]) -> [ArrayRef; 2] {
        let levels = Int64Array::from_iter_values(rows.iter().map(|row| row.reading.location.level));
        let zones = rows.iter().map(|row| row.reading.location.zone.as_deref()).collect::<DictionaryArray<Int32Type>>();
        let location = StructArray::new(Location::fields(zones.data_type().clone()), vec![Arc::new(levels), Arc::new(zones)], None);
        let samples = LargeListArray::from_iter_primitive::<Int64Type, _, _>(rows.iter().map(|row| Some(row.reading.samples.iter().copied().map(Some))));
        [Arc::new(location), Arc::new(samples)]
    }
}

#[serde_as]
#[derive(Deserialize, Serialize)]
struct SensorRow<R> {
    #[serde_as(as = "Key")]
    id: TypedUuid<SensorKind>,
    #[serde(flatten)]
    reading: R,
}

impl<R> Record for SensorRow<R>
where R: Record
{
    fn schema() -> SchemaRef { Arc::new(Schema::new(iter::once(Arc::new(TypedUuid::<SensorKind>::field(KEY))).chain(R::schema().fields().iter().cloned()).collect::<Vec<_>>())) }
}

impl<R> SensorRow<R>
where R: Reading
{
    fn generated(count: u32) -> Vec<Self> {
        let mut generator = ChaCha8Rng::seed_from_u64(SEED);
        (0..count).map(|index| Self { id: TypedUuid::from_bytes(u128::from(index).to_be_bytes()), reading: R::generated(&mut generator) }).collect()
    }

    fn digest<'row>(rows: impl IntoIterator<Item = &'row Self>) -> u64 {
        let mut hash = Xxh3::new();
        rows.into_iter().for_each(|row| {
            hash.update(row.id.as_bytes());
            row.reading.hash(&mut hash);
        });
        hash.digest()
    }
}

struct Stored {
    bytes: Bytes,
    metadata: ArrowReaderMetadata,
}

impl Stored {
    fn new<R>(rows: &[SensorRow<R>], options: ArrowReaderOptions) -> Self
    where R: Reading {
        let (buffer, written_metadata) = written(rows, &settings(), Vec::new());
        drop(must(written_metadata));
        let mut source = Cursor::new(Bytes::from(buffer));
        let metadata = must(block_on(ArrowReaderMetadata::load_async(&mut source, options)));
        Self { bytes: source.into_inner(), metadata }
    }

    fn reader(&self) -> ParquetRecordBatchStreamBuilder<Cursor<Bytes>> { ParquetRecordBatchStreamBuilder::new_with_metadata(Cursor::new(self.bytes.clone()), self.metadata.clone()) }
}

struct Probe {
    file: Stored,
    keys: Vec<TypedUuid<SensorKind>>,
    expected: u64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn zone(generator: &mut ChaCha8Rng) -> Option<String> { generator.random_ratio(19, 20).then(|| format!("zone-{:07}", generator.random_range(0..32_u32))) }

fn settings() -> WriterProperties {
    WriterProperties::builder()
        .set_max_row_group_row_count(Some(CHUNK))
        .set_data_page_row_count_limit(1_024)
        .set_statistics_enabled(EnabledStatistics::Page)
        .set_column_bloom_filter_enabled(ColumnPath::from(KEY), true)
        .set_column_bloom_filter_max_ndv(ColumnPath::from(KEY), must(u64::try_from(CHUNK)))
        .build()
}

fn written<R>(rows: &[SensorRow<R>], settings: &WriterProperties, mut buffer: Vec<u8>) -> (Vec<u8>, Result<ParquetMetaData, RecordError>)
where R: Reading {
    let metadata = block_on(write::<SensorRow<R>, _, _, RecordError>(&mut buffer, stream::iter(rows.chunks(CHUNK).map(Ok)), Some(settings)));
    (buffer, metadata)
}

fn scanned<T>(builder: ParquetRecordBatchStreamBuilder<Cursor<Bytes>>) -> Result<Vec<T>, RecordError>
where T: Record + DeserializeOwned {
    block_on(read::<T, _>(builder)?.try_concat())
}

fn writes<R>() -> impl Iterator<Item = Case>
where R: Reading {
    Case::consumed_per_call(
        ROWS,
        |count| Id::new("parquet-write", R::NESTING.into(), Size::new(u64::from(count), "rows")),
        |count| {
            let rows = SensorRow::<R>::generated(count);
            (SensorRow::digest(&rows), settings(), rows)
        },
        |_| Vec::new(),
        |(_, settings, rows), buffer| written(rows, settings, buffer),
        |(expected, _, rows), (bytes, metadata)| {
            let written = metadata.or_refuse("parquet write")?.file_metadata().num_rows();
            Refused::equal(written, i64::try_from(rows.len()).or_refuse("row count fits the footer")?, "written row count")?;
            let builder = block_on(ParquetRecordBatchStreamBuilder::new(Cursor::new(Bytes::from(bytes)))).or_refuse("written footer")?;
            let actual = SensorRow::digest(&scanned::<SensorRow<R>>(builder).or_refuse("read back")?);
            Refused::equal(actual, *expected, "read-back rows equal the generator's").map(|()| actual)
        },
    )
}

fn scans<R>() -> impl Iterator<Item = Case>
where R: Reading {
    Case::per_call(
        ROWS,
        |count| Id::new("parquet-scan", R::NESTING.into(), Size::new(u64::from(count), "rows")),
        |count| {
            let rows = SensorRow::<R>::generated(count);
            let file = Stored::new(&rows, ArrowReaderOptions::new());
            (file, rows.into_iter().map(|row| row.reading).collect::<Vec<_>>())
        },
        |(file, _)| file.reader(),
        |_, reader| scanned::<R>(reader),
        |(_, expected), readings| {
            let readings = readings.as_ref().or_refuse("parquet scan")?;
            Refused::equal(readings.len(), expected.len(), "scanned row count")?;
            Refused::unless(readings == expected, "scanned readings equal the generator's").map(|()| R::digest(readings))
        },
    )
}

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    writes::<Metered>()
        .chain(writes::<Profiled>())
        .chain(scans::<Metered>())
        .chain(scans::<Profiled>())
        .chain(Case::per_call(
            iproduct!(Keys::VARIANTS, [1_000_u32, 100_000]),
            |(&keys, count)| Id::new("parquet-lookup", keys.into(), Size::new(u64::from(count), "keys")),
            |(&distribution, count)| {
                let rows = SensorRow::<Metered>::generated(1_000_000);
                let file = Stored::new(&rows, ArrowReaderOptions::new().with_page_index_policy(PageIndexPolicy::Required));
                let count = must(usize::try_from(count));
                let positions = match distribution {
                    Keys::Clustered => {
                        let start = (rows.len() - count) / 2;
                        Either::Left(start..start + count)
                    }
                    Keys::Scattered => Either::Right(index::sample(&mut ChaCha8Rng::seed_from_u64(SEED), rows.len(), count).into_iter().sorted_unstable()),
                };
                let mut keys = Vec::with_capacity(count);
                let expected = SensorRow::digest(positions.map(|at| &rows[at]).inspect(|row| keys.push(row.id)));
                Probe { file, keys, expected }
            },
            |probe| probe.file.reader(),
            |probe, reader| block_on(async { lookup::<SensorRow<Metered>, _, _, _>(reader, Scan::default(), KEY, &probe.keys).await?.try_concat().await }),
            |probe, rows| {
                let rows = rows.as_ref().or_refuse("parquet lookup")?;
                Refused::equal(rows.len(), probe.keys.len(), "matched row count")?;
                let actual = SensorRow::digest(rows);
                Refused::equal(actual, probe.expected, "lookup returns exactly the matching rows").map(|()| actual)
            },
        ))
        .chain(decodes::<Metered>())
        .chain(decodes::<Profiled>())
}

fn decodes<R>() -> impl Iterator<Item = Case>
where R: Reading {
    Case::new(
        ROWS,
        |count| Id::new("batch-decode", R::NESTING.into(), Size::new(u64::from(count), "rows")),
        |count| {
            let rows = SensorRow::<R>::generated(count);
            let schema = R::schema();
            let batches = rows
                .chunks(CHUNK)
                .map(|chunk| {
                    let columns = schema.fields().iter().zip(R::columns(chunk)).map(|(field, array)| (field.name(), array, field.is_nullable()));
                    must(RecordBatch::try_from_iter_with_nullable(columns))
                })
                .collect::<Vec<_>>();
            (batches, rows.into_iter().map(|row| row.reading).collect::<Vec<_>>())
        },
        |(batches, _)| batches.iter().map(R::decode).collect::<Result<Vec<_>, _>>(),
        |(_, expected), decoded| {
            let batches = decoded.as_ref().or_refuse("batch decode")?;
            Refused::unless(batches.iter().flatten().eq(expected), "decoded readings equal the generator's").map(|()| R::digest(batches.iter().flatten()))
        },
    )
}
