use core::borrow::Borrow;
use core::iter;
use core::ops::Range;
use std::sync::Arc;

use arrow::array::{Array as _, ArrayRef, DictionaryArray, Int64Array, LargeListArray, StructArray};
use arrow::buffer::OffsetBuffer;
use arrow::datatypes::{DataType, Field, Fields, Int32Type, Schema, SchemaRef};
use arrow::record_batch::RecordBatch;
use bytes::Bytes;
use futures::executor::block_on;
use futures::future::BoxFuture;
use futures::{TryStreamExt as _, stream};
use itertools::{Either, Itertools as _, iproduct};
use newtype_uuid::{TypedUuid, TypedUuidKind, TypedUuidTag};
use parquet::arrow::ParquetRecordBatchStreamBuilder;
use parquet::arrow::arrow_reader::{ArrowReaderMetadata, ArrowReaderOptions};
use parquet::arrow::async_reader::AsyncFileReader;
use parquet::errors::ParquetError;
use parquet::file::metadata::{PageIndexPolicy, ParquetMetaData};
use parquet::file::properties::{EnabledStatistics, WriterProperties};
use parquet::file::reader::ChunkReader as _;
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

trait Reading: Record + PartialEq + Serialize + DeserializeOwned + 'static {
    fn generated(generator: &mut ChaCha8Rng) -> Self;

    fn hash(&self, hash: &mut Xxh3);

    fn readings(count: u32) -> impl ExactSizeIterator<Item = Self> {
        let mut generator = ChaCha8Rng::seed_from_u64(SEED);
        iter::repeat_with(move || Self::generated(&mut generator)).take(must(usize::try_from(count)))
    }

    fn verified<'reading>(count: u32, readings: impl Iterator<Item = &'reading Self>, fact: &'static str) -> Result<u64, Refused> {
        let mut hash = Xxh3::new();
        let equal = readings.inspect(|reading| reading.hash(&mut hash)).zip_longest(Self::readings(count)).all(|pair| pair.both().is_some_and(|(actual, expected)| actual == &expected));
        Refused::unless(equal, fact).map(|()| hash.digest())
    }

    fn columns(readings: &[Self]) -> [ArrayRef; 2];

    fn label(operation: &'static str, count: u32) -> Id {
        let regime = Self::schema().fields().iter().find(|field| field.data_type().is_nested()).map_or("flat", |_| "nested");
        Id::new(operation, regime, Size::new(u64::from(count), "rows"))
    }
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
    fn generated(generator: &mut ChaCha8Rng) -> Self { Self { energy_wh: generator.random_range(0..10_000), label: zone(generator) } }

    fn hash(&self, hash: &mut Xxh3) {
        hash.update(&self.energy_wh.to_le_bytes());
        hash.update(&[u8::from(self.label.is_some())]);
        self.label.iter().for_each(|label| hash.update(label.as_bytes()));
    }

    fn columns(readings: &[Self]) -> [ArrayRef; 2] {
        [Arc::new(Int64Array::from_iter_values(readings.iter().map(|row| row.energy_wh))), Arc::new(readings.iter().map(|row| row.label.as_deref()).collect::<DictionaryArray<Int32Type>>())]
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

    fn columns(readings: &[Self]) -> [ArrayRef; 2] {
        let levels = Int64Array::from_iter_values(readings.iter().map(|row| row.location.level));
        let zones = readings.iter().map(|row| row.location.zone.as_deref()).collect::<DictionaryArray<Int32Type>>();
        let location = StructArray::new(Location::fields(zones.data_type().clone()), vec![Arc::new(levels), Arc::new(zones)], None);
        let offsets = OffsetBuffer::from_lengths(readings.iter().map(|row| row.samples.len()));
        let mut values = Vec::with_capacity(must(usize::try_from(offsets.last())));
        values.extend(readings.iter().flat_map(|row| row.samples.iter().copied()));
        let samples = LargeListArray::new(Arc::new(Field::new_list_field(DataType::Int64, true)), offsets, Arc::new(Int64Array::from(values)), None);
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
    fn generated(count: u32) -> impl ExactSizeIterator<Item = Self> {
        (0..count).zip(R::readings(count)).map(|(index, reading)| Self { id: TypedUuid::from_bytes(u128::from(index).to_be_bytes()), reading })
    }

    fn hash(&self, hash: &mut Xxh3) {
        hash.update(self.id.as_bytes());
        self.reading.hash(hash);
    }

    fn digest<'row>(rows: impl IntoIterator<Item = &'row Self>) -> u64 {
        let mut hash = Xxh3::new();
        rows.into_iter().for_each(|row| row.hash(&mut hash));
        hash.digest()
    }
}

#[derive(Clone)]
struct Source(Bytes);

impl AsyncFileReader for Source {
    fn get_bytes(&mut self, range: Range<u64>) -> BoxFuture<'_, Result<Bytes, ParquetError>> { Box::pin(async move { self.0.get_bytes(range.start, usize::try_from(range.end - range.start)?) }) }

    fn get_metadata<'metadata>(&'metadata mut self, options: Option<&'metadata ArrowReaderOptions>) -> BoxFuture<'metadata, Result<Arc<ParquetMetaData>, ParquetError>> {
        Box::pin(async move { ArrowReaderMetadata::load(&self.0, options.cloned().unwrap_or_default()).map(|metadata| metadata.metadata().clone()) })
    }
}

