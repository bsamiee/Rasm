use core::assert_matches;

use approx::assert_abs_diff_eq;
use geo_types::{Line, LineString, MultiPolygon, Polygon, Rect};
use rasm_site::{Boundary, Defect, Position, SiteError, measure, zone};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::area::square_meter;
use uom::si::f64::Angle;
use uom::si::length::meter;

use crate::{Failure, Missing};

// --- [OPERATIONS] ------------------------------------------------------------------------

fn polygon(points: &[(f64, f64)]) -> Polygon<f64> { Polygon::new(LineString::from(points.to_vec()), Vec::new()) }

#[rstest]
#[case::empty(MultiPolygon(Vec::new()), &[(|defect: &Defect| matches!(defect, Defect::Empty)) as fn(&Defect) -> bool])]
#[case::outside(MultiPolygon(vec![polygon(&[(181.0, 0.0), (181.0, 1.0), (182.0, 0.0)])]), &[(|defect: &Defect| matches!(defect, Defect::Geographic(_))) as fn(&Defect) -> bool])]
#[case::bow_tie(MultiPolygon(vec![polygon(&[(0.0, 0.0), (2.0, 2.0), (0.0, 3.0), (1.0, 0.0)])]), &[(|defect: &Defect| matches!(defect, Defect::Geometry(_))) as fn(&Defect) -> bool])]
#[case::crossing(MultiPolygon(vec![polygon(&[(179.0, 0.0), (-179.0, 0.0), (179.0, 1.0)])]), &[(|defect: &Defect| matches!(defect, Defect::Antimeridian(_))) as fn(&Defect) -> bool])]
#[case::collapsed(
    MultiPolygon(vec![polygon(&[(0.0, 0.0), (1.0, 0.0), (2.0, 0.0)])]),
    &[|defect: &Defect| matches!(defect, Defect::Geometry(_)), |defect: &Defect| matches!(defect, Defect::Degenerate(_))],
)]
#[case::accumulated(
    MultiPolygon(vec![
        polygon(&[(179.0, 0.0), (-179.0, 0.0), (179.0, 1.0)]),
        polygon(&[(181.0, 0.0), (182.0, 0.0), (183.0, 0.0)]),
    ]),
    &[
        |defect: &Defect| matches!(defect, Defect::Geographic(_)),
        |defect: &Defect| matches!(defect, Defect::Geometry(_)),
        |defect: &Defect| matches!(defect, Defect::Antimeridian(_)),
        |defect: &Defect| matches!(defect, Defect::Degenerate(_)),
    ],
)]
fn invalid_boundaries_accumulate_distinct_defects(#[case] geometry: MultiPolygon<f64>, #[case] required: &[fn(&Defect) -> bool]) -> Result<(), Failure> {
    let Err(error) = Boundary::try_from(geometry) else { return Err(Failure::Missing(Missing::GeometryRefusal)) };
    let SiteError::Geometry { defects } = error else { return Err(error.into()) };
    assert!(defects.iter().all(|defect| required.iter().any(|matched| matched(defect))), "unexpected defect in {defects:?}");
    assert!(required.iter().all(|matched| defects.iter().any(matched)), "missing expected defect in {defects:?}");
    Ok(())
}

#[rstest]
#[case::latitude(90.001, 0.0)]
#[case::longitude(0.0, -180.001)]
#[case::nan(f64::NAN, 17.0)]
#[case::infinite(38.0, f64::INFINITY)]
fn position_rejects_outside_wgs84(#[case] latitude: f64, #[case] longitude: f64) {
    assert_matches!(Position::try_new(Angle::new::<degree>(latitude), Angle::new::<degree>(longitude)), Err(SiteError::Geometry { defects }) if matches!(defects.first(), Defect::Geographic(_)));
}

