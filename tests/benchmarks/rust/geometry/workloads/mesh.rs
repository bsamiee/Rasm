use core::f64::consts::{PI, TAU};
use core::iter;

use bounded_integer::BoundedU16;
use itertools::{Itertools as _, iproduct};
use manifold_rust::types::{Error, OpType};
use meshopt::SimplifyVertex;
use nalgebra::{Affine3, Isometry3, Point2, Translation3, Vector3};
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_mesh::csg::{Csg, Minkowski, minkowski};
use rasm_mesh::measures::curvature;
use rasm_mesh::reduction::{Reduced, Reduction, reduce};
use rasm_mesh::refinement::{Refinement, Smoothing, refine};
use rasm_mesh::sections::{Contour, contours};
use rasm_mesh::{Extrusion, Import, MeshError, Operation, Solid};
use strum::{IntoStaticStr, VariantArray};

use super::{closed_euler, surface_area, volume_and_centroid};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Placement {
    Overlap,
    Coplanar,
    Sliver,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Tessellation {
    Sphere,
    OpenSeam,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Body {
    Convex,
    Concave,
}

impl Body {
    const fn profile(self) -> (&'static [[f64; 2]], f64) {
        let grown = 1.0 + TOOL;
        match self {
            Self::Convex => (&[[0.0, 0.0], [2.0, 0.0], [2.0, 1.5], [0.0, 1.5]], (2.0 + TOOL) * (1.5 + TOOL) * grown),
            Self::Concave => (&[[0.0, 0.0], [2.0, 0.0], [2.0, 1.0], [1.0, 1.0], [1.0, 2.0], [0.0, 2.0]], (3.0 + TOOL) * grown * grown),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPHERE_AREA: f64 = 4.0 * PI;
const DIVISIONS: [u16; 2] = [6, 64];
const SPHERES: [[u32; 2]; 2] = [[50, 50], [500, 500]];
const COARSE: [u32; 2] = [25, 25];
const TOOL: f64 = 0.5;
const OUTER: f64 = 6.0;
const CAVITY: f64 = 4.0;
const PITCH: f64 = 8.0;

// --- [MODELS] --------------------------------------------------------------------------

struct Boolean {
    csg: Csg,
    volume: f64,
    area: f64,
}

struct Imported {
    mesh: TriMesh,
    reference: Option<(f64, f64)>,
}

struct Dilation {
    solid: Solid,
    tool: Solid,
    volume: f64,
}

struct Decimation {
    mesh: TriMesh,
    triangles: usize,
}

struct Subdivision {
    solid: Solid,
    divisions: BoundedU16<2, { u16::MAX }>,
    faces: usize,
    deficit: f64,
}

struct Sections {
    solid: Solid,
    heights: Vec<f64>,
}

struct Shells {
    solid: Solid,
    bodies: usize,
    volume: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn faces([rings, longitude]: [u32; 2]) -> u64 { 2 * u64::from(rings) * u64::from(longitude) }

fn sphere([rings, longitude]: [u32; 2], seam: Option<f64>) -> TriMesh {
    let columns = longitude + u32::from(seam.is_some());
    let azimuths = (0..columns).map(|column| seam.filter(|_| column == longitude).map_or_else(|| TAU * f64::from(column) / f64::from(longitude), |gap| TAU - gap).sin_cos()).collect_vec();
    let next = |column: u32| match seam {
        Some(_) => column + 1,
        None => (column + 1) % longitude,
    };
    let index = |ring: u32, column: u32| 1 + ring * columns + column;
    let pole = |height| Vector::new(0.0, 0.0, height);
    let vertices = iter::once(pole(1.0))
        .chain((1..=rings).flat_map(|ring| {
            let (sin_polar, cos_polar) = (PI * f64::from(ring) / f64::from(rings + 1)).sin_cos();
            azimuths.iter().map(move |&(sin_azimuth, cos_azimuth)| Vector::new(sin_polar * cos_azimuth, sin_polar * sin_azimuth, cos_polar))
        }))
        .chain(iter::once(pole(-1.0)))
        .collect();
    let top = (0..longitude).map(|column| [0, index(0, column), index(0, next(column))]);
    let sides = (0..rings - 1).flat_map(|ring| {
        (0..longitude).flat_map(move |column| {
            let [upper, next_upper, lower, next_lower] = [index(ring, column), index(ring, next(column)), index(ring + 1, column), index(ring + 1, next(column))];
            [[upper, lower, next_upper], [next_upper, lower, next_lower]]
        })
    });
    let bottom = (0..longitude).map(|column| [1 + rings * columns, index(rings - 1, next(column)), index(rings - 1, column)]);
    must(TriMesh::new(vertices, top.chain(sides).chain(bottom).collect()))
}

fn imported(mesh: &TriMesh) -> Solid { must(must(Solid::new(mesh, Import { .. }, None, None)).ok_or("sphere import collapsed")) }

fn prism(profile: &[[f64; 2]], height: f64) -> Solid {
    must(must(Solid::extrude([profile.iter().map(|&[x, y]| Point2::new(x, y))], height, Extrusion { .. }, None)).ok_or("prism extrusion collapsed"))
}

fn cuboid([width, depth, height]: [f64; 3]) -> Solid { prism(&[[0.0, 0.0], [width, 0.0], [width, depth], [0.0, depth]], height) }

fn placed(solid: &Solid, [x, y, z]: [f64; 3]) -> Solid {
    must(must(solid.transform(&Affine3::from_matrix_unchecked(Translation3::new(x, y, z).to_homogeneous()), None)).ok_or("placed solid collapsed"))
}

fn divided(solid: &Solid, divisions: u16) -> Solid {
    let count = must(BoundedU16::new(divisions).ok_or("refinement below two divisions"));
    must(must(refine(solid, Refinement::Divisions(count, None), None)).ok_or("refined solid collapsed"))
}

fn closed(solid: &Solid) -> Result<(TriMesh, isize), Refused> {
    let (mesh, _) = solid.export().or_refuse("export refused")?;
    closed_euler(&mesh, &[]).map(|euler| (mesh, euler))
}

fn produced(solid: &Result<Option<Solid>, MeshError>, fact: &'static str) -> Result<(TriMesh, isize), Refused> {
    closed(solid.as_ref().or_refuse(fact)?.as_ref().or_refuse("result collapsed to no solid")?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Placement::VARIANTS, DIVISIONS),
        |(&placement, divisions)| Id::new("mesh-boolean", placement.into(), Size::new(12 * u64::from(divisions).pow(2), "triangles")),
        |(&placement, divisions)| {
            let (offset, operation, volume, area) = match placement {
                Placement::Overlap => ([1.0, 1.0, 1.0], OpType::Add, 15.0, 42.0),
                Placement::Coplanar => ([1.0, 0.0, 0.0], OpType::Add, 12.0, 32.0),
                Placement::Sliver => ([1.9999, 0.0, 0.0], OpType::Intersect, 0.0004, 8.0008),
            };
            let base = divided(&cuboid([2.0; 3]), divisions);
            let shifted = placed(&base, offset);
            Boolean { csg: Csg::op(operation, [Csg::leaf(base), Csg::leaf(shifted)]), volume, area }
        },
        |input| input.csg.evaluate(None, None),
        |input, output| {
            let (mesh, euler) = produced(output, "boolean refused")?;
            Refused::near(volume_and_centroid(&mesh).0, input.volume, 1.0e-7, "boolean volume")?;
            Refused::near(surface_area(&mesh), input.area, 1.0e-7, "boolean area")?;
            Refused::equal(euler, 2, "boolean Euler characteristic")?;
            Ok(digest([euler.to_le_bytes()]))
        },
    )
    .map(Case::pooled)
    .chain(
        Case::new(
            iproduct!(Tessellation::VARIANTS, SPHERES),
            |(&tessellation, tessellated)| Id::new("mesh-import", tessellation.into(), Size::new(faces(tessellated), "faces")),
            |(&tessellation, tessellated)| {
                let seam = match tessellation {
                    Tessellation::Sphere => None,
                    Tessellation::OpenSeam => Some(1.0e-3),
                };
                let mesh = sphere(tessellated, seam);
                let reference = seam.is_none().then(|| (volume_and_centroid(&mesh).0, surface_area(&mesh)));
                Imported { mesh, reference }
            },
            |input| Solid::new(&input.mesh, Import { .. }, None, None),
            |input, output| match (input.reference, output) {
                (Some((expected_volume, expected_area)), Ok(Some(solid))) => {
                    let (mesh, euler) = closed(solid)?;
                    Refused::near(volume_and_centroid(&mesh).0, expected_volume, 1.0e-9, "imported volume against the source mesh")?;
                    Refused::near(surface_area(&mesh), expected_area, 1.0e-9, "imported area against the source mesh")?;
                    Refused::equal(euler, 2, "imported Euler characteristic")?;
                    Ok(digest([euler.to_le_bytes()]))
                }
                (None, Err(MeshError::Kernel { operation: Operation::Import, status: Error::NotManifold })) => Ok(digest([input.mesh.indices().len().strict_cast::<u64>().to_le_bytes()])),
                (Some(_), Ok(None)) => Err(Refused::from("closed sphere imported as no solid")),
                (None, Ok(_)) => Err(Refused::from("open seam imported as a solid")),
                (_, Err(error @ (MeshError::Kernel { .. } | MeshError::Invalid { .. } | MeshError::Mesh { .. }))) => Err(Refused::from(format!("import refused as {error}"))),
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            iproduct!(Body::VARIANTS, DIVISIONS),
            |(&body, divisions)| Id::new("minkowski", body.into(), Size::new(4 * (body.profile().0.len().strict_cast::<u64>() - 1) * u64::from(divisions).pow(2), "triangles")),
            |(&body, divisions)| {
                let (profile, volume) = body.profile();
                Dilation { solid: divided(&prism(profile, 1.0), divisions), tool: cuboid([TOOL; 3]), volume }
            },
            |input| minkowski(&input.solid, &input.tool, Minkowski::Sum, None, None),
            |input, output| {
                let (mesh, euler) = produced(output, "Minkowski sum refused")?;
                Refused::near(volume_and_centroid(&mesh).0, input.volume, 1.0e-8, "Minkowski sum volume against the Steiner polynomial of the cube")?;
                Refused::equal(euler, 2, "Minkowski sum Euler characteristic")?;
                Ok(digest([euler.to_le_bytes()]))
            },
        )
        .map(Case::pooled),
    )
    .chain(Case::new(
        [[125_u32, 200], [1_250, 2_000]],
        |tessellated| Id::new("mesh-reduce", "sphere", Size::new(faces(tessellated), "faces")),
        |tessellated| Decimation { mesh: sphere(tessellated, None), triangles: (faces(tessellated) / 10).strict_cast::<usize>() },
        |input| reduce(Reduction { triangles: input.triangles, .. }, |_| SimplifyVertex::None, &input.mesh),
        |input, output| {
            let Reduced { mesh, error, pinched } = output.as_ref().or_refuse("reduction refused")?.as_ref().or_refuse("reduction collapsed")?;
            let reduced = mesh.indices().len();
            Refused::unless((input.triangles - input.triangles / 500..=input.triangles).contains(&reduced), "reduced triangle count misses its target")?;
            Refused::unless((0.0..0.02).contains(error), "reduction error exceeds the sphere's chord deviation")?;
            Refused::near(surface_area(mesh), 4.0 * PI, 0.1, "reduced sphere area")?;
            Refused::equal(closed_euler(mesh, pinched)?, 2, "reduced sphere Euler characteristic")?;
            Ok(digest([reduced.strict_cast::<u64>().to_le_bytes()]))
        },
    ))
    .chain(
        Case::new(
            [2_u16, 20],
            |divisions| Id::new("mesh-refine", "sphere", Size::new(faces(COARSE) * u64::from(divisions).pow(2), "faces")),
            |divisions| {
                let mesh = sphere(COARSE, None);
                Subdivision {
                    solid: imported(&mesh),
                    divisions: must(BoundedU16::new(divisions).ok_or("refinement below two divisions")),
                    faces: (faces(COARSE) * u64::from(divisions).pow(2)).strict_cast::<usize>(),
                    deficit: (surface_area(&mesh) - SPHERE_AREA).abs(),
                }
            },
            |input| refine(&input.solid, Refinement::Divisions(input.divisions, Some(Smoothing { .. })), None),
            |input, output| {
                let (mesh, _) = output.as_ref().or_refuse("refinement refused")?.as_ref().or_refuse("refinement collapsed")?.export().or_refuse("export refused")?;
                Refused::equal(mesh.indices().len(), input.faces, "refined face count")?;
                Refused::equal(closed_euler(&mesh, &[])?, 2, "refined Euler characteristic")?;
                Refused::unless((surface_area(&mesh) - SPHERE_AREA).abs() < input.deficit, "smoothed refinement area moves away from the sphere's")?;
                Ok(digest([mesh.indices().len().strict_cast::<u64>().to_le_bytes()]))
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            [10_u32, 1_000],
            |count| Id::new("mesh-section", "sphere", Size::new(u64::from(count), "planes")),
            |count| Sections { solid: imported(&sphere([125, 200], None)), heights: (0..count).map(|index| (f64::from(index) + 0.387).mul_add(1.6 / f64::from(count), -0.8)).collect() },
            |input| contours(&input.solid, &Isometry3::identity(), input.heights.iter().map(|&height| Contour::Section { height })),
            |input, output| {
                Refused::equal(output.len(), input.heights.len(), "one section per plane")?;
                iter::zip(&input.heights, output)
                    .map(|(&height, section)| {
                        let ring = section.iter().exactly_one().ok().and_then(|body| body.iter().exactly_one().ok()).or_refuse("sphere section is one ring without holes")?;
                        let radius = height.mul_add(-height, 1.0).sqrt();
                        let perimeter = ring.iter().circular_array_windows().map(|[start, end]| (end - start).norm()).sum();
                        Refused::near(perimeter, TAU * radius, 0.005, "section perimeter")?;
                        Refused::unless(ring.iter().all(|point| (point.coords.norm() - radius).abs() <= 5.0e-4), "section vertex off the analytic circle")?;
                        Ok(ring.len().strict_cast::<u64>().to_le_bytes())
                    })
                    .collect::<Result<Vec<_>, _>>()
                    .map(digest)
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            SPHERES,
            |tessellated| Id::new("curvature", "sphere", Size::new(faces(tessellated), "faces")),
            |tessellated| imported(&sphere(tessellated, None)),
            curvature,
            |_, output| {
                let (mesh, values) = output.as_ref().or_refuse("curvature refused")?;
                Refused::equal(values.len(), mesh.vertices().len(), "one curvature per vertex")?;
                let mut shares = vec![None; values.len()];
                iter::zip(mesh.indices(), mesh.triangles()).for_each(|(&indices, triangle)| {
                    let share = triangle.area() / 3.0;
                    indices.into_iter().for_each(|index| *shares[index.strict_cast::<usize>()].get_or_insert(0.0) += share);
                });
                let totals = iter::zip(shares, values)
                    .map(|(share, value)| {
                        let share = share.or_refuse("vertex outside every triangle")?;
                        Ok(Vector3::new(share, share * value.gaussian, share * value.mean))
                    })
                    .sum::<Result<Vector3<f64>, Refused>>()?;
                Refused::near(totals.y, SPHERE_AREA, 1.0e-6, "Gauss-Bonnet integral of Gaussian curvature")?;
                Refused::near(totals.z / totals.x, 2.0, 0.05, "area-weighted sum of principal curvatures 2/r")?;
                Ok(digest([mesh.vertices().len().strict_cast::<u64>().to_le_bytes()]))
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            [2_u32, 20],
            |side| Id::new("shell-decompose", "nested-voids", Size::new(2 * u64::from(side).pow(2), "shells")),
            |side| {
                let cells = iproduct!(0..side, 0..side).map(|(x, y)| [f64::from(x) * PITCH, f64::from(y) * PITCH, 0.0]).collect_vec();
                let (outer, cavity) = (cuboid([OUTER; 3]), placed(&cuboid([CAVITY; 3]), [(OUTER - CAVITY) / 2.0; 3]));
                let csg = Csg::op(
                    OpType::Subtract,
                    iter::once(Csg::op(OpType::Add, cells.iter().map(|&corner| Csg::leaf(placed(&outer, corner))))).chain(cells.iter().map(|&corner| Csg::leaf(placed(&cavity, corner)))),
                );
                Shells { solid: must(must(csg.evaluate(None, None)).ok_or("hollow lattice collapsed")), bodies: cells.len(), volume: OUTER.powi(3) - CAVITY.powi(3) }
            },
            |input| input.solid.decompose(),
            |input, output| {
                Refused::equal(output.len(), input.bodies, "one solid per body")?;
                output.iter().try_for_each(|part| {
                    let (mesh, euler) = closed(part)?;
                    Refused::near(volume_and_centroid(&mesh).0, input.volume, 1.0e-8, "body volume net of its owned void")?;
                    Refused::equal(euler, 4, "body and its owned void as two sphere shells")
                })?;
                Ok(digest([output.len().strict_cast::<u64>().to_le_bytes()]))
            },
        )
        .map(Case::pooled),
    )
}
