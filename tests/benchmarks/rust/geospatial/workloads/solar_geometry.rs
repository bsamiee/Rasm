use core::f64::consts::TAU;
use core::iter;
use core::num::NonZero;
use core::range::Range;
use std::collections::HashMap;

use gauss_quad::GaussLegendre;
use itertools::{Itertools as _, iproduct};
use jiff::tz::TimeZone;
use jiff::{SignedDuration, Timestamp};
use nalgebra::{Isometry3, Point3, UnitVector3, Vector3};
use ndarray::{Array1, Array2};
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::SharedShape;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_proximity::Assembly;
use rasm_site::{Elevation, Place, Position};
use rasm_solar_geometry::{Envelope, Occlusion, Refraction, Sensor, SkyMeasure, SolarError, Sun, envelope, sampled, windows};
use solar_positioning::{PreparedPositions, SolarPosition};
use strict_num::NormalizedF64;
use strum::VariantArray as _;
use typed_floats::tf64::PositiveFinite;
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length, Ratio, Time};
use uom::si::length::meter;
use uom::si::ratio::ratio;
use uom::si::time::{hour, second};

use super::joined;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
pub(super) enum Exposure {
    Open,
    UrbanBlock,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SENSORS: [u32; 2] = [100, 10_000];
const CELLS: [u16; 2] = [64, 512];
const INTERVALS: [u32; 2] = [100, 10_000];
const DIRECTIONS: u64 = 64;
const SUNS: u64 = 16;
const SPACING: f64 = 0.5;
const SLAB: f64 = 2.0;
const ROOF: f64 = 4.0;
const LOWEST: f64 = 5.0;
const SITE: f64 = 64.0;
const SETBACK: f64 = 8.0;
const LATITUDE: f64 = 40.0;
const LONGITUDE: f64 = 3.0;
const YEAR: Timestamp = Timestamp::constant(1_735_689_600, 0);
const YEAR_SECONDS: i64 = 365 * 86_400;
const NODES: NonZero<usize> = NonZero::new(2).unwrap();

// --- [MODELS] --------------------------------------------------------------------------

pub(super) struct Block {
    assembly: Assembly,
    translucent: HashMap<usize, NormalizedF64>,
    offset: PositiveFinite,
    pub(super) sensors: Vec<Sensor>,
}

impl Block {
    pub(super) fn new(exposure: Exposure, count: u32, slope: f64) -> Self {
        let side = count.isqrt() + u32::from(count.isqrt().pow(2) < count);
        let center = f64::from(side) * SPACING / 2.0;
        let slab = match exposure {
            Exposure::Open => None,
            Exposure::UrbanBlock => Some((Isometry3::translation(center, center, SLAB), SharedShape::cuboid(SLAB.mul_add(slope, center + 1.0), SLAB.mul_add(slope, center + 1.0), 0.01))),
        };
        let sensors = (0..count)
            .map(|index| Sensor {
                point: Point3::new(f64::from(index % side) * SPACING, f64::from(index / side) * SPACING, match (exposure, index % 2) {
                    (Exposure::UrbanBlock, 0) => 0.0,
                    (Exposure::Open | Exposure::UrbanBlock, _) => ROOF,
                }),
                normal: Vector3::z_axis(),
            })
            .collect();
        Self { assembly: must(Assembly::new(BvhBuildStrategy::default(), slab).map_err(joined)), translucent: HashMap::new(), offset: must(PositiveFinite::new(1.0e-6)), sensors }
    }

    pub(super) fn occlusion(&self) -> Occlusion<'_> { Occlusion { assembly: &self.assembly, translucent: &self.translucent, offset: self.offset } }

