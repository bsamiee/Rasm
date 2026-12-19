use core::f64::consts::TAU;
use core::iter;
use core::num::NonZero;
use core::range::Range;
use std::collections::HashMap;

use criterion::Throughput;
use gauss_quad::GaussLegendre;
use itertools::{Itertools as _, iproduct};
use jiff::tz::{Offset, TimeZone};
use jiff::{SignedDuration, Timestamp, civil};
use nalgebra::{Isometry3, Point3, UnitVector3, Vector3};
use ndarray::Array2;
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::SharedShape;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_proximity::Assembly;
use rasm_site::solar::envelope::{Envelope, envelope};
use rasm_site::solar::events::{sampled, windows};
use rasm_site::solar::exposure::{Occlusion, Sensor, SkyMeasure};
use rasm_site::solar::{Refraction, Sun};
use rasm_site::{Elevation, Place, Position};
use strict_num::NormalizedF64;
use strum::VariantArray as _;
use typed_floats::tf64::PositiveFinite;
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::meter;
use uom::si::ratio::ratio;
use uom::si::time::second;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
pub(super) enum Exposure {
    Open,
    UrbanBlock,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SENSORS: [u32; 2] = [100, 10_000];
const DIRECTIONS: u64 = 64;
const SPACING: f64 = 0.5;
const SLAB: f64 = 2.0;
const SITE: f64 = 64.0;
const SETBACK: f64 = 8.0;

// --- [MODELS] --------------------------------------------------------------------------

pub(super) struct Block {
    assembly: Assembly,
    translucent: HashMap<usize, NormalizedF64>,
    offset: PositiveFinite,
    pub(super) sensors: Vec<Sensor>,
}

impl Block {
    pub(super) fn new(exposure: Exposure, count: u32, slope: f64) -> Self {
        let floor = count.isqrt();
        let side = floor + u32::from(floor.pow(2) < count);
        let center = f64::from(side) * SPACING / 2.0;
        let (levels, slab) = match exposure {
            Exposure::Open => ([2.0 * SLAB; 2], None),
            Exposure::UrbanBlock => {
                let half_width = SLAB.mul_add(slope, center + 1.0);
                ([0.0, 2.0 * SLAB], Some((Isometry3::translation(center, center, SLAB), SharedShape::cuboid(half_width, half_width, 0.01))))
            }
        };
        let sensors = iter::zip(0..count, levels.into_iter().cycle())
            .map(|(index, height)| Sensor { point: Point3::new(f64::from(index % side) * SPACING, f64::from(index / side) * SPACING, height), normal: Vector3::z_axis() })
            .collect();
        Self {
            assembly: must(Assembly::new(BvhBuildStrategy::default(), slab).map_err(Refused::joining("block assembly"))),
            translucent: HashMap::new(),
            offset: must(PositiveFinite::new(1.0e-6)),
            sensors,
        }
    }

    pub(super) fn occlusion(&self) -> Occlusion<'_> { Occlusion { assembly: &self.assembly, translucent: &self.translucent, offset: self.offset } }

