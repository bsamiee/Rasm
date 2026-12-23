use core::assert_matches;
use core::panic::Location;
use std::borrow::Cow;

use approx::assert_abs_diff_eq;
use geo_types::{Line, Point, Rect};
use nalgebra::Point3;
use proj::wkt::WktVersion;
use rasm_site::crs::{Context, Crs, Encoding, Factors, Operation, Transformation};
use rasm_site::{Position, SiteError};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::Angle;
use uom::si::length::meter;
use uom::si::ratio::ratio;

use crate::errors::Failure;

// --- [TESTS] ---------------------------------------------------------------------------

// --- [COORDINATE_SYSTEMS]

#[rstest]
#[case::equator(0.0, 0.0, "EPSG:32631")]
#[case::southern(-0.01, 0.0, "EPSG:32731")]
#[case::west_dateline(0.0, -180.0, "EPSG:32601")]
#[case::east_dateline(0.0, 180.0, "EPSG:32601")]
#[case::zone_60(0.0, 179.999, "EPSG:32660")]
#[case::norway_west(60.0, 2.999, "EPSG:32631")]
#[case::norway_exception(60.0, 3.0, "EPSG:32632")]
#[case::norway_east(60.0, 12.0, "EPSG:32633")]
#[case::norway_south(55.999, 4.0, "EPSG:32631")]
#[case::norway_north(64.0, 4.0, "EPSG:32631")]
#[case::svalbard_west(75.0, -0.001, "EPSG:32630")]
#[case::svalbard_31(75.0, 8.999, "EPSG:32631")]
#[case::svalbard_33(75.0, 9.0, "EPSG:32633")]
#[case::svalbard_35(75.0, 21.0, "EPSG:32635")]
#[case::svalbard_37(75.0, 33.0, "EPSG:32637")]
#[case::svalbard_east(75.0, 42.0, "EPSG:32638")]
#[case::north_limit(83.999, 10.0, "EPSG:32633")]
#[case::north_ups_boundary(84.0, 10.0, "EPSG:32661")]
#[case::south_limit(-80.0, 10.0, "EPSG:32732")]
#[case::south_ups(-80.001, 10.0, "EPSG:32761")]
#[case::north_pole(90.0, 0.0, "EPSG:32661")]
#[case::south_pole(-90.0, 0.0, "EPSG:32761")]
fn universal_matches_geographiclib_standard_zone(#[case] latitude: f64, #[case] longitude: f64, #[case] expected: &str) -> Result<(), SiteError> {
    let position = Position::try_new(Angle::new::<degree>(latitude), Angle::new::<degree>(longitude))?;
    assert_eq!(Crs::universal(position).as_ref(), expected, "{latitude}, {longitude}");
    Ok(())
}

