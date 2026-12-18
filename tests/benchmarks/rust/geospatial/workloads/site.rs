use core::f64::consts::TAU;
use core::iter;

use geo_types::{LineString, MultiPolygon, Polygon};
use geographiclib_rs::{Geodesic, PolygonArea, Winding};
use itertools::{Itertools as _, iproduct};
use nalgebra::Point3;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_site::{Boundary, Crs, Position, measure};
use strum::VariantArray as _;
use uom::si::angle::degree;
use uom::si::area::square_meter;
use uom::si::f64::{Angle, Ratio};
use uom::si::length::meter;
use uom::si::ratio::ratio;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Placement {
    Plain,
    Antimeridian,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const POINTS: [u64; 2] = [10_000, 1_000_000];
const LATITUDE: f64 = 40.0;
const LONGITUDE: f64 = 3.0;
const SEMI_AXES: [f64; 2] = [0.5, 0.4];
const MERIDIAN_EASTING: f64 = 500_000.0;
const MERIDIAN_SCALE: f64 = 0.9996;
const SEMI_MAJOR_AXIS: f64 = 6_378_137.0;
const FLATTENING: f64 = 1.0 / 298.257_223_563;

// --- [MODELS] --------------------------------------------------------------------------

struct Surveyed {
    boundary: Boundary,
    edges: usize,
    perimeter: f64,
    area: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        POINTS,
        |points| Id::new("scale-factors", "utm", Size::new(points, "points")),
        |points| {
            let factors = must(Crs::universal(must(Position::try_new(Angle::new::<degree>(LATITUDE), Angle::new::<degree>(LONGITUDE)))).factors());
            let mut rng = ChaCha8Rng::seed_from_u64(points);
            let grid = (0..points)
                .map(|index| {
                    let easting = match index % 100 {
                        0 => MERIDIAN_EASTING,
                        _ => rng.random_range(350_000.0..650_000.0),
                    };
                    Point3::new(easting, rng.random_range(4_000_000.0..4_800_000.0), rng.random_range(0.0..500.0))
                })
                .collect_vec();
            (factors, grid)
        },
        |((_, factors), grid)| grid.iter().map(|&point| factors(point)).collect::<Result<Vec<_>, _>>(),
        |(_, grid), found| {
            let found = found.as_ref().or_refuse("scale factors")?;
            Refused::equal(found.len(), grid.len(), "one factor set per grid point")?;
            iter::zip(grid, found).try_for_each(|(point, factors)| {
                let [meridional, parallel, areal, elevation] = [factors.meridional_scale, factors.parallel_scale, factors.areal_scale, factors.elevation_scale].each_ref().map(Ratio::get::<ratio>);
                Refused::near(meridional, parallel, 1.0e-9, "conformal scale alike along both axes")?;
                Refused::near(areal, meridional * parallel, 1.0e-9, "areal scale the product of both axis scales")?;
                Refused::unless((f64::MIN_POSITIVE..=1.0).contains(&elevation), "elevation scale within 0 to 1 above the ellipsoid")?;
                let third = FLATTENING / (2.0 - FLATTENING);
                let rectified = point.y * (1.0 + third) / (MERIDIAN_SCALE * SEMI_MAJOR_AXIS * third.powi(2).mul_add(0.25, 1.0));
                let footpoint = (151.0 / 96.0 * third.powi(3)).mul_add(
                    (6.0 * rectified).sin(),
                    (21.0 / 16.0 * third.powi(2)).mul_add((4.0 * rectified).sin(), (-27.0 / 32.0_f64).mul_add(third.powi(3), 1.5 * third).mul_add((2.0 * rectified).sin(), rectified)),
                );
                let eccentricity = FLATTENING * (2.0 - FLATTENING);
                let flattened = eccentricity.mul_add(-footpoint.sin().powi(2), 1.0);
                let offset = ((point.x - MERIDIAN_EASTING) * flattened / (MERIDIAN_SCALE * SEMI_MAJOR_AXIS)).powi(2) / (1.0 - eccentricity);
                let second = eccentricity / (1.0 - eccentricity) * footpoint.cos().powi(2);
                let expected = MERIDIAN_SCALE * (offset.powi(2) / 24.0).mul_add(second.mul_add(4.0, 1.0), offset.mul_add(0.5, 1.0));
                Refused::near(meridional, expected, 1.0e-9, "scale of the Redfearn series, 0.9996 on the central meridian")
            })?;
            Ok(digest(found.iter().flat_map(|factors| [factors.meridional_scale, factors.elevation_scale]).map(|scale| (scale.get::<ratio>() * 1.0e12).round().to_le_bytes())))
        },
    )
    .chain(
        Case::new(
            iproduct!(Placement::VARIANTS, [100_u32, 10_000]),
            |(&placement, vertices)| Id::new("survey", placement.into(), Size::new(u64::from(vertices), "vertices")),
            |(&placement, vertices)| {
                let (meridian, ranges) = match placement {
                    Placement::Plain => (LONGITUDE, vec![(0..=vertices - 1, 0.0)]),
                    Placement::Antimeridian => (180.0, vec![(vertices / 4..=3 * vertices / 4, 0.0), (3 * vertices / 4..=vertices + vertices / 4, -360.0)]),
                };
                let vertex = |index, shift| {
                    let (sin, cos) = (TAU * f64::from(index) / f64::from(vertices)).sin_cos();
                    (SEMI_AXES[0].mul_add(cos, meridian + shift), SEMI_AXES[1].mul_add(sin, LATITUDE))
                };
                let rings = ranges.into_iter().map(|(indices, shift)| Polygon::new(LineString::from(indices.map(|index| vertex(index, shift)).collect_vec()), Vec::new())).collect();
                let geodesic = Geodesic::wgs84();
                let (perimeter, area, _) = (0..vertices)
                    .map(|index| vertex(index, 0.0))
                    .fold(PolygonArea::new(&geodesic, Winding::CounterClockwise), |mut polygon, (longitude, latitude)| {
                        polygon.add_point(latitude, longitude);
                        polygon
                    })
                    .compute(false);
                Surveyed { boundary: must(Boundary::try_from(MultiPolygon::new(rings))), edges: must(usize::try_from(vertices)), perimeter, area: area.abs() }
            },
            |surveyed| measure(&surveyed.boundary),
            |surveyed, survey| {
                Refused::equal(survey.courses.len(), surveyed.edges, "one course per edge off the antimeridian seam")?;
                Refused::near(survey.perimeter.get::<meter>(), surveyed.perimeter, surveyed.perimeter * 1.0e-9, "perimeter equals the Karney inverse sum")?;
                Refused::near(survey.area.get::<square_meter>(), surveyed.area, surveyed.area * 1.0e-9, "area equals the Karney polygon area")?;
                survey.courses.iter().try_for_each(|&(_, bearing, length)| {
                    Refused::unless((0.0..360.0).contains(&bearing.get::<degree>()) && length.get::<meter>() > 0.0, "each course holds a bearing within one turn and a positive length")
                })?;
                Ok(digest(survey.courses.iter().flat_map(|&(_, bearing, length)| [(bearing.get::<degree>() * 1.0e9).round(), (length.get::<meter>() * 1.0e6).round()]).map(f64::to_le_bytes)))
            },
        ),
    )
}
