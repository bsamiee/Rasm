use core::f64::consts::{FRAC_PI_2, TAU};
use core::iter;
use core::num::NonZero;

use nalgebra::{UnitQuaternion, UnitVector3, Vector3};
use uom::si::angle::{radian, revolution};
use uom::si::f64::{Angle, SolidAngle};
use uom::si::solid_angle::steradian;

use super::direction;

// --- [VALUES] --------------------------------------------------------------------------

const TREGENZA: [NonZero<usize>; 7] =
    [NonZero::new(30).unwrap(), NonZero::new(30).unwrap(), NonZero::new(24).unwrap(), NonZero::new(24).unwrap(), NonZero::new(18).unwrap(), NonZero::new(12).unwrap(), NonZero::new(6).unwrap()];

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Patch {
    pub direction: UnitVector3<f64>,
    pub solid_angle: SolidAngle,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn patches(subdivision: NonZero<u8>, north: UnitQuaternion<f64>) -> impl Iterator<Item = Patch> {
    let split = NonZero::<usize>::from(subdivision);
    let band = band_height(split);
    let cap = TAU * (1.0 - (band * (TREGENZA.len() * split.get()) as f64).sin());
    iter::once(Patch { direction: north * -Vector3::z_axis(), solid_angle: SolidAngle::new::<steradian>(TAU) })
        .chain(TREGENZA.into_iter().flat_map(move |count| iter::repeat_n(count.strict_mul(split).get(), split.get())).enumerate().flat_map(move |(row, count)| {
            let lower = band * row as f64;
            let width = TAU / count as f64;
            let solid_angle = SolidAngle::new::<steradian>(width * ((lower + band).sin() - lower.sin()));
            let altitude = Angle::new::<radian>(band.mul_add(0.5, lower));
            (0..count).map(move |column| Patch { direction: direction(Angle::new::<radian>(width * column as f64), altitude, north), solid_angle })
        }))
        .chain([Patch { direction: north * Vector3::z_axis(), solid_angle: SolidAngle::new::<steradian>(cap) }])
}

#[must_use]
pub fn bin(subdivision: NonZero<u8>, north: UnitQuaternion<f64>, direction: UnitVector3<f64>) -> usize {
    let local = north.inverse_transform_unit_vector(&direction);
    match local.z {
        0.0.. => {
            let split = NonZero::<usize>::from(subdivision);
            let row = (local.z.atan2(local.xy().norm()) / band_height(split)).floor().to_int_saturating::<usize>();
            let (tier, step) = (row / split, row % split);
            let count = TREGENZA.get(tier).map_or(NonZero::<usize>::MIN, |count| count.strict_mul(split));
            let first = TREGENZA.iter().take(tier).map(|patches| patches.get()).sum::<usize>() * split.get().pow(2) + step * count.get() + 1;
            first + sector(Angle::new::<radian>(local.x.atan2(local.y)), count)
        }
        _ => 0,
    }
}

#[must_use]
pub fn sector(azimuth: Angle, count: NonZero<usize>) -> usize {
    let sectors = count.get() as f64;
    azimuth.get::<revolution>().mul_add(sectors, 0.5).floor().rem_euclid(sectors).to_int_saturating::<usize>()
}

fn band_height(split: NonZero<usize>) -> f64 { FRAC_PI_2 / ((TREGENZA.len() * split.get()) as f64 + 0.5) }
