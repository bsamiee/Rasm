use core::f64::consts::TAU;
use core::iter;

use geo_types::{LineString, MultiPolygon, Polygon};
use geographiclib_rs::{Geodesic, PolygonArea, Winding};
use itertools::{Itertools as _, iproduct};
use nalgebra::Point3;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_site::Position;
use rasm_site::boundary::Boundary;
use rasm_site::crs::{Context, Crs};
use strum::VariantArray as _;
use uom::si::angle::degree;
use uom::si::area::square_meter;
use uom::si::f64::Angle;
use uom::si::length::meter;
use uom::si::ratio::ratio;

// --- [VALUES] --------------------------------------------------------------------------

const ORIGIN: [f64; 2] = [3.0, 40.0];
const SEMI_AXES: [f64; 2] = [0.5, 0.4];

const MERIDIAN_EASTING: f64 = 500_000.0;
const MERIDIAN_SCALE: f64 = 0.9996;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Placement {
    Plain,
    Antimeridian,
}

struct Surveyed {
    boundary: Boundary,
    edges: usize,
    perimeter: f64,
    area: f64,
}

// --- [FIXTURES] ------------------------------------------------------------------------

pub(super) fn position() -> Position {
    let [longitude, latitude] = ORIGIN.map(Angle::new::<degree>);
    must(Position::try_new(latitude, longitude))
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        [10_000, 1_000_000],
        |points| Id::new("scale-factors", "utm", Size::new(points, "points")),
        |points| {
            let projection = must(Crs::universal(position()).projection(Context::default()));
            let mut rng = ChaCha8Rng::seed_from_u64(points);
            let grid = (0..must(usize::try_from(points)))
                .map(|index| {
                    let easting = match index % 100 {
                        0 => MERIDIAN_EASTING,
                        _ => rng.random_range(350_000.0..650_000.0),
                    };
                    Point3::new(easting, rng.random_range(4_000_000.0..4_800_000.0), rng.random_range(0.0..500.0))
                })
                .collect_vec();
            (projection, grid)
        },
        |(projection, grid)| {
            let mut factors = Vec::with_capacity(grid.len());
            grid.iter().try_for_each(|&point| projection.factors(point).map(|factor| factors.push(factor))).map(|()| factors)
        },
        |(projection, grid), found| {
            let found = found.as_ref().or_refuse("scale factors")?;
            Refused::equal(found.len(), grid.len(), "one factor set per grid point")?;
            let ellipsoid = Geodesic::wgs84();
            let radius = MERIDIAN_SCALE * ellipsoid.equatorial_radius();
            let flattening = ellipsoid.flattening();
            let third = flattening / (2.0 - flattening);
            let rectification = (1.0 + third) / (radius * third.powi(2).mul_add(0.25, 1.0));
            let harmonics = [(151.0 / 96.0) * third.powi(3), (21.0 / 16.0) * third.powi(2), (-27.0 / 32.0_f64).mul_add(third.powi(3), 1.5 * third)];
            let eccentricity = flattening * (2.0 - flattening);
            let easting = projection.units().easting.get::<meter>();
            iter::zip(grid, found)
                .map(|(point, factors)| {
                    let [meridional, parallel, areal, elevation] = [factors.meridional_scale, factors.parallel_scale, factors.areal_scale, factors.elevation_scale].map(|scale| scale.get::<ratio>());
                    Refused::near(meridional, parallel, 1.0e-9, "conformal scale alike along both axes")?;
                    Refused::near(areal, meridional * parallel, 1.0e-9, "areal scale the product of both axis scales")?;
                    Refused::unless((f64::MIN_POSITIVE..=1.0).contains(&elevation), "elevation scale within 0 to 1 above the ellipsoid")?;
                    let rectified = point.y * rectification;
                    let footpoint = iter::zip(harmonics, [6.0, 4.0, 2.0]).rfold(rectified, |latitude, (coefficient, order)| coefficient.mul_add((order * rectified).sin(), latitude));
                    let (sin, cos) = footpoint.sin_cos();
                    let flattened = eccentricity.mul_add(-sin.powi(2), 1.0);
                    let offset = (point.x.mul_add(easting, -MERIDIAN_EASTING) * flattened / radius).powi(2) / (1.0 - eccentricity);
                    let second = eccentricity / (1.0 - eccentricity) * cos.powi(2);
                    let expected = MERIDIAN_SCALE * (offset.powi(2) / 24.0).mul_add(second.mul_add(4.0, 1.0), offset.mul_add(0.5, 1.0));
                    Refused::near(meridional, expected, 1.0e-9, "scale of the Redfearn series, 0.9996 on the central meridian").map(|()| [meridional, elevation])
                })
                .process_results(|scales| digest(scales.flatten().map(|scale| (scale * 1.0e12).round().to_le_bytes())))
        },
    )
    .chain(Case::new(
        iproduct!(Placement::VARIANTS, [100_u32, 10_000]),
        |(&placement, vertices)| Id::new("survey", placement.into(), Size::new(u64::from(vertices), "vertices")),
        |(&placement, vertices)| {
            let [center_longitude, center_latitude] = ORIGIN;
            let (meridian, first, wrapped) = match placement {
                Placement::Plain => (center_longitude, 0..=vertices - 1, None),
                Placement::Antimeridian => (180.0, vertices / 4..=3 * vertices / 4, Some(3 * vertices / 4..=vertices + vertices / 4)),
            };
            let vertex = |index, shift| {
                let (sin, cos) = (TAU * f64::from(index) / f64::from(vertices)).sin_cos();
                (SEMI_AXES[0].mul_add(cos, meridian + shift), SEMI_AXES[1].mul_add(sin, center_latitude))
            };
            let rings = iter::once((first, 0.0))
                .chain(wrapped.map(|range| (range, -360.0)))
                .map(|(indices, shift)| Polygon::new(indices.map(|index| vertex(index, shift)).collect::<LineString<_>>(), Vec::new()))
                .collect();
            let geodesic = Geodesic::wgs84();
            let mut polygon = PolygonArea::new(&geodesic, Winding::CounterClockwise);
            (0..vertices).map(|index| vertex(index, 0.0)).for_each(|(longitude, latitude)| polygon.add_point(latitude, longitude));
            let (perimeter, area, edges) = polygon.compute(false);
            Surveyed { boundary: must(Boundary::try_from(MultiPolygon::new(rings))), edges, perimeter, area: area.abs() }
        },
        |surveyed| surveyed.boundary.survey(),
        |surveyed, survey| {
            Refused::equal(survey.courses.len(), surveyed.edges, "one course per edge off the antimeridian seam")?;
            Refused::near(survey.perimeter.get::<meter>(), surveyed.perimeter, surveyed.perimeter * 1.0e-9, "perimeter equals the Karney inverse sum")?;
            Refused::near(survey.area.get::<square_meter>(), surveyed.area, surveyed.area * 1.0e-9, "area equals the Karney polygon area")?;
            survey
                .courses
                .iter()
                .map(|&(_, bearing, length)| {
                    let (bearing, length) = (bearing.get::<degree>(), length.get::<meter>());
                    Refused::unless((0.0..360.0).contains(&bearing) && length > 0.0, "each course holds a bearing within one turn and a positive length")
                        .map(|()| [(bearing * 1.0e9).round(), (length * 1.0e6).round()])
                })
                .process_results(|courses| digest(courses.flatten().map(f64::to_le_bytes)))
        },
    ))
}
