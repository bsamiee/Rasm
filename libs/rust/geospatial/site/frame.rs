use geo::AffineTransform;
use nalgebra::{Isometry3, Matrix4, Point3, Translation3, UnitQuaternion, Vector3};
use uom::si::angle::radian;
use uom::si::f64::{Angle, Ratio};
use uom::si::length::meter;
use uom::si::ratio::ratio;

use crate::crs::{Context, Crs, Factors};
use crate::{Elevation, Position, SiteError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum North {
    Grid,
    True,
}

#[derive(Debug, Clone, Copy, PartialEq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Scale {
    Grid,
    Ground,
    #[display("{}", _0.get::<ratio>())]
    Stated(Ratio),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    Grid,
    Site,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Anchor {
    Grid(Point3<f64>),
    Site { position: Position, elevation: Elevation },
}

#[derive(Debug, Clone, PartialEq)]
pub struct Frame {
    pub mut(self) crs: Crs,
    pub mut(self) isometry: Isometry3<f64>,
    pub mut(self) scale: Vector3<f64>,
    pub mut(self) factors: Factors,
    pub mut(self) elevation: Elevation,
}

impl Frame {
    pub fn from_anchor(crs: Crs, anchor: Anchor, north: North, rotation: Angle, scale: Scale, context: Context<'_>) -> Result<Self, SiteError> {
        let projection = crs.projection(context)?;
        let units = projection.units();
        let anchor = match anchor {
            Anchor::Grid(grid) => grid,
            Anchor::Site { position, elevation } => projection.grid_position(position, elevation)?,
        };
        let refused = || SiteError::Anchor { anchor, rotation, scale };
        anchor.iter().all(|coordinate| coordinate.is_finite()).ok_or_else(refused)?;
        let factors = projection.factors(anchor)?;
        let horizontal = match scale {
            Scale::Grid => 1.0,
            Scale::Ground => factors.parallel_scale.get::<ratio>() * factors.elevation_scale.get::<ratio>(),
            Scale::Stated(stated) => stated.get::<ratio>(),
        };
        let turn = match north {
            North::Grid => rotation.get::<radian>(),
            North::True => rotation.get::<radian>() + factors.meridian_convergence.get::<radian>(),
        };
        let vertical = projection.vertical_unit();
        let stretch = Vector3::new(horizontal / units.easting.get::<meter>(), horizontal / units.northing.get::<meter>(), vertical.get::<meter>().recip());
        let elevation = Elevation::try_new(vertical * anchor.z).ok().filter(|_| horizontal > 0.0 && turn.is_finite() && stretch.iter().all(|factor| factor.is_normal())).ok_or_else(refused)?;
        Ok(Self { crs, isometry: Isometry3::from_parts(Translation3::from(anchor.coords), UnitQuaternion::from_axis_angle(&Vector3::z_axis(), turn)), scale: stretch, factors, elevation })
    }

    #[must_use]
    pub fn true_north(&self) -> UnitQuaternion<f64> { UnitQuaternion::from_axis_angle(&Vector3::z_axis(), self.factors.meridian_convergence.get::<radian>()) * self.isometry.rotation.inverse() }

    #[must_use]
    pub fn matrix(&self, toward: Direction) -> Matrix4<f64> {
        let Isometry3 { rotation, translation } = self.isometry;
        match toward {
            Direction::Grid => rotation.to_homogeneous().append_nonuniform_scaling(&self.scale).append_translation(&translation.vector),
            Direction::Site => rotation.inverse().to_homogeneous().prepend_nonuniform_scaling(&self.scale.map(f64::recip)).prepend_translation(&-translation.vector),
        }
    }

    #[must_use]
    pub fn affine(&self, toward: Direction) -> AffineTransform<f64> {
        let matrix = self.matrix(toward);
        AffineTransform::new(matrix.m11, matrix.m12, matrix.m14, matrix.m21, matrix.m22, matrix.m24)
    }
}
