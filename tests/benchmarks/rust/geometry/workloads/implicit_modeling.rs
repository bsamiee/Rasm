use core::f64::consts::{PI, TAU};
use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;

use fidget::context::Tree;
use itertools::{Itertools as _, iproduct};
use nalgebra::{Matrix3, Point3, Vector3};
use parry3d_f64::mass_properties::details::trimesh_signed_volume_and_center_of_mass;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_implicit_modeling::{Boundary, Domain, Evaluation, Field, ImplicitError, Lattice, Shape, Surface, UnitCell, bounds, lattice, mesh, project, sample};
use strum::{IntoStaticStr, VariantArray};

use super::{closed_euler, enclosed_volume, surface_area};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Body {
    Sphere,
    Lattice,
}

impl Body {
    fn tree(self) -> Tree {
        match self {
            Self::Sphere => ball(1.0),
            Self::Lattice => gyroid_tree(),
        }
    }

    fn field(self, point: &Point3<f64>) -> (f64, Vector3<f64>) {
        match self {
            Self::Sphere => (point.coords.norm() - 1.0, point.coords.normalize()),
            Self::Lattice => gyroid(point),
        }
    }

    const fn boundary(self) -> Boundary {
        match self {
            Self::Sphere => Boundary::Open,
            Self::Lattice => Boundary::Capped,
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const RESOLUTIONS: [u32; 2] = [16, 128];
const PROBES: [u32; 2] = [1_000, 100_000];
const EXTENT: f64 = 1.5;
const CELL: f64 = 1.5;
const SHEET: f32 = 0.3;
const RADIUS: f32 = 1.0;
const GRID: u32 = 64;
const SLACK: f64 = 1.0e-5;
const MARGIN: f64 = 1.0e-4;
const TOLERANCE: f64 = 1.0e-5;
const VALUE_TOLERANCE: f64 = 1.0e-5;
const GRADIENT_TOLERANCE: f64 = 1.0e-4;
const STEPS: NonZero<u32> = NonZero::new(32).unwrap();
const SEED: u64 = 42;
const EVALUATION: Evaluation<'static> = Evaluation { batch: NonZero::new(4_096).unwrap(), .. };

// --- [MODELS] --------------------------------------------------------------------------

struct Samples {
    shape: Shape,
    expected: Vec<(f64, Vector3<f64>)>,
    points: Vec<Point3<f64>>,
}

struct Contouring {
    shape: Shape,
    body: Body,
    spacing: f64,
    domain: Domain,
}

struct Enclosure {
    shape: Shape,
    size: f64,
    search: Domain,
    inside: Vec<Point3<f64>>,
}

struct Probes {
    shape: Shape,
    points: Vec<Point3<f64>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn ball(radius: f32) -> Tree {
    let (x, y, z) = Tree::axes();
    (x.square() + y.square() + z.square()).sqrt() - radius
}

fn gyroid_tree() -> Tree { lattice(Lattice::Gyroid, must(UnitCell::new(Matrix3::from_diagonal_element(CELL)).ok_or("degenerate unit cell"))) }

fn gyroid(point: &Point3<f64>) -> (f64, Vector3<f64>) {
    let wave = TAU / CELL;
    let [(sx, cx), (sy, cy), (sz, cz)] = <[f64; 3]>::from(point.coords * wave).map(f64::sin_cos);
    (sx.mul_add(cy, sy.mul_add(cz, sz * cx)), Vector3::new(cx.mul_add(cy, -sz * sx), cy.mul_add(cz, -sx * sy), cz.mul_add(cx, -sy * sz)) * wave)
}

fn sheet(point: &Point3<f64>) -> f64 { (gyroid(point).0.abs() - f64::from(SHEET)).max(point.coords.norm() - f64::from(RADIUS)) }

fn shape(tree: Tree) -> Shape { Shape::from(Field { origin: Point3::origin(), tree }) }

fn domain() -> Domain { must(Domain::new(RangeInclusive { start: Point3::from([-EXTENT; 3]), last: Point3::from([EXTENT; 3]) }).ok_or("degenerate domain")) }

fn lattice_points(resolution: u32) -> Vec<Point3<f64>> {
    let spacing = 2.0 * EXTENT / f64::from(resolution);
    iproduct!(0..resolution, 0..resolution, 0..resolution).map(|(x, y, z)| Point3::new(x, y, z).map(|index| (f64::from(index) + 0.5).mul_add(spacing, -EXTENT))).collect()
}

fn samples(body: Body, resolution: u32) -> Samples {
    let points = lattice_points(resolution);
    Samples { shape: shape(body.tree()), expected: points.iter().map(|point| body.field(point)).collect(), points }
}

fn enclosure(resolution: u32) -> Enclosure {
    Enclosure {
        shape: shape((gyroid_tree().abs() - SHEET).max(ball(RADIUS))),
        size: 2.0 * EXTENT / f64::from(resolution),
        search: domain(),
        inside: lattice_points(GRID).into_iter().filter(|point| sheet(point) < -MARGIN).collect(),
    }
}

fn probes(count: u32) -> Probes {
    let mut rng = ChaCha8Rng::seed_from_u64(SEED);
    Probes {
        shape: shape(gyroid_tree()),
        points: iter::repeat_with(|| Point3::from(Vector3::from_fn(|_, _| rng.random_range(-EXTENT..EXTENT)))).take(count.strict_cast::<usize>()).collect(),
    }
}

fn checked_samples(input: &Samples, output: &Result<Vec<(f64, Vector3<f64>)>, ImplicitError>) -> Result<u64, Refused> {
    let values = output.as_ref().or_refuse("sampling refused")?;
    Refused::equal(values.len(), input.expected.len(), "one sample per point")?;
    iter::zip(values, &input.expected).try_for_each(|((value, gradient), (expected, slope))| {
        Refused::near(*value, *expected, VALUE_TOLERANCE, "sampled distance against the analytic field")?;
        Refused::near((gradient - slope).norm(), 0.0, GRADIENT_TOLERANCE, "sampled gradient against the analytic field")
    })?;
    Ok(digest([values.iter().filter(|(value, _)| *value < 0.0).count().strict_cast::<u64>().to_le_bytes()]))
}

fn checked_contour(input: &Contouring, output: &Result<Option<Surface>, ImplicitError>) -> Result<u64, Refused> {
    let surface = output.as_ref().or_refuse("dual contouring refused")?.as_ref().or_refuse("dual contouring found no surface")?;
    let euler = closed_euler(&surface.mesh)?;
    Refused::equal(surface.gradients.len(), surface.mesh.vertices().len(), "one gradient per vertex")?;
    let (volume, centroid) = (enclosed_volume(&surface.mesh), trimesh_signed_volume_and_center_of_mass(surface.mesh.vertices(), surface.mesh.indices()).1);
    let cube = (2.0 * EXTENT).powi(3);
    match input.body {
        Body::Sphere => {
            Refused::equal(euler, 2, "sphere Euler characteristic")?;
            Refused::near(volume, 4.0 / 3.0 * PI, input.spacing, "sphere volume")?;
            Refused::near(centroid.length(), 0.0, input.spacing, "sphere centroid")?;
            Refused::near(surface_area(&surface.mesh), 4.0 * PI, 4.0 * input.spacing, "sphere area")?;
            iter::zip(surface.mesh.vertices(), &surface.gradients).try_for_each(|(vertex, gradient)| {
                let position = Vector3::new(vertex.x, vertex.y, vertex.z);
                Refused::near(position.norm(), 1.0, input.spacing, "vertex radius")?;
                Refused::near((position.normalize() - gradient).norm(), 0.0, GRADIENT_TOLERANCE, "vertex gradient against the radial direction")
            })
        }
        Body::Lattice => Refused::near(volume, cube / 2.0, cube * input.spacing / 4.0, "capped gyroid network volume, half the cube by inversion symmetry"),
    }?;
    Ok(digest([euler, surface.mesh.vertices().len().cast_signed(), surface.mesh.indices().len().cast_signed()].map(isize::to_le_bytes)))
}

fn checked_enclosure(input: &Enclosure, output: &Result<Option<Domain>, ImplicitError>) -> Result<u64, Refused> {
    let RangeInclusive { start, last }: RangeInclusive<Point3<f64>> = (*output.as_ref().or_refuse("bounds refused")?.as_ref().or_refuse("bounds found no surface")?).into();
    let limit = f64::from(RADIUS) + input.size + SLACK;
    Refused::unless((0..3).all(|axis| -limit <= start[axis] && last[axis] <= limit), "bounds reach past the clipping sphere by more than one cell")?;
    Refused::unless(input.inside.iter().all(|point| (0..3).all(|axis| (start[axis] - SLACK..=last[axis] + SLACK).contains(&point[axis]))), "bounds exclude an inside sample")?;
    Ok(digest(iter::chain(start.iter(), last.iter()).map(|bound| bound.to_bits().to_le_bytes())))
}

fn checked_projection(input: &Probes, output: &Result<Vec<Option<Point3<f64>>>, ImplicitError>) -> Result<u64, Refused> {
    let projected = output.as_ref().or_refuse("projection refused")?;
    Refused::equal(projected.len(), input.points.len(), "one answer per point")?;
    let settled = projected.iter().flatten().collect_vec();
    Refused::unless(settled.len() * 10 >= projected.len() * 9, "fewer than nine in ten points reached the surface")?;
    settled.iter().try_for_each(|point| Refused::near(gyroid(point).0, 0.0, 2.0 * TOLERANCE, "gyroid residual at a projected point"))?;
    Ok(digest([settled.len().strict_cast::<u64>().to_le_bytes()]))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let sampled = iproduct!(Body::VARIANTS, RESOLUTIONS).map(|(&body, resolution)| {
        let count = u64::from(resolution).pow(3);
        Case::new(
            Id::new("sdf-sample", body.into(), Size::new(count, "samples")),
            Throughput::Elements(count),
            move || samples(body, resolution),
            |input| sample::<(f64, Vector3<f64>)>(&input.shape, &EVALUATION, &input.points),
            checked_samples,
        )
        .pooled()
    });
    let contoured = iproduct!(Body::VARIANTS, RESOLUTIONS).map(|(&body, resolution)| {
        let count = u64::from(resolution).pow(3);
        Case::new(
            Id::new("dual-contour", body.into(), Size::new(count, "cells")),
            Throughput::Elements(count),
            move || Contouring { shape: shape(body.tree()), body, spacing: 2.0 * EXTENT / f64::from(resolution), domain: domain() },
            |input| mesh(&input.shape, &EVALUATION, input.spacing, input.body.boundary(), input.domain),
            checked_contour,
        )
        .pooled()
    });
    let enclosed = RESOLUTIONS.into_iter().map(|resolution| {
        let count = u64::from(resolution).pow(3);
        Case::new(
            Id::new("interval-bounds", "lattice", Size::new(count, "cells")),
            Throughput::Elements(count),
            move || enclosure(resolution),
            |input| bounds(&input.shape, &EVALUATION, input.size, input.search),
            checked_enclosure,
        )
        .concurrent()
    });
    let projected = PROBES.into_iter().map(|count| {
        Case::new(
            Id::new("surface-project", "lattice", Size::new(u64::from(count), "points")),
            Throughput::Elements(u64::from(count)),
            move || probes(count),
            |input| project(&input.shape, &EVALUATION, TOLERANCE, STEPS, &input.points),
            checked_projection,
        )
        .pooled()
    });
    sampled.chain(contoured).chain(enclosed).chain(projected)
}
