use core::assert_matches;
use std::borrow::Cow;

use approx::assert_abs_diff_eq;
use geo_types::{Coord, Point};
use geographiclib_rs::{Geodesic, InverseGeodesic as _};
use nalgebra::{Matrix4, Point3};
use proptest::{prop_assert, property_test};
use rasm_site::crs::{Context, Crs, Transformation};
use rasm_site::frame::{Anchor, Direction, Frame, North, Scale};
use rasm_site::{Elevation, Position, SiteError};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length, Ratio};
use uom::si::length::meter;
use uom::si::ratio::ratio;

use crate::errors::Failure;

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::zero(0.0, 0.0)]
#[case::negative(0.0, -1.0)]
#[case::nan_rotation(f64::NAN, 1.0)]
#[case::infinite_scale(0.0, f64::INFINITY)]
fn refuses_invalid_anchor_rotation_or_scale(#[case] rotation: f64, #[case] scale: f64) -> Result<(), SiteError> {
    assert_matches!(
        Frame::from_anchor(
            Crs::try_from(Cow::Borrowed("EPSG:32631"))?,
            Anchor::Grid(Point3::new(500_000.0, 1_000_000.0, 0.0)),
            North::Grid,
            Angle::new::<degree>(rotation),
            Scale::Stated(Ratio::new::<ratio>(scale)),
            Context::default(),
        ),
        Err(SiteError::Anchor { .. })
    );
    Ok(())
}

#[test]
fn grid_frame_rotation_and_stated_scale_apply_to_horizontal_not_height() -> Result<(), SiteError> {
    let frame = Frame::from_anchor(
        Crs::try_from(Cow::Borrowed("EPSG:32631"))?,
        Anchor::Grid(Point3::new(500_000.0, 1_000_000.0, 90.0)),
        North::Grid,
        Angle::new::<degree>(90.0),
        Scale::Stated(Ratio::new::<ratio>(2.0)),
        Context::default(),
    )?;
    let local = Point3::new(3.0, 8.0, 7.0);
    let endpoint = frame.matrix(Direction::Grid).transform_point(&local);
    assert_abs_diff_eq!((endpoint - Point3::new(499_984.0, 1_000_006.0, 97.0)).norm(), 0.0, epsilon = 1.0e-8);
    let planar = frame.affine(Direction::Grid).apply(Coord { x: local.x, y: local.y });
    assert_abs_diff_eq!(planar.x, endpoint.x, epsilon = 1.0e-8);
    assert_abs_diff_eq!(planar.y, endpoint.y, epsilon = 1.0e-8);
    Ok(())
}

#[property_test]
fn grid_and_site_frame_matrices_are_inverses(
    #[strategy = -70.0_f64..80.0] latitude: f64,
    #[strategy = -179.0_f64..179.0] longitude: f64,
    #[strategy = -300.0_f64..5000.0] height: f64,
    #[strategy = -180.0_f64..180.0] rotation: f64,
    #[strategy = 0.5_f64..2.0] scale: f64,
    #[strategy = proptest::sample::select(&[North::True, North::Grid][..])] north: North,
) {
    let position = Position::try_new(Angle::new::<degree>(latitude), Angle::new::<degree>(longitude))?;
    let elevation = Elevation::try_new(Length::new::<meter>(height))?;
    let anchor = Anchor::Site { position, elevation };
    let frame = Frame::from_anchor(Crs::universal(position), anchor, north, Angle::new::<degree>(rotation), Scale::Stated(Ratio::new::<ratio>(scale)), Context::default())?;
    let [grid, site] = [Direction::Grid, Direction::Site].map(|direction| frame.matrix(direction));
    prop_assert!((grid * site - Matrix4::identity()).norm() < 1.0e-7, "grid then site");
    prop_assert!((site * grid - Matrix4::identity()).norm() < 1.0e-7, "site then grid");
}

#[rstest]
#[case::north_east(45.0, 5.0)]
#[case::north_west(45.0, 1.0)]
#[case::south_east(-45.0, 5.0)]
#[case::south_west(-45.0, 1.0)]
fn local_true_north_ground_metres_match_geodesic_azimuth_and_distance(#[case] latitude: f64, #[case] longitude: f64) -> Result<(), Failure> {
    let position = Position::try_new(Angle::new::<degree>(latitude), Angle::new::<degree>(longitude))?;
    let crs = Crs::universal(position);
    let anchor = Anchor::Site { position, elevation: Elevation::try_new(Length::default())? };
    let frame = Frame::from_anchor(crs.clone(), anchor, North::True, Angle::default(), Scale::Ground, Context::default())?;
    let endpoint = frame.matrix(Direction::Grid).transform_point(&Point3::new(0.0, 100.0, 0.0));
    let reverse = Transformation::new(crs, Crs::WGS84, Context::default())?;
    let destination = reverse.apply(Point::new(endpoint.x, endpoint.y))?;
    let (length, azimuth, ..): (f64, f64, f64, f64) = Geodesic::wgs84().inverse(latitude, longitude, destination.y(), destination.x());
    assert_abs_diff_eq!(azimuth, 0.0, epsilon = 0.01);
    assert_abs_diff_eq!(length, 100.0, epsilon = 0.001);
    Ok(())
}
