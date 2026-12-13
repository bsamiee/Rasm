use core::f64::consts::{PI, TAU};
use core::iter;

use bounded_integer::BoundedU16;
use itertools::{Itertools as _, iproduct};
use manifold_rust::types::{Error, OpType};
use meshopt::SimplifyVertex;
use nalgebra::{Affine3, Isometry3, Point2, Point3, Translation3};
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_mesh::{
    Contour, Csg, Curvature, Extrusion, Import, MeshError, Minkowski, Operation, Reduction, Refinement, Smoothing, Solid, boolean, contours, curvature, decompose, export, minkowski, reduce, refine,
    segments, transform,
};
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

use super::{closed_euler, enclosed_volume, surface_area};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Placement {
    Overlap,
    Coplanar,
    Sliver,
}

impl Placement {
    const fn arrangement(self) -> ([f64; 3], OpType, f64, f64) {
        match self {
            Self::Overlap => ([1.0, 1.0, 1.0], OpType::Add, 15.0, 42.0),
            Self::Coplanar => ([1.0, 0.0, 0.0], OpType::Add, 12.0, 32.0),
            Self::Sliver => ([1.9999, 0.0, 0.0], OpType::Intersect, 0.0004, 8.0008),
        }
    }

    fn boolean(self, divisions: u16) -> Boolean {
        let (offset, operation, volume, area) = self.arrangement();
        let base = divided(&cuboid([2.0; 3]), divisions);
        let shifted = placed(&base, offset);
        Boolean { csg: Csg::op(operation, [Csg::leaf(base), Csg::leaf(shifted)]), volume, area }
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Tessellation {
    Sphere,
    OpenSeam,
}

impl Tessellation {
    const fn seam(self) -> Option<f64> {
        match self {
            Self::Sphere => None,
            Self::OpenSeam => Some(SEAM),
        }
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Body {
    Convex,
    Concave,
}

impl Body {
    const fn profile(self) -> &'static [[f64; 2]] {
        match self {
            Self::Convex => &[[0.0, 0.0], [2.0, 0.0], [2.0, 1.5], [0.0, 1.5]],
            Self::Concave => &[[0.0, 0.0], [2.0, 0.0], [2.0, 1.0], [1.0, 1.0], [1.0, 2.0], [0.0, 2.0]],
        }
    }

    const fn faces(self) -> u64 {
        match self {
            Self::Convex => 12,
            Self::Concave => 20,
        }
    }

    const fn volume(self) -> f64 {
        let grown = 1.0 + TOOL;
        match self {
            Self::Convex => (2.0 + TOOL) * (1.5 + TOOL) * grown,
            Self::Concave => 2.0 * (2.0 + TOOL) * grown * grown - grown * grown * grown,
        }
    }

    fn dilation(self, divisions: u16) -> Dilation { Dilation { solid: divided(&prism(self.profile(), 1.0), divisions), tool: cuboid([TOOL; 3]), volume: self.volume() } }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIVISIONS: [u16; 2] = [9, 64];
const SPHERES: [[u32; 2]; 2] = [[50, 50], [500, 500]];
const DECIMATED: [[u32; 2]; 2] = [[125, 200], [500, 500]];
const REFINEMENTS: [u16; 2] = [2, 20];
const PLANES: [u32; 2] = [10, 200];
const HOLLOWS: [u32; 2] = [2, 16];
const COARSE: [u32; 2] = [25, 25];
const SECTIONED: [u32; 2] = [125, 200];
const SEAM: f64 = 1.0e-3;
const TOOL: f64 = 0.5;
const OUTER: f64 = 6.0;
const CAVITY: f64 = 4.0;
const PITCH: f64 = 8.0;
const REDUCTION: u64 = 10;
const EPSILON: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-9);

// --- [MODELS] --------------------------------------------------------------------------

struct Boolean {
    csg: Csg,
    volume: f64,
    area: f64,
}

struct Imported {
    mesh: TriMesh,
    tessellation: Tessellation,
    volume: f64,
    area: f64,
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

struct Cuts {
    mesh: TriMesh,
    planes: Vec<Isometry3<f64>>,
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
    let azimuth = |column: u32| seam.filter(|_| column == longitude).map_or(TAU * f64::from(column) / f64::from(longitude), |gap| TAU - gap);
    let next = |column: u32| match seam {
        Some(_) => column + 1,
        None => (column + 1) % longitude,
    };
    let index = |ring: u32, column: u32| 1 + ring * columns + column;
    let pole = |height| Vector::new(0.0, 0.0, height);
    let vertices = iter::once(pole(1.0))
        .chain((1..=rings).flat_map(|ring| {
            let (sin_polar, cos_polar) = (PI * f64::from(ring) / f64::from(rings + 1)).sin_cos();
            (0..columns).map(move |column| {
                let (sin_azimuth, cos_azimuth) = azimuth(column).sin_cos();
                Vector::new(sin_polar * cos_azimuth, sin_polar * sin_azimuth, cos_polar)
            })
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
    must(must(transform(solid, &Affine3::from_matrix_unchecked(Translation3::new(x, y, z).to_homogeneous()), None)).ok_or("placed solid collapsed"))
}

fn divided(solid: &Solid, divisions: u16) -> Solid {
    let count = must(BoundedU16::new(divisions).ok_or("refinement below two divisions"));
    must(must(refine(solid, Refinement::Divisions(count, None), None)).ok_or("refined solid collapsed"))
}

fn hollows(side: u32) -> Shells {
    let cells = iproduct!(0..side, 0..side).map(|(x, y)| [f64::from(x) * PITCH, f64::from(y) * PITCH, 0.0]).collect_vec();
    let (outer, cavity) = (cuboid([OUTER; 3]), placed(&cuboid([CAVITY; 3]), [(OUTER - CAVITY) / 2.0; 3]));
    let csg = Csg::op(
        OpType::Subtract,
        iter::once(Csg::op(OpType::Add, cells.iter().map(|&corner| Csg::leaf(placed(&outer, corner))))).chain(cells.iter().map(|&corner| Csg::leaf(placed(&cavity, corner)))),
    );
    Shells { solid: must(must(boolean(&csg, None, None)).ok_or("hollow lattice collapsed")), bodies: cells.len(), volume: OUTER.powi(3) - CAVITY.powi(3) }
}

fn heights(count: u32) -> Vec<f64> { (0..count).map(|index| (f64::from(index) + 0.387).mul_add(1.6 / f64::from(count), -0.8)).collect() }

fn closed(solid: &Solid) -> Result<(f64, f64, isize), Refused> {
    let (mesh, _) = export(solid).or_refuse("export refused")?;
    closed_euler(&mesh).map(|euler| (enclosed_volume(&mesh), surface_area(&mesh), euler))
}

fn produced(solid: &Result<Option<Solid>, MeshError>, fact: &'static str) -> Result<(f64, f64, isize), Refused> {
    closed(solid.as_ref().or_refuse(fact)?.as_ref().or_refuse("result collapsed to no solid")?)
}

fn checked_import(input: &Imported, output: &Result<Option<Solid>, MeshError>) -> Result<u64, Refused> {
    match (input.tessellation, output) {
        (Tessellation::Sphere, Ok(Some(solid))) => {
            let (volume, area, euler) = closed(solid)?;
            Refused::near(volume, input.volume, 1.0e-9, "imported volume against the source mesh")?;
            Refused::near(area, input.area, 1.0e-9, "imported area against the source mesh")?;
            Refused::equal(euler, 2, "imported Euler characteristic")?;
            Ok(digest([euler.to_le_bytes()]))
        }
        (Tessellation::OpenSeam, Err(MeshError::Kernel { operation: Operation::Import, status: Error::NotManifold })) => {
            Ok(digest([input.mesh.indices().len().strict_cast::<u64>().to_le_bytes()]))
        }
        (Tessellation::Sphere, Ok(None)) => Err(Refused::from("closed sphere imported as no solid")),
        (Tessellation::OpenSeam, Ok(_)) => Err(Refused::from("open seam imported as a solid")),
        (Tessellation::Sphere | Tessellation::OpenSeam, Err(error)) => Err(Refused::from(format!("import refused as {error}"))),
    }
}

fn checked_reduction(input: &Decimation, output: &Result<Option<(TriMesh, f64)>, MeshError>) -> Result<u64, Refused> {
    let (mesh, error) = output.as_ref().or_refuse("reduction refused")?.as_ref().or_refuse("reduction collapsed")?;
    let count = mesh.indices().len();
    Refused::unless((input.triangles - input.triangles / 500..=input.triangles).contains(&count), "reduced triangle count misses its target")?;
    Refused::unless((0.0..0.02).contains(error), "reduction error exceeds the sphere's chord deviation")?;
    Refused::near(surface_area(mesh), 4.0 * PI, 0.1, "reduced sphere area")?;
    Refused::equal(closed_euler(mesh)?, 2, "reduced sphere Euler characteristic")?;
    Ok(digest([count.strict_cast::<u64>().to_le_bytes()]))
}

fn checked_refinement(input: &Subdivision, output: &Result<Option<Solid>, MeshError>) -> Result<u64, Refused> {
    let (mesh, _) = export(output.as_ref().or_refuse("refinement refused")?.as_ref().or_refuse("refinement collapsed")?).or_refuse("export refused")?;
    Refused::equal(mesh.indices().len(), input.faces, "refined face count")?;
    Refused::equal(closed_euler(&mesh)?, 2, "refined Euler characteristic")?;
    Refused::unless((surface_area(&mesh) - 4.0 * PI).abs() < input.deficit, "smoothed refinement area moves away from the sphere's")?;
    Ok(digest([mesh.indices().len().strict_cast::<u64>().to_le_bytes()]))
}

fn checked_sections(heights: &[f64], sections: &[Vec<Vec<Vec<Point2<f64>>>>]) -> Result<u64, Refused> {
    Refused::equal(sections.len(), heights.len(), "one section per plane")?;
    iter::zip(heights, sections)
        .map(|(&height, section)| {
            let ring = section.iter().exactly_one().ok().and_then(|polygon| polygon.iter().exactly_one().ok()).or_refuse("sphere section is one ring without holes")?;
            let radius = height.mul_add(-height, 1.0).sqrt();
            Refused::near(ring.iter().circular_array_windows().map(|[start, end]| (end - start).norm()).sum(), TAU * radius, 0.005, "section perimeter")?;
            Refused::unless(ring.iter().all(|point| (point.coords.norm() - radius).abs() <= 5.0e-4), "section vertex off the analytic circle")?;
            Ok(ring.len().strict_cast::<u64>().to_le_bytes())
        })
        .try_collect::<Vec<_>>()
        .map(digest)
}

fn checked_segments(heights: &[f64], sections: &[Vec<[Point2<f64>; 2]>]) -> Result<u64, Refused> {
    Refused::equal(sections.len(), heights.len(), "one segment set per plane")?;
    iter::zip(heights, sections)
        .map(|(&height, section)| {
            let radius = height.mul_add(-height, 1.0).sqrt();
            Refused::near(section.iter().map(|[start, end]| (end - start).norm()).sum(), TAU * radius, 0.005, "segment perimeter")?;
            Refused::unless(section.iter().all(|[start, end]| (end - start).norm() > 0.0), "section holds a collapsed segment")?;
            Refused::unless(section.iter().flatten().all(|endpoint| (endpoint.coords.norm() - radius).abs() <= 5.0e-4), "segment endpoint off the analytic circle")?;
            Refused::unless(
                section.iter().flatten().map(|point| [point.x, point.y].map(|value| ((value * 1.0e7).round() + 0.0).to_bits())).counts().values().all(|&degree| degree == 2),
                "segments leave the section loop open",
            )?;
            Ok(section.len().strict_cast::<u64>().to_le_bytes())
        })
        .try_collect::<Vec<_>>()
        .map(digest)
}

fn checked_curvature(output: &Result<(TriMesh, Vec<Curvature>), MeshError>) -> Result<u64, Refused> {
    let (mesh, values) = output.as_ref().or_refuse("curvature refused")?;
    Refused::equal(values.len(), mesh.vertices().len(), "one curvature per vertex")?;
    let shares = mesh
        .indices()
        .iter()
        .flat_map(|triangle| {
            let [first, second, third] = triangle.map(|index| Point3::from(mesh.vertices()[index.strict_cast::<usize>()]));
            let share = (second - first).cross(&(third - first)).norm() / 6.0;
            triangle.map(|index| (index, share))
        })
        .into_grouping_map()
        .sum();
    let weighted = (0_u32..).zip(values).map(|(index, value)| shares.get(&index).map(|&share| (share, value))).try_collect::<Vec<_>>().or_refuse("vertex outside every triangle")?;
    let total = weighted.iter().map(|&(share, _)| share).sum::<f64>();
    Refused::near(weighted.iter().map(|&(share, value)| share * value.gaussian).sum(), 4.0 * PI, 1.0e-6, "Gauss-Bonnet integral of Gaussian curvature")?;
    Refused::near(weighted.iter().map(|&(share, value)| share * value.mean).sum::<f64>() / total, 2.0, 0.05, "area-weighted sum of principal curvatures 2/r")?;
    Ok(digest([mesh.vertices().len().strict_cast::<u64>().to_le_bytes()]))
}

fn checked_decomposition(input: &Shells, output: &[Solid]) -> Result<u64, Refused> {
    Refused::equal(output.len(), input.bodies, "one solid per body")?;
    output.iter().try_for_each(|part| {
        let (volume, _, euler) = closed(part)?;
        Refused::near(volume, input.volume, 1.0e-8, "body volume net of its owned void")?;
        Refused::equal(euler, 4, "body and its owned void as two sphere shells")
    })?;
    Ok(digest([output.len().strict_cast::<u64>().to_le_bytes()]))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let booleans = iproduct!(Placement::VARIANTS, DIVISIONS).map(|(&placement, divisions)| {
        let triangles = 12 * u64::from(divisions).pow(2);
        Case::new(
            Id::new("mesh-boolean", placement.into(), Size::new(triangles, "triangles")),
            Throughput::Elements(triangles),
            move || placement.boolean(divisions),
            |input| boolean(&input.csg, None, None),
            |input, output| {
                let (volume, area, euler) = produced(output, "boolean refused")?;
                Refused::near(volume, input.volume, 1.0e-7, "boolean volume")?;
                Refused::near(area, input.area, 1.0e-7, "boolean area")?;
                Refused::equal(euler, 2, "boolean Euler characteristic")?;
                Ok(digest([euler.to_le_bytes()]))
            },
        )
        .pooled()
    });
    let imports = iproduct!(Tessellation::VARIANTS, SPHERES).map(|(&tessellation, tessellated)| {
        let count = faces(tessellated);
        Case::new(
            Id::new("mesh-import", tessellation.into(), Size::new(count, "faces")),
            Throughput::Elements(count),
            move || {
                let mesh = sphere(tessellated, tessellation.seam());
                let (volume, area) = (enclosed_volume(&mesh), surface_area(&mesh));
                Imported { mesh, tessellation, volume, area }
            },
            |input| Solid::new(&input.mesh, Import { .. }, None, None),
            checked_import,
        )
        .pooled()
    });
    let dilations = iproduct!(Body::VARIANTS, DIVISIONS).map(|(&body, divisions)| {
        let triangles = body.faces() * u64::from(divisions).pow(2);
        Case::new(
            Id::new("minkowski", body.into(), Size::new(triangles, "triangles")),
            Throughput::Elements(triangles),
            move || body.dilation(divisions),
            |input| minkowski(&input.solid, &input.tool, Minkowski::Sum, None, None),
            |input, output| {
                let (volume, _, euler) = produced(output, "Minkowski sum refused")?;
                Refused::near(volume, input.volume, 1.0e-8, "Minkowski sum volume against the Steiner polynomial of the cube")?;
                Refused::equal(euler, 2, "Minkowski sum Euler characteristic")?;
                Ok(digest([euler.to_le_bytes()]))
            },
        )
        .pooled()
    });
    let reductions = DECIMATED.into_iter().map(|tessellated| {
        let count = faces(tessellated);
        Case::new(
            Id::new("mesh-reduce", "sphere", Size::new(count, "faces")),
            Throughput::Elements(count),
            move || Decimation { mesh: sphere(tessellated, None), triangles: (count / REDUCTION).strict_cast::<usize>() },
            |input| reduce(Reduction { triangles: input.triangles, .. }, |_| SimplifyVertex::None, &input.mesh),
            checked_reduction,
        )
    });
    let refinements = REFINEMENTS.into_iter().map(|divisions| {
        let count = faces(COARSE) * u64::from(divisions).pow(2);
        Case::new(
            Id::new("mesh-refine", "sphere", Size::new(count, "faces")),
            Throughput::Elements(count),
            move || {
                let mesh = sphere(COARSE, None);
                Subdivision {
                    solid: imported(&mesh),
                    divisions: must(BoundedU16::new(divisions).ok_or("refinement below two divisions")),
                    faces: count.strict_cast::<usize>(),
                    deficit: (surface_area(&mesh) - 4.0 * PI).abs(),
                }
            },
            |input| refine(&input.solid, Refinement::Divisions(input.divisions, Some(Smoothing { .. })), None),
            checked_refinement,
        )
        .pooled()
    });
    let sections = PLANES.into_iter().map(|count| {
        Case::new(
            Id::new("mesh-section", "sphere", Size::new(u64::from(count), "planes")),
            Throughput::Elements(u64::from(count)),
            move || Sections { solid: imported(&sphere(SECTIONED, None)), heights: heights(count) },
            |input| contours(&input.solid, &Isometry3::identity(), input.heights.iter().map(|&height| Contour::Section { height })),
            |input, output| checked_sections(&input.heights, output),
        )
        .pooled()
    });
    let cuts = PLANES.into_iter().map(|count| {
        Case::new(
            Id::new("mesh-segments", "sphere", Size::new(u64::from(count), "planes")),
            Throughput::Elements(u64::from(count)),
            move || {
                let heights = heights(count);
                Cuts { mesh: sphere(SECTIONED, None), planes: heights.iter().map(|&height| Isometry3::translation(0.0, 0.0, height)).collect(), heights }
            },
            |input| input.planes.iter().map(|plane| segments(&input.mesh, plane, Some(EPSILON))).collect::<Vec<_>>(),
            |input, output| checked_segments(&input.heights, output),
        )
    });
    let curvatures = SPHERES.into_iter().map(|tessellated| {
        let count = faces(tessellated);
        Case::new(
            Id::new("curvature", "sphere", Size::new(count, "faces")),
            Throughput::Elements(count),
            move || imported(&sphere(tessellated, None)),
            curvature,
            |_, output| checked_curvature(output),
        )
        .pooled()
    });
    let decompositions = HOLLOWS.into_iter().map(|side| {
        let shells = 2 * u64::from(side).pow(2);
        Case::new(
            Id::new("shell-decompose", "nested-voids", Size::new(shells, "shells")),
            Throughput::Elements(shells),
            move || hollows(side),
            |input| decompose(&input.solid),
            |input, output| checked_decomposition(input, output),
        )
        .pooled()
    });
    booleans.chain(imports).chain(dilations).chain(reductions).chain(refinements).chain(sections).chain(cuts).chain(curvatures).chain(decompositions)
}