#[test]
fn mismatched_authority_identifier_does_not_replace_a_custom_operation() -> Result<(), SiteError> {
    let registered = Crs::try_from(Cow::Borrowed("EPSG:32631"))?;
    let original = registered.encode(Encoding::Wkt(Some(WktVersion::Wkt2_2019)))?;
    let modified = original.replace("Longitude of natural origin\",3,", "Longitude of natural origin\",4,");
    assert_ne!(original, modified);
    let custom = Crs::try_from(Cow::Owned(modified))?;
    let grid = Transformation::new(Crs::WGS84, custom, Context::default())?.apply(Point::new(4.0, 0.0))?;
    assert_abs_diff_eq!(grid.x(), 500_000.0, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn utm_encodings_round_trip_to_epsg_and_refuse_coordinate_operation() -> Result<(), SiteError> {
    let crs = Crs::try_from(Cow::Borrowed("EPSG:32631"))?;
    let decoded = [Encoding::Wkt(None), Encoding::Projjson].try_map(|encoding| Crs::try_from(Cow::Owned(crs.encode(encoding)?)))?;
    assert_eq!(decoded, [crs.clone(), crs]);
    let pipeline = "+proj=pipeline +step +proj=unitconvert +xy_in=deg +xy_out=rad";
    assert_matches!(Crs::try_from(Cow::Borrowed(pipeline)), Err(SiteError::Create { operation: Operation::Crs(rejected), .. }) if rejected.as_ref() == pipeline);
    Ok(())
}

#[rstest]
#[case::utm("EPSG:32631", vec![Rect::new((0.0, 0.0), (6.0, 84.0))])]
#[case::pacific("EPSG:3832", vec![Rect::new((98.69, -60.0), (180.0, 66.67)), Rect::new((-180.0, -60.0), (-68.0, 66.67))])]
fn area_of_use_matches_epsg_registry_and_splits_the_antimeridian(#[case] code: &'static str, #[case] expected: Vec<Rect<f64>>) -> Result<(), SiteError> {
    let crs = Crs::try_from(Cow::Borrowed(code))?;
    assert_eq!(crs.area_of_use()?.bounds, expected);
    Ok(())
}

// --- [PROJECTIONS]

#[test]
fn utm_equator_central_meridian_has_standard_false_easting_and_scale() -> Result<(), SiteError> {
    let crs = Crs::try_from(Cow::Borrowed("EPSG:32631"))?;
    let forward = Transformation::new(Crs::WGS84, crs.clone(), Context::default())?;
    let grid = forward.apply(Point::new(3.0, 0.0))?;
    assert_abs_diff_eq!([grid.x(), grid.y()], [500_000.0, 0.0], epsilon = 1.0e-6);
    let projection = crs.projection(Context::default())?;
    let units = projection.units();
    assert_abs_diff_eq!([units.easting, units.northing, units.vertical].map(|unit| unit.get::<meter>()), [1.0; 3]);
    let Factors { position, meridian_convergence, parallel_scale, meridional_scale, areal_scale, elevation_scale } = projection.factors(Point3::new(grid.x(), grid.y(), 0.0))?;
    assert_abs_diff_eq!([position.longitude().get::<degree>(), position.latitude().get::<degree>()], [3.0, 0.0], epsilon = 1.0e-10);
    assert_abs_diff_eq!(meridian_convergence.get::<degree>(), 0.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!([parallel_scale, meridional_scale, areal_scale, elevation_scale].map(|scale| scale.get::<ratio>()), [0.9996, 0.9996, 0.9996_f64.powi(2), 1.0], epsilon = 1.0e-8);
    Ok(())
}

#[test]
fn bound_crs_uses_source_projection_for_distortion() -> Result<(), SiteError> {
    let crs = Crs::try_from(Cow::Borrowed("+proj=tmerc +lat_0=0 +lon_0=3 +k=0.9996 +x_0=500000 +y_0=0 +ellps=clrk66 +towgs84=1,2,3 +type=crs"))?;
    let central_meridian = crs.projection(Context::default())?.factors(Point3::new(500_000.0, 0.0, 0.0))?;
    assert_abs_diff_eq!(central_meridian.parallel_scale.get::<ratio>(), 0.9996, epsilon = 1.0e-8);
    assert_abs_diff_eq!(central_meridian.meridian_convergence.get::<degree>(), 0.0, epsilon = 1.0e-8);
    Ok(())
}

#[rstest]
#[case::british("EPSG:7405", "EPSG:27700", Point3::new(400_000.0, -100_000.0, 0.0), 0.999_601_271_7)]
#[case::norwegian("EPSG:5972", "EPSG:25832", Point3::new(500_000.0, 6_650_000.0, 0.0), 0.9996)]
fn compound_crs_uses_horizontal_projection_factors(#[case] compound: &'static str, #[case] horizontal: &'static str, #[case] grid: Point3<f64>, #[case] expected_scale: f64) -> Result<(), SiteError> {
    let compound = Crs::try_from(Cow::Borrowed(compound))?.projection(Context::default())?;
    let actual = compound.factors(grid)?;
    let expected = Crs::try_from(Cow::Borrowed(horizontal))?.projection(Context::default())?.factors(grid)?;
    assert_abs_diff_eq!(compound.units().easting.get::<meter>(), 1.0);
    assert_abs_diff_eq!(actual.parallel_scale.get::<ratio>(), expected_scale, epsilon = 1.0e-8);
    assert_abs_diff_eq!(actual.meridian_convergence.get::<degree>(), 0.0, epsilon = 1.0e-8);
    let scales = |factors: Factors| [factors.meridional_scale, factors.areal_scale, factors.elevation_scale].map(|value| value.get::<ratio>());
    assert_abs_diff_eq!(scales(actual), scales(expected), epsilon = 1.0e-8);
    Ok(())
}

#[rstest]
#[case::east(45.0, 5.0)]
#[case::west(45.0, 1.0)]
#[case::south_east(-45.0, 5.0)]
#[case::south_west(-45.0, 1.0)]
fn convergence_matches_transverse_mercator_sign_and_spherical_limit(#[case] latitude: f64, #[case] longitude: f64) -> Result<(), SiteError> {
    let crs = Crs::try_from(Cow::Borrowed("EPSG:32631"))?;
    let forward = Transformation::new(Crs::WGS84, crs.clone(), Context::default())?;
    let point = forward.apply(Point::new(longitude, latitude))?;
    let convergence = crs.projection(Context::default())?.factors(Point3::new(point.x(), point.y(), 0.0))?.meridian_convergence.get::<degree>();
    let expected = ((longitude - 3.0).to_radians().tan() * latitude.to_radians().sin()).atan().to_degrees();
    assert_abs_diff_eq!(convergence, expected, epsilon = 0.000_1);
    Ok(())
}

#[rstest]
#[case::equator("EPSG:32631", 0.0, 3.0, 6_356_752.314_245_179)]
#[case::pole("EPSG:32661", 90.0, 0.0, 6_399_593.625_758_493)]
fn elevation_scale_uses_gaussian_ellipsoid_radius(#[case] code: &'static str, #[case] latitude: f64, #[case] longitude: f64, #[case] radius: f64) -> Result<(), SiteError> {
    let crs = Crs::try_from(Cow::Borrowed(code))?;
    let point = Transformation::new(Crs::WGS84, crs.clone(), Context::default())?.apply(Point::new(longitude, latitude))?;
    let projection = crs.projection(Context::default())?;
    assert_abs_diff_eq!(projection.factors(Point3::new(point.x(), point.y(), 1000.0))?.elevation_scale.get::<ratio>(), radius / (radius + 1000.0), epsilon = 1.0e-12);
    let underground = Point3::new(point.x(), point.y(), -radius - 1.0);
    assert_matches!(projection.factors(underground), Err(SiteError::Domain { crs: rejected, grid, source: None }) if rejected == crs && grid == underground);
    Ok(())
}

#[test]
fn factors_recovers_after_projection_domain_failure() -> Result<(), SiteError> {
    let crs = Crs::try_from(Cow::Borrowed("+proj=ortho +lat_0=0 +lon_0=0 +ellps=WGS84 +type=crs"))?;
    let projection = crs.projection(Context::default())?;
    let origin = Point3::origin();
    let baseline = projection.factors(origin)?;
    assert_abs_diff_eq!(baseline.parallel_scale.get::<ratio>(), 1.0, epsilon = 1.0e-8);
    let outside = Point3::new(6_378_137.0, 0.0, 0.0);
    assert_matches!(projection.factors(outside), Err(SiteError::Domain { crs: rejected, grid, .. }) if rejected == crs && grid == outside);
    assert_abs_diff_eq!(baseline.meridional_scale.get::<ratio>(), 1.0, epsilon = 1.0e-8);
    assert_eq!(projection.factors(origin)?, baseline);
    Ok(())
}

#[test]
fn new_york_state_plane_uses_us_survey_foot_not_international_foot() -> Result<(), SiteError> {
    let projection = Crs::try_from(Cow::Borrowed("EPSG:2263"))?.projection(Context::default())?;
    let units = projection.units();
    assert_abs_diff_eq!([units.easting, units.northing].map(|unit| unit.get::<meter>()), [1200.0 / 3937.0; 2], epsilon = 1.0e-12);
    Ok(())
}

#[rstest]
#[case::geographic("EPSG:4326")]
#[case::geocentric("EPSG:4978")]
fn projection_refuses_unprojected_crs(#[case] name: &'static str) -> Result<(), SiteError> {
    let crs = Crs::try_from(Cow::Borrowed(name))?;
    assert_matches!(crs.projection(Context::default()), Err(SiteError::Unprojected { crs: rejected }) if rejected == crs);
    Ok(())
}

#[test]
fn projected_bounds_match_web_mercator_closed_form() -> Result<(), Failure> {
    let projected = Crs::try_from(Cow::Borrowed("EPSG:3857"))?;
    let forward = Transformation::new(Crs::WGS84, projected, Context::default())?;
    let geographic = Rect::new((1.0, -2.0), (3.0, 4.0));
    let bounds = forward.bounds([&geographic], 21)?;
    let [actual] = bounds.as_array::<1>().ok_or(Location::caller())?;
    let radius = 6_378_137.0;
    let expected = |longitude: f64, latitude: f64| [radius * longitude.to_radians(), radius * latitude.to_radians().sin().atanh()];
    assert_abs_diff_eq!([[actual.min().x, actual.min().y], [actual.max().x, actual.max().y]], [expected(1.0, -2.0), expected(3.0, 4.0)], epsilon = 1.0e-6);
    let diagonal = forward.apply(Line::new(geographic.min(), geographic.max()))?;
    let corner = forward.coordinate(geographic.min())?;
    assert_abs_diff_eq!([[diagonal.start.x, diagonal.start.y], [diagonal.end.x, diagonal.end.y]], [expected(1.0, -2.0), expected(3.0, 4.0)], epsilon = 1.0e-6);
    assert_abs_diff_eq!([corner.x, corner.y], expected(1.0, -2.0), epsilon = 1.0e-6);
    Ok(())
}
