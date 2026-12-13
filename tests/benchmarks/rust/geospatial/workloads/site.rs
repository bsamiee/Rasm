use core::cmp::Ordering;
use core::f64::consts::TAU;
use core::iter;
use core::mem;
use core::ops::RangeInclusive;
use std::borrow::Cow;
use std::rc::Rc;

use geo_types::{LineString, MultiPoint, MultiPolygon, Point, Polygon};
use geographiclib_rs::{Geodesic, PolygonArea, Winding};
use itertools::{Itertools as _, iproduct};
use nalgebra::Point3;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_site::{Boundary, Context, Crs, Factors, Position, SiteError, Survey, Transformation, measure};
use strum::VariantArray as _;
use uom::si::angle::degree;
use uom::si::area::square_meter;
use uom::si::f64::{Angle, Length};
use uom::si::length::meter;
use uom::si::ratio::ratio;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Grid {
    Utm,
    Local,
}

impl Grid {
    fn crs(self) -> Crs {
        match self {
            Self::Utm => Crs::universal(must(Position::try_new(Angle::new::<degree>(LATITUDE), Angle::new::<degree>(LONGITUDE)))),
            Self::Local => must(Crs::try_from(Cow::Owned(format!("+proj=tmerc +lat_0={LATITUDE} +lon_0={LONGITUDE} +k=1 +x_0=0 +y_0=0 +ellps=WGS84 +units=m +no_defs +type=crs")))),
        }
    }

    const fn spread(self) -> [f64; 2] {
        match self {
            Self::Utm => [2.9, 3.5],
            Self::Local => [0.05, 0.05],
        }
    }
}

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Placement {
    Plain,
    Antimeridian,
}

impl Placement {
    const fn meridian(self) -> f64 {
        match self {
            Self::Plain => LONGITUDE,
            Self::Antimeridian => 180.0,
        }
    }

    fn rings(self, vertices: u32) -> Vec<(RangeInclusive<u32>, f64)> {
        match self {
            Self::Plain => vec![(0..=vertices - 1, 0.0)],
            Self::Antimeridian => vec![(vertices / 4..=3 * vertices / 4, 0.0), (3 * vertices / 4..=vertices + vertices / 4, -360.0)],
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const POINTS: [u64; 2] = [10_000, 1_000_000];
const VERTICES: [u32; 2] = [100, 10_000];
const LATITUDE: f64 = 40.0;
const LONGITUDE: f64 = 3.0;
const SEMI_AXES: [f64; 2] = [0.5, 0.4];
const MERIDIAN_EASTING: f64 = 500_000.0;
const MERIDIAN_SCALE: f64 = 0.9996;
const ROUND_TRIP: f64 = 1.0e-6;
const EARTH_RADIUS: f64 = 6_400_000.0;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone)]
struct Projected {
    points: MultiPoint<f64>,
    source: Rc<[Point<f64>]>,
    forward: Rc<Transformation>,
    inverse: Rc<Transformation>,
}

impl Projected {
    fn new(grid: Grid, count: u64) -> Self {
        let ([east, north], crs) = (grid.spread(), grid.crs());
        let mut rng = ChaCha8Rng::seed_from_u64(count);
        let source = (0..count).map(|_| Point::new(LONGITUDE + rng.random_range(-east..east), LATITUDE + rng.random_range(-north..north))).collect::<Rc<[_]>>();
        Self {
            points: MultiPoint::new(source.to_vec()),
            source,
            forward: Rc::new(must(Transformation::new(Crs::WGS84, crs.clone(), Context::default()))),
            inverse: Rc::new(must(Transformation::new(crs, Crs::WGS84, Context::default()))),
        }
    }

    fn apply(&mut self) -> Result<(), SiteError> { self.forward.apply(mem::replace(&mut self.points, MultiPoint::new(Vec::new()))).map(|grid| self.points = grid) }

    fn check(&self, outcome: &Result<(), SiteError>) -> Result<u64, Refused> {
        outcome.as_ref().or_refuse("forward transformation")?;
        let returned = self.inverse.apply(self.points.clone()).or_refuse("inverse transformation")?;
        Refused::equal(returned.0.len(), self.source.len(), "one returned point per source point")?;
        iter::zip(self.source.iter(), &returned.0).try_for_each(|(source, found)| {
            let residual = (found.x() - source.x()).to_radians().hypot((found.y() - source.y()).to_radians()) * EARTH_RADIUS;
            Refused::unless(residual < ROUND_TRIP, "round trip below 1 µm")
        })?;
        Ok(digest(self.points.0.iter().flat_map(|grid| [grid.x(), grid.y()]).map(|value| (value * 1.0e3).round().to_le_bytes())))
    }
}

struct Surveyed {
    boundary: Boundary,
    edges: usize,
    perimeter: f64,
    area: f64,
}

impl Surveyed {
    fn new(placement: Placement, vertices: u32) -> Self {
        let vertex = |index: u32, shift: f64| {
            let (sin, cos) = (TAU * f64::from(index) / f64::from(vertices)).sin_cos();
            (SEMI_AXES[0].mul_add(cos, placement.meridian() + shift), SEMI_AXES[1].mul_add(sin, LATITUDE))
        };
        let rings = placement.rings(vertices).into_iter().map(|(indices, shift)| Polygon::new(LineString::from(indices.map(|index| vertex(index, shift)).collect_vec()), Vec::new())).collect();
        let geodesic = Geodesic::wgs84();
        let (perimeter, area, _) = (0..vertices)
            .map(|index| vertex(index, 0.0))
            .fold(PolygonArea::new(&geodesic, Winding::CounterClockwise), |mut polygon, (longitude, latitude)| {
                polygon.add_point(latitude, longitude);
                polygon
            })
            .compute(false);
        Self { boundary: must(Boundary::try_from(MultiPolygon::new(rings))), edges: must(usize::try_from(vertices)), perimeter, area: area.abs() }
    }