    pub(super) const fn shaded(sensor: &Sensor) -> bool { sensor.point.z < SLAB }
}

struct Lit {
    block: Block,
    directions: Vec<UnitVector3<f64>>,
}

impl Lit {
    fn new(exposure: Exposure, sensors: u32) -> Self {
        let mut rng = ChaCha8Rng::seed_from_u64(u64::from(sensors));
        Self { block: Block::new(exposure, sensors, lowest_slope()), directions: (0..DIRECTIONS).map(|_| toward(&mut rng, [10.0, 85.0])).collect() }
    }

    fn incidence(&self) -> Result<Array2<f64>, SolarError> { self.block.occlusion().incidence(&self.block.sensors, &self.directions) }

    fn check(&self, found: &Result<Array2<f64>, SolarError>) -> Result<u64, Refused> {
        let found = found.as_ref().or_refuse("incidence")?;
        Refused::unless(found.dim() == (self.block.sensors.len(), self.directions.len()), "one row per sensor and one column per direction")?;
        iter::zip(found.rows(), &self.block.sensors).try_for_each(|(row, sensor)| {
            iter::zip(row, &self.directions).try_for_each(|(&value, direction)| Refused::near(value, if Block::shaded(sensor) { 0.0 } else { direction.z }, 1.0e-12, "cosine in the open, zero under the slab"))
        })?;
        Ok(digest(found.iter().map(|value| (value * 1.0e12).round().to_le_bytes())))
    }
}

struct Sunlit {
    block: Block,
    suns: Vec<(UnitVector3<f64>, Time)>,
    total: Time,
}

impl Sunlit {
    fn new(sensors: u32) -> Self {
        let mut rng = ChaCha8Rng::seed_from_u64(u64::from(sensors));
        let suns = (0..SUNS).map(|_| (toward(&mut rng, [10.0, 85.0]), Time::new::<hour>(rng.random_range(0.25..1.0)))).collect_vec();
        Self { block: Block::new(Exposure::UrbanBlock, sensors, lowest_slope()), total: suns.iter().map(|&(_, duration)| duration).sum(), suns }
    }

    fn sun_hours(&self) -> Result<Array1<Time>, SolarError> { self.block.occlusion().sun_hours(&self.block.sensors, &self.suns) }

    fn check(&self, found: &Result<Array1<Time>, SolarError>) -> Result<u64, Refused> {
        let found = found.as_ref().or_refuse("sun hours")?;
        Refused::equal(found.len(), self.block.sensors.len(), "one duration per sensor")?;
        iter::zip(found, &self.block.sensors).try_for_each(|(duration, sensor)| {
            Refused::near(duration.get::<second>(), if Block::shaded(sensor) { 0.0 } else { self.total.get::<second>() }, 1.0e-6, "every sun hour in the open, none under the slab")
        })?;
        Ok(digest(found.iter().map(|duration| (duration.get::<second>() * 1.0e6).round().to_le_bytes())))
    }
}

struct Lot {
    cells: Array2<Point3<f64>>,
    edges: Vec<[Point3<f64>; 2]>,
    suns: Vec<UnitVector3<f64>>,
}

impl Lot {
    fn new(side: u16) -> Self {
        let pitch = SITE / f64::from(side);
        let mut rng = ChaCha8Rng::seed_from_u64(u64::from(side));
        let cells = iproduct!(0..side, 0..side).map(|(row, column)| Point3::new((f64::from(column) + 0.5) * pitch, (f64::from(row) + 0.5) * pitch, 0.0)).collect();
        let corners = [[-SETBACK, -SETBACK], [SITE + SETBACK, -SETBACK], [SITE + SETBACK, SITE + SETBACK], [-SETBACK, SITE + SETBACK]].map(|[x, y]| Point3::new(x, y, 0.0));
        Self {
            cells: must(Array2::from_shape_vec((usize::from(side), usize::from(side)), cells)),
            edges: corners.iter().circular_tuple_windows().map(|(&start, &end)| [start, end]).collect(),
            suns: (0..SUNS).map(|_| toward(&mut rng, [15.0, 60.0])).collect(),
        }
    }

