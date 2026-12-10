use core::hash::Hasher as _;

use geo_types::{MultiPoint, Point};
use nalgebra::Point3;
use rasm_bench::Xxh3;
use rasm_site::{Anchor, Context, Crs, Frame, North, Position, Scale, Toward, Transformation};
use uom::si::angle::degree;
use uom::si::f64::Angle;

use super::{Failure, Regime};

// --- [MODELS] ---------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Projection {
    points: MultiPoint<f64>,
    forward: Transformation,
    inverse: Transformation,
}

impl Projection {
    pub(crate) fn new(regime: Regime, count: u32) -> Result<Self, Failure> {
        let origin = Position::try_new(Angle::new::<degree>(0.0), Angle::new::<degree>(3.0))?;
        let crs = Crs::universal(origin);
        let (longitude_span, latitude_span) = match regime {
            Regime::Easy => (0.2_f64, 0.2),
            Regime::Hard => (5.9, 83.0),
        };
        let points = MultiPoint(
            core::iter::once(Point::new(3.0, 0.0))
                .chain(core::iter::once(Point::new(3.0 + 1.0e-6, 0.0)))
                .chain(core::iter::once(Point::new(3.0, 1.0e-6)))
                .chain((3..count).map(|index| {
                    let x = f64::from(index.wrapping_mul(265_443) % count) / f64::from(count);
                    let y = f64::from(index.wrapping_mul(79_619) % count) / f64::from(count);
                    Point::new(longitude_span.mul_add(x - 0.5, 3.0), latitude_span * y)
                }))
                .take(usize::try_from(count)?)
                .collect(),
        );
        Ok(Self { points, forward: Transformation::new(Crs::WGS84, crs.clone(), Context::default())?, inverse: Transformation::new(crs, Crs::WGS84, Context::default())? })
    }

    pub(crate) fn evaluate(&self) -> Result<(MultiPoint<f64>, MultiPoint<f64>), Failure> {
        let projected = self.forward.apply(self.points.clone())?;
        let returned = self.inverse.apply(projected.clone())?;
        Ok((projected, returned))
    }

    pub(crate) fn verify(&self, projected: &MultiPoint<f64>, returned: &MultiPoint<f64>) -> Result<u64, Failure> {
        let [origin, east, north, ..] = projected.0.as_slice() else {
            return Err(Failure::Oracle("UTM control points"));
        };
        let equatorial_radius = 6_378_137.0;
        let flattening = 298.257_223_563_f64.recip();
        let meridional_radius = equatorial_radius * (1.0 - flattening).powi(2);
        let arc = 1.0e-6_f64.to_radians() * 0.9996;
        (projected.0.len() == self.points.0.len()
            && returned.0.len() == self.points.0.len()
            && (origin.x() - 500_000.0).abs() < 1.0e-6
            && origin.y().abs() < 1.0e-6
            && (east.x() - f64::mul_add(equatorial_radius, arc, 500_000.0)).abs() < 1.0e-6
            && east.y().abs() < 1.0e-6
            && (north.x() - 500_000.0).abs() < 1.0e-6
            && meridional_radius.mul_add(-arc, north.y()).abs() < 1.0e-6)
            .then_some(())
            .ok_or(Failure::Oracle("UTM false easting, equatorial differential scale and axes"))?;
        let mut hasher = Xxh3::new();
        for ((input, grid), found) in self.points.0.iter().zip(&projected.0).zip(&returned.0) {
            let residual = (found.x() - input.x()).to_radians().hypot((found.y() - input.y()).to_radians()) * 6_400_000.0;
            (residual < 1.0e-6
                && (160_000.0..=840_000.0).contains(&grid.x())
                && (0.0..=9_400_000.0).contains(&grid.y())
                && ((input.x() - 3.0).abs() < 1.0e-10 || (input.x() < 3.0) == (grid.x() < 500_000.0)))
                .then_some(())
                .ok_or(Failure::Oracle("WGS84–UTM–WGS84 round-trip error and east/north axes"))?;
            for value in [grid.x(), grid.y()] {
                hasher.write(&(value * 1.0e3).round().to_le_bytes());
            }
        }
        Ok(hasher.finish())
    }
}

#[derive(Debug)]
pub(crate) struct FrameBatch {
    points: Vec<Point3<f64>>,
    frame: Frame,
    rotation: f64,
}

impl FrameBatch {
    pub(crate) fn new(regime: Regime, count: u32) -> Result<Self, Failure> {
        let turn = match regime {
            Regime::Easy => 0.0,
            Regime::Hard => 31.5,
        };
        let position = Position::try_new(Angle::new::<degree>(0.0), Angle::new::<degree>(3.0))?;
        let frame = Frame::from_anchor(Crs::universal(position), Anchor::Grid(Point3::new(500_000.0, 0.0, 0.0)), North::True, Angle::new::<degree>(turn), Scale::Ground)?;
        let points = (0..count).map(|index| Point3::new(f64::from(index % 1000) * 0.75, f64::from(index / 1000) * 0.75, f64::from(index % 37) * 0.25)).collect();
        Ok(Self { points, frame, rotation: turn.to_radians() })
    }

    pub(crate) fn evaluate(&self) -> Vec<(Point3<f64>, Point3<f64>)> {
        let grid = self.frame.matrix(Toward::Grid);
        let site = self.frame.matrix(Toward::Site);
        self.points
            .iter()
            .map(|point| {
                let projected = grid.transform_point(point);
                (projected, site.transform_point(&projected))
            })
            .collect()
    }

    pub(crate) fn verify(&self, found: &[(Point3<f64>, Point3<f64>)]) -> Result<u64, Failure> {
        (found.len() == self.points.len()).then_some(()).ok_or(Failure::Oracle("local ENU transform output count"))?;
        let mut hasher = Xxh3::new();
        let (sin, cos) = self.rotation.sin_cos();
        for (input, (grid, returned)) in self.points.iter().zip(found) {
            let east = input.x.mul_add(cos, -input.y * sin);
            let north = input.x.mul_add(sin, input.y * cos);
            let expected = Point3::new(0.9996_f64.mul_add(east, 500_000.0), north * 0.9996, input.z);
            ((grid - expected).norm() < 1.0e-6 && (returned - input).norm() < 1.0e-6).then_some(()).ok_or(Failure::Oracle("local ENU known central-meridian ground scale and invertible frame"))?;
            for value in grid.iter() {
                hasher.write(&(value * 1.0e6).round().to_le_bytes());
            }
        }
        Ok(hasher.finish())
    }
}