    fn check(&self, survey: &Survey) -> Result<u64, Refused> {
        Refused::equal(survey.courses.len(), self.edges, "one course per edge off the antimeridian seam")?;
        Refused::near(survey.perimeter.get::<meter>(), self.perimeter, self.perimeter * 1.0e-9, "perimeter equals the Karney inverse sum")?;
        Refused::near(survey.area.get::<square_meter>(), self.area, self.area * 1.0e-9, "area equals the Karney polygon area")?;
        survey.courses.iter().try_for_each(|&(_, bearing, length)| {
            Refused::unless((0.0..360.0).contains(&bearing.get::<degree>()) && length.get::<meter>() > 0.0, "each course holds a bearing within one turn and a positive length")
        })?;
        Ok(digest(survey.courses.iter().flat_map(|&(_, bearing, length)| [(bearing.get::<degree>() * 1.0e9).round(), (length.get::<meter>() * 1.0e6).round()]).map(f64::to_le_bytes)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let transforms = iproduct!(Grid::VARIANTS, POINTS).map(|(&grid, points)| {
        Case::mutating(Id::new("crs-transform", grid.into(), Size::new(points, "points")), Throughput::Elements(points), move || Projected::new(grid, points), Projected::apply, Projected::check)
    });
    let factors = POINTS.into_iter().map(|points| {
        Case::new(
            Id::new("scale-factors", "utm", Size::new(points, "points")),
            Throughput::Elements(points),
            move || (must(Grid::Utm.crs().factors()), gridded(points)),
            |((_, factors), grid)| grid.iter().map(|&point| factors(point)).collect::<Result<Vec<_>, _>>(),
            scaled,
        )
    });
    let surveys = iproduct!(Placement::VARIANTS, VERTICES).map(|(&placement, vertices)| {
        Case::new(
            Id::new("survey", placement.into(), Size::new(u64::from(vertices), "vertices")),
            Throughput::Elements(u64::from(vertices)),
            move || Surveyed::new(placement, vertices),
            |surveyed| measure(&surveyed.boundary),
            Surveyed::check,
        )
    });
    transforms.chain(factors).chain(surveys)
}

fn gridded(count: u64) -> Vec<Point3<f64>> {
    let mut rng = ChaCha8Rng::seed_from_u64(count);
    (0..count)
        .map(|index| {
            let easting = match index % 100 {
                0 => MERIDIAN_EASTING,
                _ => rng.random_range(350_000.0..650_000.0),
            };
            Point3::new(easting, rng.random_range(4_000_000.0..4_800_000.0), rng.random_range(0.0..500.0))
        })
        .collect()
}

fn scaled<F>(((_, _), grid): &((Length, F), Vec<Point3<f64>>), found: &Result<Vec<Factors>, SiteError>) -> Result<u64, Refused> {
    let found = found.as_ref().or_refuse("scale factors")?;
    Refused::equal(found.len(), grid.len(), "one factor set per grid point")?;
    iter::zip(grid, found).try_for_each(|(point, factors)| {
        let [meridional, parallel, areal, elevation] = [factors.meridional_scale, factors.parallel_scale, factors.areal_scale, factors.elevation_scale].map(|scale| scale.get::<ratio>());
        Refused::near(meridional, parallel, 1.0e-9, "conformal scale alike along both axes")?;
        Refused::near(areal, meridional * parallel, 1.0e-9, "areal scale the product of both axis scales")?;
        Refused::unless((f64::MIN_POSITIVE..=1.0).contains(&elevation), "elevation scale within 0 to 1 above the ellipsoid")?;
        match point.x.total_cmp(&MERIDIAN_EASTING) {
            Ordering::Equal => Refused::near(meridional, MERIDIAN_SCALE, 1.0e-9, "scale 0.9996 on the central meridian"),
            Ordering::Less | Ordering::Greater => Refused::unless(meridional >= MERIDIAN_SCALE - 1.0e-12, "scale above 0.9996 off the central meridian"),
        }
    })?;
    Ok(digest(found.iter().flat_map(|factors| [factors.meridional_scale, factors.elevation_scale]).map(|scale| (scale.get::<ratio>() * 1.0e12).round().to_le_bytes())))
}
