use core::f64::consts::{FRAC_PI_2, TAU};
use core::iter;
use core::num::NonZero;

use nalgebra::{UnitQuaternion, UnitVector3, Vector3};
use uom::si::angle::{radian, revolution};
use uom::si::f64::{Angle, SolidAngle};
use uom::si::solid_angle::steradian;

use crate::direction;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Patch {
    pub direction: UnitVector3<f64>,
    pub solid_angle: SolidAngle,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn patches(subdivision: NonZero<u8>, north: UnitQuaternion<f64>) -> impl Iterator<Item = Patch> {
    let (band, zenith_row, row) = rows(subdivision);
    iter::once(Patch { direction: north * -Vector3::z_axis(), solid_angle: SolidAngle::new::<steradian>(TAU) }).chain((0..=zenith_row).flat_map(move |index| {
        let (_, count) = row(index);
        let lower = band * index as f64;
        let width = TAU / count.get() as f64;
        let solid_angle = SolidAngle::new::<steradian>(width * ((lower + band).min(FRAC_PI_2).sin() - lower.sin()));
        (0..count.get()).map(move |column| Patch {
            direction: direction(Angle::new::<radian>(width * column as f64), Angle::new::<radian>(band.mul_add(0.5, lower)), north),
            solid_angle,
        })
    }))
}

#[must_use]
pub fn bin(subdivision: NonZero<u8>, north: UnitQuaternion<f64>, direction: UnitVector3<f64>) -> usize {
    let local = north.inverse_transform_unit_vector(&direction);
    let (band, _, row) = rows(subdivision);
    if local.z >= 0.0 {
        let (first, count) = row((local.z.atan2(local.xy().norm()) / band).floor().to_int_saturating::<usize>());
        first + sector(Angle::new::<radian>(local.x.atan2(local.y)), count)
    } else {
        0
    }
}

#[must_use]
pub fn sector(azimuth: Angle, count: NonZero<usize>) -> usize {
    let sectors = count.get() as f64;
    azimuth.get::<revolution>().mul_add(sectors, 0.5).floor().rem_euclid(sectors).to_int_saturating::<usize>()
}

fn rows(subdivision: NonZero<u8>) -> (f64, usize, impl Fn(usize) -> (usize, NonZero<usize>) + Copy) {
    const TREGENZA: [NonZero<usize>; 7] = [
        NonZero::new(30).unwrap(),
        NonZero::new(30).unwrap(),
        NonZero::new(24).unwrap(),
        NonZero::new(24).unwrap(),
        NonZero::new(18).unwrap(),
        NonZero::new(12).unwrap(),
        NonZero::new(6).unwrap(),
    ];
    let split = NonZero::<usize>::from(subdivision);
    let zenith_row = TREGENZA.len() * split.get();
    (FRAC_PI_2 / (zenith_row as f64 + 0.5), zenith_row, move |row: usize| {
        let (tier, step) = (row / split, row % split);
        let count = TREGENZA.get(tier).map_or(NonZero::<usize>::MIN, |count| count.strict_mul(split));
        (TREGENZA.iter().take(tier).map(|patches| patches.get()).sum::<usize>() * split.get().pow(2) + step * count.get() + 1, count)
    })
}