struct Stored {
    source: Source,
    metadata: ArrowReaderMetadata,
}

impl Stored {
    fn new<R>(rows: impl ExactSizeIterator<Item = SensorRow<R>>, options: ArrowReaderOptions) -> Self
    where R: Reading {
        let (buffer, _) = must(written::<R>(chunks(rows), &settings(), Vec::new()));
        let bytes = Bytes::from(buffer);
        let metadata = must(ArrowReaderMetadata::load(&bytes, options));
        Self { source: Source(bytes), metadata }
    }

    fn reader(&self) -> ParquetRecordBatchStreamBuilder<Source> { ParquetRecordBatchStreamBuilder::new_with_metadata(self.source.clone(), self.metadata.clone()) }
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

fn chunks<T>(mut rows: impl ExactSizeIterator<Item = T>) -> impl Iterator<Item = Vec<T>> {
    let count = rows.len().div_ceil(CHUNK);
    iter::repeat_with(move || rows.by_ref().take(CHUNK).collect()).take(count)
}

fn written<R>(chunks: impl IntoIterator<Item: Borrow<[SensorRow<R>]>>, settings: &WriterProperties, mut buffer: Vec<u8>) -> Result<(Vec<u8>, ParquetMetaData), RecordError>
where R: Reading {
    let metadata = block_on(write::<SensorRow<R>, _, _, RecordError>(&mut buffer, stream::iter(chunks.into_iter().map(Ok)), Some(settings)))?;
    Ok((buffer, metadata))
}

fn scanned<T>(builder: ParquetRecordBatchStreamBuilder<Source>) -> Result<Vec<T>, RecordError>
where T: Record + DeserializeOwned {
    block_on(read::<T, _>(builder)?.try_concat())
}

fn writes<R>() -> impl Iterator<Item = Case>
where R: Reading {
    Case::consumed_per_call(
        ROWS,
        |count| R::label("parquet-write", count),
        |count| {
            let rows = SensorRow::<R>::generated(count).collect::<Vec<_>>();
            (SensorRow::digest(&rows), settings(), rows)
        },
        |_| Vec::new(),
        |(_, settings, rows), buffer| written::<R>(rows.chunks(CHUNK), settings, buffer),
        |(expected, _, rows), output| {
            let (bytes, metadata) = output.or_refuse("parquet write")?;
            let written = metadata.file_metadata().num_rows();
            Refused::equal(written, i64::try_from(rows.len()).or_refuse("row count fits the footer")?, "written row count")?;
            let builder = block_on(ParquetRecordBatchStreamBuilder::new(Source(bytes.into()))).or_refuse("written footer")?;
            let actual = SensorRow::digest(&scanned::<SensorRow<R>>(builder).or_refuse("read back")?);
            Refused::equal(actual, *expected, "read-back rows equal the generator's").map(|()| actual)
        },
    )
}

fn scans<R>() -> impl Iterator<Item = Case>
where R: Reading {
    Case::per_call(
        ROWS,
        |count| R::label("parquet-scan", count),
        |count| (Stored::new(SensorRow::<R>::generated(count), ArrowReaderOptions::new()), count),
        |(file, _)| file.reader(),
        |_, reader| scanned::<R>(reader),
        |(_, count), readings| R::verified(*count, readings.as_ref().or_refuse("parquet scan")?.iter(), "scanned readings equal the generator's"),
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
                let count = must(usize::try_from(count));
                let positions = match distribution {
                    Keys::Clustered => {
                        let start = (rows.len() - count) / 2;
                        Either::Left(start..start + count)
                    }
                    Keys::Scattered => Either::Right(index::sample(&mut ChaCha8Rng::seed_from_u64(SEED), rows.len(), count).into_iter().sorted_unstable()),
                };
                let mut positions = positions.peekable();
                let mut keys = Vec::with_capacity(count);
                let mut hash = Xxh3::new();
                let rows = rows
                    .enumerate()
                    .inspect(|(at, row)| {
                        positions.next_if_eq(at).into_iter().for_each(|_| {
                            keys.push(row.id);
                            row.hash(&mut hash);
                        });
                    })
                    .map(|(_, row)| row);
                let file = Stored::new(rows, ArrowReaderOptions::new().with_page_index_policy(PageIndexPolicy::Required));
                Probe { file, keys, expected: hash.digest() }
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
        |count| R::label("batch-decode", count),
        |count| {
            let schema = R::schema();
            let batches = chunks(R::readings(count))
                .map(|chunk| {
                    let columns = schema.fields().iter().zip(R::columns(&chunk)).map(|(field, array)| (field.name(), array, field.is_nullable()));
                    must(RecordBatch::try_from_iter_with_nullable(columns))
                })
                .collect::<Vec<_>>();
            (batches, count)
        },
        |(batches, _)| batches.iter().map(R::decode).collect::<Result<Vec<_>, _>>(),
        |(_, count), decoded| {
            let batches = decoded.as_ref().or_refuse("batch decode")?;
            R::verified(*count, batches.iter().flatten(), "decoded readings equal the generator's")
        },
    )
}