    fn envelope(&self) -> Result<Array2<Option<f64>>, SolarError> { envelope(Envelope::Rights { cap: None }, &*self.cells, &self.edges, &self.suns) }

    fn limit(&self, cell: &Point3<f64>) -> f64 {
        self.suns
            .iter()
            .map(|sun| {
                let run = sun.xy().norm();
                let heading = -sun.xy() / run;
                let reach = [(heading.x, cell.x), (heading.y, cell.y)]
                    .map(|(step, at)| match step {
                        ..0.0 => (-SETBACK - at) / step,
                        0.0 => f64::INFINITY,
                        _ => (SITE + SETBACK - at) / step,
                    })
                    .into_iter()
                    .fold(f64::INFINITY, f64::min);
                reach * sun.z / run
            })
            .fold(f64::INFINITY, f64::min)
    }

    fn check(&self, found: &Result<Array2<Option<f64>>, SolarError>) -> Result<u64, Refused> {
        let found = found.as_ref().or_refuse("solar envelope")?;
        Refused::unless(found.dim() == self.cells.dim(), "one limit per cell")?;
        iter::zip(&self.cells, found).try_for_each(|(cell, &limit)| {
            let expected = self.limit(cell);
            Refused::near(limit.or_refuse("a lot edge in view of every cell")?, expected, expected.max(1.0) * 1.0e-9, "edge height from solar altitude")
        })?;
        Ok(digest(found.iter().flatten().map(|limit| (limit * 1.0e9).round().to_le_bytes())))
    }
}

struct Annual {
    sun: Sun,
    cells: Vec<Range<Timestamp>>,
    rule: GaussLegendre,
    lit: Vec<Range<Timestamp>>,
}

impl Annual {
    fn new(intervals: u32) -> Self {
        let sun = must(Sun::new(place(), Some(Refraction::Standard), Some(SignedDuration::from_secs(69))));
        let bound = |index: u32| YEAR + SignedDuration::from_secs(YEAR_SECONDS * i64::from(index) / i64::from(intervals));
        Self {
            cells: (0..intervals).map(|index| Range { start: bound(index), end: bound(index + 1) }).collect(),
            lit: must(windows(&sun, Range { start: bound(0), end: bound(intervals) }, Angle::default())),
            rule: GaussLegendre::new(NODES),
            sun,
        }
    }

    fn sampled(&self) -> Result<Vec<(usize, PreparedPositions, SolarPosition, Time)>, SolarError> { sampled(&self.sun, self.cells.iter().copied(), &self.rule) }