#[rstest]
#[case::near_antipodal(4.033_352_867_359, -4.100_952_094_252_793, 179.078_669_861_194_1, 101.494_042_699_437, 19_934_270.111_566)]
#[case::short(79.242_606_146_591, 79.242_240_275_867_16, 0.003_659_987_835_587_765, 118.164_472_899_707, 86.543_241_8)]
fn survey_matches_karney_geodtest_short(#[case] lat1: f64, #[case] lat2: f64, #[case] lon2: f64, #[case] azimuth: f64, #[case] distance: f64) -> Result<(), Failure> {
    let segment = Line::new((0.0, lat1), (lon2, lat2));
    let region = Boundary::try_from(MultiPolygon(vec![polygon(&[(0.0, lat1), (lon2, lat2), (0.0, 0.0)])]))?;
    let survey = measure(&region);
    let courses: &Vec<(Line<f64>, Angle, uom::si::f64::Length)> = survey.as_ref();
    let (_, bearing, length) = courses.iter().find(|(line, ..)| *line == segment).ok_or(Failure::Missing(Missing::GeodesicCourse))?;
    assert_abs_diff_eq!(length.get::<meter>(), distance, epsilon = 1.0e-6);
    assert_abs_diff_eq!(bearing.get::<degree>(), azimuth, epsilon = 2.0e-8);
    Ok(())
}

#[rstest]
#[case::greenwich(0.0)]
#[case::date_line(179.0)]
#[case::west_date_line(-180.0)]
fn equatorial_one_degree_square_has_longitude_invariant_geodesic_measure(#[case] west: f64) -> Result<(), SiteError> {
    let boundary = Boundary::try_from(MultiPolygon(vec![Rect::new((west, 0.0), (west + 1.0, 1.0)).to_polygon()]))?;
    let survey = measure(&boundary);
    let area: &uom::si::f64::Area = survey.as_ref();
    let perimeter: &uom::si::f64::Length = survey.as_ref();
    assert_abs_diff_eq!(area.get::<square_meter>(), 12_308_778_361.469_452, epsilon = 0.01);
    assert_abs_diff_eq!(perimeter.get::<meter>(), 443_770.917_248_301_96, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn antimeridian_split_removes_only_the_shared_seam() -> Result<(), SiteError> {
    let boundary = Boundary::try_from(MultiPolygon(vec![Rect::new((179.0, 0.0), (180.0, 2.0)).to_polygon(), Rect::new((-180.0, 1.0), (-179.0, 3.0)).to_polygon()]))?;
    let survey = measure(&boundary);
    let courses: &Vec<(Line<f64>, Angle, uom::si::f64::Length)> = survey.as_ref();
    let mut meridian = courses
        .iter()
        .filter_map(|(line, ..)| {
            (line.start.x.abs().total_cmp(&180.0).is_eq() && line.start.x.total_cmp(&line.end.x).is_eq()).then_some((line.start.x, line.start.y.min(line.end.y), line.start.y.max(line.end.y)))
        })
        .collect::<Vec<_>>();
    meridian.sort_by(|left, right| left.0.total_cmp(&right.0));
    assert_eq!(meridian, vec![(-180.0, 2.0, 3.0), (180.0, 0.0, 1.0)]);
    Ok(())
}

#[test]
fn zone_uses_longitude_first_and_refuses_unmapped_positions() -> Result<(), SiteError> {
    let position = Position::try_new(Angle::new::<degree>(40.0), Angle::new::<degree>(-74.0))?;
    assert_eq!(
        zone(position, |longitude, latitude| {
            assert_abs_diff_eq!(longitude, -74.0, epsilon = 1.0e-12);
            assert_abs_diff_eq!(latitude, 40.0, epsilon = 1.0e-12);
            "America/New_York"
        })?
        .iana_name(),
        Some("America/New_York")
    );
    assert_matches!(zone(position, |_, _| ""), Err(SiteError::Uncovered { position: missing }) if missing == position);
    assert_matches!(zone(position, |_, _| "No/Such_Zone"), Err(SiteError::Zone { name, .. }) if name == "No/Such_Zone");
    Ok(())
}
