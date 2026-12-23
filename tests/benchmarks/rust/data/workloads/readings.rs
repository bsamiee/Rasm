use core::iter;
use std::sync::{Arc, LazyLock};

use arrow::array::{Array as _, ArrayRef, DictionaryArray, Int64Array, LargeListArray, StructArray};
use arrow::buffer::OffsetBuffer;
use arrow::datatypes::{DataType, Field, Fields, Int32Type, Schema, SchemaRef};
use arrow::record_batch::RecordBatch;
use itertools::Itertools as _;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_arrow::Record;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, must};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use xxhash_rust::xxh3::Xxh3;

use super::{ROWS, SEED, chunks};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) trait Reading: Record + PartialEq + Serialize + DeserializeOwned + 'static {
    fn generated(generator: &mut ChaCha8Rng) -> Self;

    fn readings(count: u32) -> impl ExactSizeIterator<Item = Self> {
        let mut generator = ChaCha8Rng::seed_from_u64(SEED);
        iter::repeat_with(move || Self::generated(&mut generator)).take(must(usize::try_from(count)))
    }

    fn hash(&self, hash: &mut Xxh3);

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

#[derive(PartialEq, Deserialize, Serialize)]
pub(super) struct Metered {
    energy_wh: i64,
    label: Option<String>,
}

impl Record for Metered {
    fn schema() -> SchemaRef {
        static SCHEMA: LazyLock<SchemaRef> = LazyLock::new(|| Arc::new(Schema::new(vec![Field::new("energy_wh", DataType::Int64, false), Field::new("label", DataType::Utf8, true)])));
        Arc::clone(&SCHEMA)
    }
}

impl Reading for Metered {
    fn generated(generator: &mut ChaCha8Rng) -> Self { Self { energy_wh: generator.random_range(0..10_000), label: zone(generator) } }

    fn hash(&self, hash: &mut Xxh3) {
        hash.update(&self.energy_wh.to_le_bytes());
        hash_zone(self.label.as_deref(), hash);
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
pub(super) struct Profiled {
    location: Location,
    samples: Vec<i64>,
}

impl Record for Profiled {
    fn schema() -> SchemaRef {
        static SCHEMA: LazyLock<SchemaRef> = LazyLock::new(|| {
            Arc::new(Schema::new(vec![Field::new_struct("location", Location::fields(DataType::Utf8), false), Field::new_list("samples", Field::new_list_field(DataType::Int64, false), false)]))
        });
        Arc::clone(&SCHEMA)
    }
}

impl Reading for Profiled {
    fn generated(generator: &mut ChaCha8Rng) -> Self {
        let held = generator.random_range(0..=8);
        Self { location: Location { level: generator.random_range(-2..40), zone: zone(generator) }, samples: generator.random_iter::<u16>().take(held).map(i64::from).collect() }
    }

    fn hash(&self, hash: &mut Xxh3) {
        hash.update(&self.location.level.to_le_bytes());
        hash_zone(self.location.zone.as_deref(), hash);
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

// --- [OPERATIONS] ----------------------------------------------------------------------

fn hash_zone(zone: Option<&str>, hash: &mut Xxh3) {
    hash.update(&[u8::from(zone.is_some())]);
    zone.into_iter().for_each(|zone| hash.update(zone.as_bytes()));
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn zone(generator: &mut ChaCha8Rng) -> Option<String> { generator.random_ratio(19, 20).then(|| format!("zone-{:07}", generator.random_range(0..32_u32))) }

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases<R>() -> impl Iterator<Item = Case>
where R: Reading {
    Case::per_call(
        ROWS,
        |count| R::label("batch-decode", count),
        |count| {
            let schema = R::schema();
            let mut columns = chunks(R::readings(count)).map(|chunk| R::columns(&chunk)).peekable();
            let physical = columns.peek().map(|first| {
                let fields = schema.fields().iter().zip(first).map(|(field, array)| field.as_ref().clone().with_data_type(array.data_type().clone()));
                Arc::new(Schema::new(fields.collect::<Fields>()))
            });
            let batches = match physical {
                Some(physical) => columns.map(|arrays| must(RecordBatch::try_new(physical.clone(), Vec::from(arrays)))).collect(),
                None => Vec::new(),
            };
            (batches, count)
        },
        |_| (),
        |(batches, _), ()| batches.iter().map(R::decode).collect::<Result<Vec<_>, _>>(),
        |(_, count), decoded| {
            let batches = decoded.as_ref().or_refuse("batch decode")?;
            R::verified(*count, batches.iter().flatten(), "decoded readings equal the generator's")
        },
    )
}