    fn check(&self, found: &Result<Vec<(usize, PreparedPositions, SolarPosition, Time)>, SolarError>) -> Result<u64, Refused> {
        let found = found.as_ref().or_refuse("sunlit sampling")?;
        let pairs = self.rule.as_node_weight_pairs();
        let parts = self
            .cells
            .iter()
            .enumerate()
            .flat_map(|(index, cell)| self.lit.iter().filter(move |window| window.start < cell.end && cell.start < window.end).map(move |window| (index, window.start.max(cell.start), window.end.min(cell.end))))
            .collect_vec();
        Refused::equal(found.len(), parts.len() * pairs.len(), "one sample per Gauss node of every lit part")?;
        iter::zip(found.chunks(pairs.len()), &parts).try_for_each(|(samples, &(index, start, end))| {
            let span = end.duration_since(start).as_secs_f64();
            let [constant, cubic] = iter::zip(samples, pairs).try_fold([0.0, 0.0], |[constant, cubic], ((cell, _, position, duration), &(node, _))| {
                Refused::equal(*cell, index, "sample of its own cell")?;
                Refused::unless(position.elevation_angle() > 0.0, "sample with the sun above the horizon")?;
                let share = duration.get::<second>() / span;
                Ok::<_, Refused>([constant + share, share.mul_add(node.midpoint(1.0).powi(3), cubic)])
            })?;
            Refused::near(constant, 1.0, 1.0e-12, "weights sum to the lit length")?;
            Refused::near(cubic, 0.25, 1.0e-12, "Gauss-Legendre exact on cubics")
        })?;
        Ok(digest(
            found.iter().flat_map(|(_, _, position, duration)| [position.azimuth(), position.elevation_angle(), duration.get::<second>()]).map(|value| (value * 1.0e9).round().to_le_bytes()),
        ))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let incidence = iproduct!(Exposure::VARIANTS, SENSORS).map(|(&exposure, sensors)| {
        Case::new(
            Id::new("incidence", exposure.into(), Size::new(u64::from(sensors), "sensors")),
            Throughput::Elements(u64::from(sensors) * DIRECTIONS),
            move || Lit::new(exposure, sensors),
            Lit::incidence,
            Lit::check,
        )
        .pooled()
    });
    let sky_view = SENSORS.into_iter().map(|sensors| {
        Case::new(
            Id::new("sky-view", Exposure::UrbanBlock.into(), Size::new(u64::from(sensors), "sensors")),
            Throughput::Elements(u64::from(sensors)),
            move || Block::new(Exposure::UrbanBlock, sensors, lowest_slope()),
            |block| block.occlusion().sky_view(&block.sensors, NonZero::<u8>::MIN, SkyMeasure::ViewFactor),
            viewed,
        )
        .pooled()
    });
    let sun_hours = SENSORS.into_iter().map(|sensors| {
        Case::new(
            Id::new("sun-hours", Exposure::UrbanBlock.into(), Size::new(u64::from(sensors), "sensors")),
            Throughput::Elements(u64::from(sensors) * SUNS),
            move || Sunlit::new(sensors),
            Sunlit::sun_hours,
            Sunlit::check,
        )
        .pooled()
    });
    let envelopes = CELLS.into_iter().map(|side| {
        let cells = u64::from(side).pow(2);
        Case::new(Id::new("solar-envelope", "site", Size::new(cells, "cells")), Throughput::Elements(cells), move || Lot::new(side), Lot::envelope, Lot::check).pooled()
    });
    let sampling = INTERVALS.into_iter().map(|intervals| {
        Case::new(
            Id::new("sunlit-sampling", "annual", Size::new(u64::from(intervals), "cells")),
            Throughput::Elements(u64::from(intervals)),
            move || Annual::new(intervals),
            Annual::sampled,
            Annual::check,
        )
    });
    incidence.chain(sky_view).chain(sun_hours).chain(envelopes).chain(sampling)
}

pub(super) fn place() -> Place {
    Place {
        position: must(Position::try_new(Angle::new::<degree>(LATITUDE), Angle::new::<degree>(LONGITUDE))),
        elevation: must(Elevation::try_new(Length::new::<meter>(100.0))),
        zone: TimeZone::UTC,
    }
}

fn lowest_slope() -> f64 { LOWEST.to_radians().tan().recip() }

fn toward(rng: &mut ChaCha8Rng, [low, high]: [f64; 2]) -> UnitVector3<f64> {
    let (elevation, azimuth) = (rng.random_range(low..high).to_radians(), rng.random_range(0.0..TAU));
    UnitVector3::new_normalize(Vector3::new(elevation.cos() * azimuth.sin(), elevation.cos() * azimuth.cos(), elevation.sin()))
}

fn viewed(block: &Block, found: &Result<Array1<Ratio>, SolarError>) -> Result<u64, Refused> {
    let found = found.as_ref().or_refuse("sky view")?;
    Refused::equal(found.len(), block.sensors.len(), "one view factor per sensor")?;
    iter::zip(found, &block.sensors).try_for_each(|(view, sensor)| {
        Refused::near(view.get::<ratio>(), if Block::shaded(sensor) { 0.0 } else { 1.0 }, 1.0e-12, "open sky view equals 1, none under the slab")
    })?;
    Ok(digest(found.iter().map(|view| (view.get::<ratio>() * 1.0e12).round().to_le_bytes())))
}