    pub(super) fn received(open: f64, sensor: &Sensor) -> f64 {
        match sensor.point.z {
            ..SLAB => 0.0,
            _ => open,
        }
    }
}

struct Lit {
    block: Block,
    directions: Vec<UnitVector3<f64>>,
}

struct Lot {
    cells: Array2<Point3<f64>>,
    edges: Vec<[Point3<f64>; 2]>,
    suns: Vec<UnitVector3<f64>>,
}

struct Annual {
    cells: Vec<Range<Timestamp>>,
    lit: Vec<Range<Timestamp>>,
    rule: GaussLegendre,
    sun: Sun,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Exposure::VARIANTS, SENSORS),
        |(&exposure, sensors)| (Id::new("incidence", exposure.into(), Size::new(u64::from(sensors), "sensors")), Throughput::Elements(u64::from(sensors) * DIRECTIONS)),
        |(&exposure, sensors)| {
            let mut rng = ChaCha8Rng::seed_from_u64(u64::from(sensors));
            Lit { block: Block::new(exposure, sensors, lowest_slope()), directions: iter::repeat_with(|| toward(&mut rng, [10.0, 85.0])).take(must(usize::try_from(DIRECTIONS))).collect() }
        },
        |lit| lit.block.occlusion().incidence(&lit.block.sensors, &lit.directions),
        |lit, found| {
            let found = found.as_ref().or_refuse("incidence")?;
            Refused::unless(found.dim() == (lit.block.sensors.len(), lit.directions.len()), "one row per sensor and one column per direction")?;
            iter::zip(found, iproduct!(&lit.block.sensors, &lit.directions))
                .try_for_each(|(&value, (sensor, direction))| Refused::near(value, Block::received(direction.z, sensor), 1.0e-12, "cosine in the open, zero under the slab"))?;
            Ok(digest(found.iter().map(|value| (value * 1.0e12).round().to_le_bytes())))
        },
    )
    .map(Case::pooled)
    .chain(
        Case::new(
            SENSORS,
            |sensors| Id::new("sky-view", Exposure::UrbanBlock.into(), Size::new(u64::from(sensors), "sensors")),
            |sensors| Block::new(Exposure::UrbanBlock, sensors, lowest_slope()),
            |block| block.occlusion().sky_view(&block.sensors, NonZero::<u8>::MIN, SkyMeasure::ViewFactor),
            |block, found| {
                let found = found.as_ref().or_refuse("sky view")?;
                Refused::equal(found.len(), block.sensors.len(), "one view factor per sensor")?;
                iter::zip(found, &block.sensors)
                    .try_for_each(|(view, sensor)| Refused::near(view.get::<ratio>(), Block::received(1.0, sensor), 1.0e-12, "open sky view equals 1, none under the slab"))?;
                Ok(digest(found.iter().map(|view| (view.get::<ratio>() * 1.0e12).round().to_le_bytes())))
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            [64_u16, 512],
            |side| Id::new("solar-envelope", "site", Size::new(u64::from(side).pow(2), "cells")),
            |side| {
                let pitch = SITE / f64::from(side);
                let mut rng = ChaCha8Rng::seed_from_u64(u64::from(side));
                let centers = (0..side).map(|index| (f64::from(index) + 0.5) * pitch).collect_vec();
                let corners = [[-SETBACK, -SETBACK], [SITE + SETBACK, -SETBACK], [SITE + SETBACK, SITE + SETBACK], [-SETBACK, SITE + SETBACK]].map(|[x, y]| Point3::new(x, y, 0.0));
                Lot {
                    cells: Array2::from_shape_fn((centers.len(), centers.len()), |(row, column)| Point3::new(centers[column], centers[row], 0.0)),
                    edges: corners.iter().circular_tuple_windows().map(|(&start, &end)| [start, end]).collect(),
                    suns: iter::repeat_with(|| toward(&mut rng, [15.0, 60.0])).take(16).collect(),
                }
            },
            |lot| envelope(Envelope::Rights { cap: None }, &*lot.cells, &lot.edges, &lot.suns),
            |lot, found| {
                let found = found.as_ref().or_refuse("solar envelope")?;
                Refused::unless(found.dim() == lot.cells.dim(), "one limit per cell")?;
                let faces = lot.suns.iter().map(|sun| [-sun.x, -sun.y].map(|step| (SITE / 2.0 + (SITE / 2.0 + SETBACK).copysign(step), sun.z / step))).collect_vec();
                iter::zip(found, &lot.cells).try_for_each(|(&limit, cell)| {
                    let expected = faces.iter().flat_map(|&[(x, x_slope), (y, y_slope)]| [(x - cell.x) * x_slope, (y - cell.y) * y_slope]).fold(f64::INFINITY, f64::min);
                    Refused::near(limit.or_refuse("a lot edge in view of every cell")?, expected, expected.max(1.0) * 1.0e-9, "edge height from solar altitude")
                })?;
                Ok(digest(found.iter().flatten().map(|limit| (limit * 1.0e9).round().to_le_bytes())))
            },
        )
        .map(Case::pooled),
    )
    .chain(Case::new(
        [100_u32, 10_000],
        |intervals| Id::new("sunlit-sampling", "annual", Size::new(u64::from(intervals), "cells")),
        |intervals| {
            let sun = must(Sun::new(place(), Some(Refraction::Standard), Some(SignedDuration::from_secs(69))));
            let [start, end] = [2025, 2026].map(|year| must(Offset::UTC.to_timestamp(civil::date(year, 1, 1).at(0, 0, 0, 0))));
            let span = end.duration_since(start).as_secs();
            let bound = |index| start + SignedDuration::from_secs(span * i64::from(index) / i64::from(intervals));
            Annual {
                cells: (0..intervals).map(|index| Range { start: bound(index), end: bound(index + 1) }).collect(),
                lit: must(windows(&sun, Range { start, end }, Angle::default())),
                rule: GaussLegendre::new(const { NonZero::new(2).unwrap() }),
                sun,
            }
        },
        |annual| sampled(&annual.sun, annual.cells.iter().copied(), &annual.rule),
        |annual, found| {
            let found = found.as_ref().or_refuse("sunlit sampling")?;
            let pairs = annual.rule.as_node_weight_pairs();
            let parts = annual
                .cells
                .iter()
                .enumerate()
                .scan(annual.lit.as_slice(), |remaining, (index, cell)| {
                    let windows = *remaining;
                    *remaining = &windows[windows.iter().take_while(|window| window.end <= cell.start).count()..];
                    Some((index, cell, *remaining))
                })
                .flat_map(|(index, cell, windows)| {
                    windows.iter().take_while(|window| window.start < cell.end).map(move |window| (index, window.end.min(cell.end).duration_since(window.start.max(cell.start)).as_secs_f64()))
                });
            found.chunks(pairs.len()).zip_longest(parts).try_for_each(|part| {
                let (samples, (index, span)) = part.both().filter(|(samples, _)| samples.len() == pairs.len()).or_refuse("one sample per Gauss node of every lit part")?;
                let (shares, cubics) = iter::zip(samples, pairs).try_fold((0.0, 0.0), |(shares, cubics), ((cell, _, position, duration), &(node, _))| {
                    Refused::equal(*cell, index, "sample of its own cell")?;
                    Refused::unless(position.elevation_angle() > 0.0, "sample with the sun above the horizon")?;
                    let share = duration.get::<second>() / span;
                    Ok::<_, Refused>((shares + share, share.mul_add(node.midpoint(1.0).powi(3), cubics)))
                })?;
                Refused::near(shares, 1.0, 1.0e-12, "weights sum to the lit length")?;
                Refused::near(cubics, 0.25, 1.0e-12, "Gauss-Legendre exact on cubics")
            })?;
            Ok(digest(
                found.iter().flat_map(|(_, _, position, duration)| [position.azimuth(), position.elevation_angle(), duration.get::<second>()]).map(|value| (value * 1.0e9).round().to_le_bytes()),
            ))
        },
    ))
}

pub(super) fn place() -> Place {
    Place { position: must(Position::try_new(Angle::new::<degree>(40.0), Angle::new::<degree>(3.0))), elevation: must(Elevation::try_new(Length::new::<meter>(100.0))), zone: TimeZone::UTC }
}

fn lowest_slope() -> f64 { 5.0_f64.to_radians().tan().recip() }

fn toward(rng: &mut ChaCha8Rng, [low, high]: [f64; 2]) -> UnitVector3<f64> {
    let (elevation, azimuth) = (rng.random_range(low..high).to_radians(), rng.random_range(0.0..TAU));
    UnitVector3::new_normalize(Vector3::new(elevation.cos() * azimuth.sin(), elevation.cos() * azimuth.cos(), elevation.sin()))
}
