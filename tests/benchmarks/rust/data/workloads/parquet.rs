use core::borrow::Borrow;
use core::iter;
use core::ops::Range;
use std::sync::Arc;

use arrow::datatypes::{Schema, SchemaRef};
use bytes::Bytes;
use futures::executor::block_on;
use futures::future::BoxFuture;
use futures::{TryStreamExt as _, stream};
use itertools::{Either, Itertools, iproduct};
use newtype_uuid::{TypedUuid, TypedUuidKind, TypedUuidTag};
use parquet::arrow::ParquetRecordBatchStreamBuilder;
use parquet::arrow::arrow_reader::{ArrowReaderMetadata, ArrowReaderOptions};
use parquet::arrow::async_reader::AsyncFileReader;
use parquet::errors::ParquetError;
use parquet::file::metadata::{PageIndexPolicy, ParquetMetaData, ParquetMetaDataReader};
use parquet::file::properties::{EnabledStatistics, WriterProperties};
use parquet::file::reader::ChunkReader as _;
use parquet::schema::types::ColumnPath;
use rand::SeedableRng as _;
use rand::rngs::ChaCha8Rng;
use rand::seq::index;
use rasm_arrow::columns::{Column as _, Key};
use rasm_arrow::storage::{Scan, lookup, read, write};
use rasm_arrow::{Record, RecordError};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, must};
use serde::{Deserialize, Serialize};
use serde_with::serde_as;
use strum::{IntoStaticStr, VariantArray};
use xxhash_rust::xxh3::Xxh3;

use super::readings::{Metered, Profiled, Reading};
use super::{CHUNK, ROWS, SEED};

// --- [TYPES] ---------------------------------------------------------------------------

enum SensorKind {}

impl SensorKind {
    const COLUMN: &str = "id";
}

impl TypedUuidKind for SensorKind {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("sensor") } }
}

#[serde_as]
#[derive(Deserialize, Serialize)]
struct SensorRow<R> {
    #[serde_as(as = "Key")]
    id: TypedUuid<SensorKind>,
    #[serde(flatten)]
    reading: R,
}

impl<R> SensorRow<R>
where R: Reading
{
    fn generated(count: u32) -> impl ExactSizeIterator<Item = Self> { (0..count).map(u128::from).map(TypedUuid::from_u128).zip(R::readings(count)).map(|(id, reading)| Self { id, reading }) }

    fn digest<'row>(rows: impl IntoIterator<Item = &'row Self>) -> u64 {
        let mut hash = Xxh3::new();
        rows.into_iter().for_each(|row| row.hash(&mut hash));
        hash.digest()
    }

    fn hash(&self, hash: &mut Xxh3) {
        hash.update(self.id.as_bytes());
        self.reading.hash(hash);
    }
}

