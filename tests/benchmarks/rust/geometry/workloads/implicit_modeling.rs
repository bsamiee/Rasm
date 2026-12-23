use core::f64::consts::{PI, TAU};
use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;

use fidget::context::Tree;
use fidget::shapes::Sphere;
use itertools::{Itertools as _, iproduct};
use nalgebra::{Matrix3, Point3, Vector3};
use parry3d_f64::bounding_volume::{Aabb, BoundingVolume as _};
use parry3d_f64::math::Vector;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_implicit_modeling::domain::bounds;
use rasm_implicit_modeling::expressions::{Lattice, UnitCell, lattice};
use rasm_implicit_modeling::meshing::{Boundary, mesh};
use rasm_implicit_modeling::projection::project;
use rasm_implicit_modeling::sampling::sample;
use rasm_implicit_modeling::{Domain, Evaluation, Field, Shape};
use strum::{IntoStaticStr, VariantArray};

use super::{closed_euler, surface_area, volume_and_centroid};

// --- [VALUES] --------------------------------------------------------------------------

const CELL: f64 = 1.5;
const EXTENT: f64 = 1.5;
const RADIUS: f32 = 1.0;
const RESOLUTIONS: [u32; 2] = [16, 128];
const SHEET: f32 = 0.3;

const EVALUATION: Evaluation<'static> = Evaluation { batch: NonZero::new(4_096).unwrap(), .. };
const GRADIENT_TOLERANCE: f64 = 1.0e-4;
const SLACK: f64 = 1.0e-5;
const TOLERANCE: f64 = 1.0e-5;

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
            Self::Sphere => Sphere { center: 0.0.into(), radius: RADIUS }.into(),
            Self::Lattice => lattice(Lattice::Gyroid, must(UnitCell::new(Matrix3::from_diagonal_element(CELL)).ok_or("degenerate unit cell"))),
        }
    }
}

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
    inside: Aabb,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn gyroid(point: &Point3<f64>) -> (f64, Vector3<f64>) {
    let wave = TAU / CELL;
    let [(sx, cx), (sy, cy), (sz, cz)] = <[f64; 3]>::from(point.coords * wave).map(f64::sin_cos);
    (sx.mul_add(cy, sy.mul_add(cz, sz * cx)), Vector3::new(cx.mul_add(cy, -sz * sx), cy.mul_add(cz, -sx * sy), cz.mul_add(cx, -sy * sz)) * wave)
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn shape(tree: Tree) -> Shape { Shape::from(Field { origin: Point3::origin(), tree }) }

fn domain() -> Domain { must(Domain::new(RangeInclusive { start: Point3::from([-EXTENT; 3]), last: Point3::from([EXTENT; 3]) }).ok_or("degenerate domain")) }

fn lattice_points(resolution: u32) -> impl Iterator<Item = Point3<f64>> {
    let spacing = spacing(resolution);
    let axis = (0..resolution).map(move |index| (f64::from(index) + 0.5).mul_add(spacing, -EXTENT));
    iproduct!(axis.clone(), axis.clone(), axis).map(|(x, y, z)| Point3::new(x, y, z))
}

fn spacing(resolution: u32) -> f64 { 2.0 * EXTENT / f64::from(resolution) }

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Body::VARIANTS, RESOLUTIONS),
        |(&body, resolution)| Id::new("sdf-sample", body.into(), Size::new(u64::from(resolution).pow(3), "samples")),
        |(&body, resolution)| {
            let field: fn(&Point3<f64>) -> (f64, Vector3<f64>) = match body {
                Body::Sphere => |point| (point.coords.norm() - f64::from(RADIUS), point.coords.normalize()),
                Body::Lattice => gyroid,
            };
            let points = lattice_points(resolution).collect_vec();
            Samples { shape: shape(body.tree()), expected: points.iter().map(field).collect(), points }
        },
        |input| sample::<(f64, Vector3<f64>)>(&input.shape, &EVALUATION, &input.points),
        |input, output| {
            let values = output.as_ref().or_refuse("sampling refused")?;
            Refused::equal(values.len(), input.expected.len(), "one sample per point")?;
            let interior = iter::zip(values, &input.expected)
                .map(|(&(value, gradient), &(expected, slope))| {
                    Refused::near(value, expected, 1.0e-5, "sampled distance against the analytic field")?;
                    Refused::near((gradient - slope).norm(), 0.0, GRADIENT_TOLERANCE, "sampled gradient against the analytic field")?;
                    Ok(u64::from(value < 0.0))
                })
                .sum::<Result<u64, Refused>>()?;
            Ok(digest([interior.to_le_bytes()]))
        },
    )
    .map(Case::pooled)
    .chain(
        Case::new(
            iproduct!(Body::VARIANTS, RESOLUTIONS),
            |(&body, resolution)| Id::new("dual-contour", body.into(), Size::new(u64::from(resolution).pow(3), "cells")),
            |(&body, resolution)| Contouring { shape: shape(body.tree()), body, spacing: spacing(resolution), domain: domain() },
            |input| {
                mesh(
                    &input.shape,
                    &EVALUATION,
                    input.spacing,
                    match input.body {
                        Body::Sphere => Boundary::Open,
                        Body::Lattice => Boundary::Capped,
                    },
                    input.domain,
                )
            },
            |input, output| {
                let surface = output.as_ref().or_refuse("dual contouring refused")?.as_ref().or_refuse("dual contouring found no surface")?;
                let euler = closed_euler(&surface.mesh, &[])?;
                Refused::equal(surface.gradients.len(), surface.mesh.vertices().len(), "one gradient per vertex")?;
                let (volume, centroid) = volume_and_centroid(&surface.mesh);
                let cube = (2.0 * EXTENT).powi(3);
                let radial = match input.body {
                    Body::Sphere => {
                        Refused::equal(euler, 2, "sphere Euler characteristic")?;
                        let radius = f64::from(RADIUS);
                        Refused::near(volume, 4.0 / 3.0 * PI * radius.powi(3), input.spacing, "sphere volume")?;
                        Refused::near(centroid.length(), 0.0, input.spacing, "sphere centroid")?;
                        Refused::near(surface_area(&surface.mesh), 4.0 * PI * radius.powi(2), 4.0 * input.spacing, "sphere area")?;
                        surface.mesh.vertices()
                    }
                    Body::Lattice => {
                        Refused::near(volume, cube / 2.0, cube * input.spacing / 4.0, "capped gyroid network volume, half the cube by inversion symmetry")?;
                        &[]
                    }
                };
                iter::zip(radial, &surface.gradients).try_for_each(|(vertex, gradient)| {
                    let position = Vector3::new(vertex.x, vertex.y, vertex.z);
                    Refused::near(position.norm(), f64::from(RADIUS), input.spacing, "vertex radius")?;
                    Refused::near((position.normalize() - gradient).norm(), 0.0, GRADIENT_TOLERANCE, "vertex gradient against the radial direction")
                })?;
                Ok(digest([euler, surface.mesh.vertices().len().cast_signed(), surface.mesh.indices().len().cast_signed()].map(isize::to_le_bytes)))
            },
        )
        .map(Case::pooled),
    )
    .chain(Case::new(
        RESOLUTIONS,
        |resolution| Id::new("interval-bounds", "lattice", Size::new(u64::from(resolution).pow(3), "cells")),
        |resolution| Enclosure {
            shape: shape((Body::Lattice.tree().abs() - SHEET).max(Body::Sphere.tree())),
            size: spacing(resolution),
            search: domain(),
            inside: Aabb::from_points(
                lattice_points(64).filter(|point| (gyroid(point).0.abs() - f64::from(SHEET)).max(point.coords.norm() - f64::from(RADIUS)) < -1.0e-4).map(|point| Vector::from(point.coords)),
            ),
        },
        |input| bounds(&input.shape, &EVALUATION, input.size, input.search),
        |input, output| {
            let RangeInclusive { start, last }: RangeInclusive<Point3<f64>> = (*output.as_ref().or_refuse("bounds refused")?.as_ref().or_refuse("bounds found no surface")?).into();
            let limit = f64::from(RADIUS) + input.size + SLACK;
            let measured = Aabb::new(Vector::from(start.coords), Vector::from(last.coords));
            Refused::unless(Aabb::from_half_extents(Vector::ZERO, Vector::splat(limit)).contains(&measured), "bounds reach past the clipping sphere by more than one cell")?;
            Refused::unless(measured.loosened(SLACK).contains(&input.inside), "bounds exclude an inside sample")?;
            Ok(digest(iter::chain(start.iter(), last.iter()).map(|bound| bound.to_bits().to_le_bytes())))
        },
    ))
    .chain(
        Case::new(
            [1_000_u32, 100_000],
            |count| Id::new("surface-project", "lattice", Size::new(u64::from(count), "points")),
            |count| {
                let mut rng = ChaCha8Rng::seed_from_u64(42);
                let points = iter::repeat_with(|| Point3::from([(); 3].map(|()| rng.random_range(-EXTENT..EXTENT)))).take(count.strict_cast::<usize>()).collect_vec();
                (shape(Body::Lattice.tree()), points)
            },
            |(shape, points)| project(shape, &EVALUATION, TOLERANCE, const { NonZero::new(32).unwrap() }, points),
            |(_, points), output| {
                let projected = output.as_ref().or_refuse("projection refused")?;
                Refused::equal(projected.len(), points.len(), "one answer per point")?;
                let count = projected.iter().flatten().count();
                Refused::unless(count * 10 >= projected.len() * 9, "fewer than nine in ten points reached the surface")?;
                projected.iter().flatten().try_for_each(|point| Refused::near(gyroid(point).0, 0.0, 2.0 * TOLERANCE, "gyroid residual at a projected point"))?;
                Ok(digest([count.strict_cast::<u64>().to_le_bytes()]))
            },
        )
        .map(Case::pooled),
    )
}
