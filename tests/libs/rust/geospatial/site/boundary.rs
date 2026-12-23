use core::assert_matches;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use geo::validation::{GeometryIndex, InvalidMultiPolygon, InvalidPolygon, RingRole};
use geo_types::{Line, LineString, MultiPolygon, Point, Polygon, Rect};
use geographiclib_rs::{Geodesic, InverseGeodesic as _};
use itertools::Itertools as _;
use jiff::civil::date;
use jiff::tz::Offset;
use proj::Area;
use rasm_site::boundary::Boundary;
use rasm_site::errors::GeometryDefect::{self, Antimeridian, Degenerate, Empty, Geographic, Geometry};
use rasm_site::{Position, SiteError};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::area::square_meter;
use uom::si::f64::Angle;
use uom::si::length::meter;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

fn polygon<const N: usize>(points: [(f64, f64); N]) -> Polygon<f64> { Polygon::new(LineString::from_iter(points), Vec::new()) }

fn self_intersection(index: usize) -> GeometryDefect { Geometry(InvalidMultiPolygon::InvalidPolygon(GeometryIndex(index), InvalidPolygon::SelfIntersection(RingRole::Exterior))) }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [GEOMETRY_DEFECTS]

#[rstest]
#[case::latitude(90.001, 0.0)]
#[case::longitude(0.0, -180.001)]
#[case::nan(f64::NAN, 17.0)]
#[case::infinite(38.0, f64::INFINITY)]
fn position_rejects_outside_wgs84(#[case] latitude: f64, #[case] longitude: f64) {
    let [latitude, longitude] = [latitude, longitude].map(Angle::new::<degree>);
    assert_matches!(Position::try_new(latitude, longitude), Err(SiteError::Geometry { defects })
        if defects.iter().count() == 1 && matches!(defects.first(), Geographic(point) if point.x().total_cmp(&longitude.get::<degree>()).is_eq() && point.y().total_cmp(&latitude.get::<degree>()).is_eq()));
}

#[rstest]
#[case::empty(MultiPolygon::empty(), vec![Empty])]
#[case::outside(
    MultiPolygon::from(polygon([(181.0, 0.0), (181.0, 1.0), (182.0, 0.0)])),
    vec![Geographic(Point::new(181.0, 0.0)), Geographic(Point::new(181.0, 1.0)), Geographic(Point::new(182.0, 0.0))],
)]
#[case::bow_tie(MultiPolygon::from(polygon([(0.0, 0.0), (2.0, 2.0), (0.0, 3.0), (1.0, 0.0)])), vec![self_intersection(0)])]
#[case::crossing(MultiPolygon::from(polygon([(179.0, 0.0), (-179.0, 0.0), (179.0, 1.0)])), vec![Antimeridian(0)])]
#[case::collapsed(MultiPolygon::from(polygon([(0.0, 0.0), (1.0, 0.0), (2.0, 0.0)])), vec![self_intersection(0), Degenerate(0)])]
#[case::accumulated(
    MultiPolygon::new(vec![polygon([(179.0, 0.0), (-179.0, 0.0), (179.0, 1.0)]), polygon([(181.0, 0.0), (182.0, 0.0), (183.0, 0.0)])]),
    vec![Geographic(Point::new(181.0, 0.0)), Geographic(Point::new(182.0, 0.0)), Geographic(Point::new(183.0, 0.0)), self_intersection(1), Antimeridian(0), Degenerate(1)],
)]
fn invalid_boundaries_accumulate_distinct_defects(#[case] geometry: MultiPolygon<f64>, #[case] expected: Vec<GeometryDefect>) {
    assert_matches!(Boundary::try_from(geometry), Err(SiteError::Geometry { defects })
        if defects.iter().count() == expected.len() && expected.iter().all(|required| defects.iter().any(|actual| match actual {
            Geographic(point) => matches!(required, Geographic(other) if point == other),
            Geometry(defect) => matches!(required, Geometry(other) if defect == other),
            Antimeridian(index) => matches!(required, Antimeridian(other) if index == other),
            Degenerate(index) => matches!(required, Degenerate(other) if index == other),
            Empty => matches!(required, Empty),
        })), "expected defects {expected:?}");
}

// --- [GEODESIC_SURVEYS]