impl<R> Record for SensorRow<R>
where R: Record
{
    fn schema() -> SchemaRef { Arc::new(Schema::new(iter::once(Arc::new(TypedUuid::<SensorKind>::field(SensorKind::COLUMN))).chain(R::schema().fields().iter().cloned()).collect::<Vec<_>>())) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn written<R>(chunks: impl IntoIterator<Item: Borrow<[SensorRow<R>]>>, settings: &WriterProperties, mut buffer: Vec<u8>) -> Result<(Vec<u8>, ParquetMetaData), RecordError>
where R: Reading {
    let metadata = block_on(write::<SensorRow<R>, _, _, RecordError>(&mut buffer, stream::iter(chunks.into_iter().map(Ok)), Some(settings)))?;
    Ok((buffer, metadata))
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn settings() -> WriterProperties {
    WriterProperties::builder()
        .set_max_row_group_row_count(Some(CHUNK))
        .set_data_page_row_count_limit(1_024)
        .set_statistics_enabled(EnabledStatistics::Page)
        .set_column_bloom_filter_enabled(ColumnPath::from(SensorKind::COLUMN), true)
        .build()
}

#[derive(Clone)]
struct Memory(Bytes);

impl Memory {
    fn slice(&self, range: Range<u64>) -> Result<Bytes, ParquetError> { self.0.get_bytes(range.start, usize::try_from(range.end - range.start)?) }
}

impl AsyncFileReader for Memory {
    fn get_bytes(&mut self, range: Range<u64>) -> BoxFuture<'_, Result<Bytes, ParquetError>> { Box::pin(async move { self.slice(range) }) }

    fn get_byte_ranges(&mut self, ranges: Vec<Range<u64>>) -> BoxFuture<'_, Result<Vec<Bytes>, ParquetError>> { Box::pin(async move { ranges.into_iter().map(|range| self.slice(range)).collect() }) }

    fn get_metadata<'metadata>(&'metadata mut self, options: Option<&'metadata ArrowReaderOptions>) -> BoxFuture<'metadata, Result<Arc<ParquetMetaData>, ParquetError>> {
        Box::pin(async move { ParquetMetaDataReader::new().with_arrow_reader_options(options).parse_and_finish(&self.0).map(Arc::new) })
    }
}

struct Stored {
    source: Memory,
    metadata: ArrowReaderMetadata,
}

impl Stored {
    fn new<R>(rows: impl Iterator<Item = SensorRow<R>>, options: ArrowReaderOptions) -> Self
    where R: Reading {
        let (buffer, _) = must(written::<R>(rows.chunks(CHUNK).into_iter().map(Itertools::collect_vec), &settings(), Vec::new()));
        let bytes = Bytes::from(buffer);
        let metadata = must(ArrowReaderMetadata::load(&bytes, options));
        Self { source: Memory(bytes), metadata }
    }

    fn reader(&self) -> ParquetRecordBatchStreamBuilder<Memory> { ParquetRecordBatchStreamBuilder::new_with_metadata(self.source.clone(), self.metadata.clone()) }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Keys {
    Clustered,
    Scattered,
}

impl Keys {
    fn positions(self, rows: usize, count: usize) -> impl ExactSizeIterator<Item = usize> {
        match self {
            Self::Clustered => {
                let start = (rows - count) / 2;
                Either::Left(start..start + count)
            }
            Self::Scattered => Either::Right(index::sample(&mut ChaCha8Rng::seed_from_u64(SEED), rows, count).into_iter().sorted_unstable()),
        }
    }
}

struct Probe {
    file: Stored,
    keys: Vec<TypedUuid<SensorKind>>,
    expected: u64,
}

impl Probe {
    fn new(distribution: Keys, count: u32) -> Self {
        let rows = SensorRow::<Metered>::generated(1_000_000);
        let mut positions = distribution.positions(rows.len(), must(usize::try_from(count))).peekable();
        let mut keys = Vec::with_capacity(positions.len());
        let mut hash = Xxh3::new();
        let matched = rows
            .enumerate()
            .inspect(|(position, row)| {
                positions.next_if_eq(position).into_iter().for_each(|_| {
                    keys.push(row.id);
                    row.hash(&mut hash);
                });
            })
            .map(|(_, row)| row);
        let file = Stored::new(matched, ArrowReaderOptions::new().with_page_index_policy(PageIndexPolicy::Required));
        Self { file, keys, expected: hash.digest() }
    }
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    writes::<Metered>().chain(writes::<Profiled>()).chain(scans::<Metered>()).chain(scans::<Profiled>()).chain(Case::per_call(
        iproduct!(Keys::VARIANTS, [1_000_u32, 100_000]),
        |(&keys, count)| Id::new("parquet-lookup", keys.into(), Size::new(u64::from(count), "keys")),
        |(&distribution, count)| Probe::new(distribution, count),
        |probe| probe.file.reader(),
        |probe, reader| block_on(async { lookup::<SensorRow<Metered>, _, _, _>(reader, Scan::default(), SensorKind::COLUMN, &probe.keys).await?.try_collect::<Vec<_>>().await }),
        |probe, batches| {
            let batches = batches.as_ref().or_refuse("parquet lookup")?;
            Refused::equal(batches.iter().map(Vec::len).sum::<usize>(), probe.keys.len(), "matched row count")?;
            let actual = SensorRow::digest(batches.iter().flatten());
            Refused::equal(actual, probe.expected, "lookup returns exactly the matching rows").map(|()| actual)
        },
    ))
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
            let builder = block_on(ParquetRecordBatchStreamBuilder::new(Memory(bytes.into()))).or_refuse("written footer")?;
            let batches = read::<SensorRow<R>, _>(builder).or_refuse("read-back stream")?;
            let actual = block_on(batches.try_fold(Xxh3::new(), async |mut hash, batch| {
                batch.iter().for_each(|row| row.hash(&mut hash));
                Ok(hash)
            }))
            .or_refuse("read back")?
            .digest();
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
        |(file, _)| read::<R, _>(file.reader()),
        |_, reader| reader.and_then(|stream| block_on(stream.try_collect::<Vec<_>>())),
        |(_, count), readings| R::verified(*count, readings.as_ref().or_refuse("parquet scan")?.iter().flatten(), "scanned readings equal the generator's"),
    )
}