#[rstest]
#[case::near_antipodal(4.033_352_867_359, -4.100_952_094_252_793, 179.078_669_861_194_1, 101.494_042_699_437, 19_934_270.111_566)]
#[case::short(79.242_606_146_591, 79.242_240_275_867_16, 0.003_659_987_835_587_765, 118.164_472_899_707, 86.543_241_8)]
fn survey_matches_karney_geodtest_short(#[case] lat1: f64, #[case] lat2: f64, #[case] lon2: f64, #[case] azimuth: f64, #[case] distance: f64) -> Result<(), Failure> {
    let segment = Line::new((0.0, lat1), (lon2, lat2));
    let region = Boundary::try_from(MultiPolygon::from(polygon([(0.0, lat1), (lon2, lat2), (0.0, 0.0)])))?;
    let (_, bearing, length) = region.courses().find(|&(line, ..)| line == segment).ok_or(Location::caller())?;
    assert_abs_diff_eq!(length.get::<meter>(), distance, epsilon = 1.0e-6);
    assert_abs_diff_eq!(bearing.get::<degree>(), azimuth, epsilon = 2.0e-8);
    Ok(())
}

#[rstest]
#[case::greenwich(0.0)]
#[case::date_line(179.0)]
#[case::west_date_line(-180.0)]
fn equatorial_one_degree_square_has_longitude_invariant_geodesic_measure(#[case] west: f64) -> Result<(), SiteError> {
    let boundary = Boundary::try_from(MultiPolygon::from(Rect::new((west, 0.0), (west + 1.0, 1.0)).to_polygon()))?;
    let survey = boundary.survey();
    assert_abs_diff_eq!(survey.area.get::<square_meter>(), 12_308_778_361.469_452, epsilon = 0.01);
    assert_abs_diff_eq!(survey.perimeter.get::<meter>(), 443_770.917_248_301_96, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn antimeridian_split_removes_only_the_shared_seam() -> Result<(), SiteError> {
    let plots = [Rect::new((179.0, 0.0), (180.0, 2.0)), Rect::new((-180.0, 1.0), (-179.0, 3.0))];
    let [western, eastern] = plots.try_map(|plot| Boundary::try_from(MultiPolygon::from(plot.to_polygon())).map(|boundary| boundary.survey()))?;
    let boundary = Boundary::try_from(MultiPolygon::from_iter(plots.map(Rect::to_polygon)))?;
    let survey = boundary.survey();
    let Area { west, south, east, north } = Area::from(&boundary);
    assert_eq!([west, south, east, north], [179.0, 0.0, -179.0, 3.0]);
    let shared: f64 = Geodesic::wgs84().inverse(1.0, 180.0, 2.0, 180.0);
    assert_abs_diff_eq!(survey.perimeter.get::<meter>(), (-2.0_f64).mul_add(shared, (western.perimeter + eastern.perimeter).get::<meter>()), epsilon = 1.0e-6);
    assert_abs_diff_eq!(survey.area.get::<square_meter>(), (western.area + eastern.area).get::<square_meter>(), epsilon = 0.01);
    let meridian = survey
        .courses
        .iter()
        .filter_map(|(line, ..)| {
            (line.start.x.abs().total_cmp(&180.0).is_eq() && line.start.x.total_cmp(&line.end.x).is_eq()).then_some((line.start.x, line.start.y.min(line.end.y), line.start.y.max(line.end.y)))
        })
        .sorted_by(|left, right| left.0.total_cmp(&right.0))
        .collect::<Vec<_>>();
    assert_eq!(meridian, vec![(-180.0, 2.0, 3.0), (180.0, 0.0, 1.0)]);
    Ok(())
}

// --- [TIME_ZONES]

#[test]
fn zone_uses_longitude_first_and_refuses_unmapped_positions() -> Result<(), SiteError> {
    let position = Position::try_new(Angle::new::<degree>(40.0), Angle::new::<degree>(-74.0))?;
    let zone = position.zone(|longitude, latitude| {
        assert_abs_diff_eq!(longitude, -74.0, epsilon = 1.0e-12);
        assert_abs_diff_eq!(latitude, 40.0, epsilon = 1.0e-12);
        assert_eq!((longitude, latitude), Point::from(position).x_y());
        "America/New_York"
    })?;
    assert_eq!(zone.iana_name(), Some("America/New_York"));
    let at = [date(2024, 1, 1), date(2024, 7, 1)].try_map(|day| Offset::UTC.to_timestamp(day.at(12, 0, 0, 0))).map_err(SiteError::from)?;
    assert_eq!(at.map(|instant| zone.to_offset(instant)), [Offset::constant(-5), Offset::constant(-4)]);
    assert_matches!(position.zone(|_, _| ""), Err(SiteError::Uncovered { position: missing }) if missing == position);
    assert_matches!(position.zone(|_, _| "No/Such_Zone"), Err(SiteError::Zone { name, .. }) if name == "No/Such_Zone");
    Ok(())
}
