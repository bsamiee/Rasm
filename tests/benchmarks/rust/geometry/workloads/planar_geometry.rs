use core::f64::consts::{PI, TAU};
use core::iter;

use cavalier_contours::polyline::{BooleanOp, PlineSource as _};
use itertools::{Either, Itertools as _, iproduct};
use nalgebra::{Point2, Vector2};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_planar_geometry::{Closure, PlanarError, Polyline, Region, Station, Triangulation, boolean, intersections, region, voronoi};
use spade::RefinementParameters;
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;
use typed_floats::tf64::{NonNaNFinite, StrictlyPositiveFinite};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Overlap {
    Convex,
    Overlapping,
}

impl Overlap {
    fn union(self, vertices: u32) -> Union {
        let count = f64::from(vertices);
        match self {
            Self::Convex => {
                let step = PI / count;
                let inradius = RADIUS * step.cos();
                let single = count / 2.0 * RADIUS.powi(2) * (2.0 * step).sin();
                let shared = 2.0 * count * inradius.powi(2) * (step / 2.0).tan();
                Union { left: closed(polygon(vertices, RADIUS, 0.0)), right: closed(polygon(vertices, RADIUS, step)), area: 2.0_f64.mul_add(single, -shared) }
            }
            Self::Overlapping => {
                let teeth = f64::from(vertices / 4);
                let single = teeth.mul_add(TEETH, 2.0_f64.mul_add(teeth, -1.0));
                let shared = 0.5 * (2.0_f64.mul_add(teeth, -1.5) + (teeth - 0.5) + teeth * (TEETH - 0.5));
                Union { left: closed(comb(vertices / 4, [0.0, 0.0])), right: closed(comb(vertices / 4, [0.5, 0.5])), area: 2.0_f64.mul_add(single, -shared) }
            }
        }
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Outline {
    Convex,
    AcuteSpikes,
}

impl Outline {
    fn footprint(self, vertices: u32) -> Vec<Point2<f64>> {
        let outer = f64::from(vertices) * 0.3;
        (0..vertices)
            .map(|index| {
                let radius = match self {
                    Self::AcuteSpikes if !index.is_multiple_of(2) => outer - SPIKE,
                    Self::Convex | Self::AcuteSpikes => outer,
                };
                let (sin, cos) = (TAU * f64::from(index) / f64::from(vertices)).sin_cos();
                Point2::new(radius * cos, radius * sin)
            })
            .collect()
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Density {
    Sparse,
    Dense,
}

impl Density {
    fn right(self, index: u32) -> f64 {
        match self {
            Self::Sparse => AMPLITUDE.mul_add((TAU * (f64::from(index) + 0.5) / PERIOD).cos(), zigzag(index)),
            Self::Dense => -zigzag(index),
        }
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Meshing {
    NestedHoles,
    Refined,
}

impl Meshing {
    fn refinement(self) -> Option<RefinementParameters<f64>> {
        match self {
            Self::NestedHoles => None,
            Self::Refined => Some(RefinementParameters::new().with_max_allowed_area(MAX_AREA)),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const VERTICES: [u32; 2] = [100, 10_000];
const SEGMENTS: [u32; 2] = [1_000, 100_000];
const ISLANDS: [u32; 2] = [3, 30];
const SITES: [u32; 2] = [100, 10_000];
const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-7);
const DISTANCE: NonNaNFinite = as_const!(NonNaNFinite, -0.02);
const RADIUS: f64 = 10.0;
const TEETH: f64 = 4.0;
const SPIKE: f64 = 8.0;
const AMPLITUDE: f64 = 2.5;
const PERIOD: f64 = 64.0;
const PITCH: f64 = 15.0;
const ANNULI: [[f64; 2]; 2] = [[5.0, 4.0], [2.0, 1.0]];
const PROBES: [Option<f64>; 4] = [Some(4.5), None, Some(1.5), None];
const PROBED: [f64; 4] = [4.5, 3.0, 1.5, 0.0];
const MAX_AREA: f64 = 0.25;
const SEED: u64 = 42;

// --- [MODELS] --------------------------------------------------------------------------

struct Union {
    left: Polyline<{ Closure::Closed }>,
    right: Polyline<{ Closure::Closed }>,
    area: f64,
}

struct Offset {
    footprint: Region,
    area: f64,
    slack: f64,
}

struct Crossing {
    left: Polyline<{ Closure::Open }>,
    right: Polyline<{ Closure::Open }>,
    expected: Vec<(Point2<f64>, f64)>,
}

struct Islands {
    boundary: Region,
    sites: Vec<Point2<f64>>,
    meshing: Meshing,
    refinement: Option<RefinementParameters<f64>>,
    grid: u32,
}

struct Cells {
    boundary: Region,
    sites: Vec<Point2<f64>>,
    area: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn closed(points: impl IntoIterator<Item = Point2<f64>>) -> Polyline<{ Closure::Closed }> { must(Polyline::new(points.into_iter().map(|point| (point, 0.0)), TOLERANCE)) }

fn open(points: impl IntoIterator<Item = Point2<f64>>) -> Polyline<{ Closure::Open }> { must(Polyline::new(points.into_iter().map(|point| (point, 0.0)), TOLERANCE)) }

fn polygon(vertices: u32, radius: f64, phase: f64) -> impl Iterator<Item = Point2<f64>> {
    (0..vertices).map(move |index| {
        let (sin, cos) = (TAU / f64::from(vertices)).mul_add(f64::from(index), phase).sin_cos();
        Point2::new(radius * cos, radius * sin)
    })
}

fn comb(teeth: u32, [dx, dy]: [f64; 2]) -> Vec<Point2<f64>> {
    let top = 1.0 + TEETH;
    [[0.0, 0.0], [f64::from(2 * teeth - 1), 0.0]]
        .into_iter()
        .chain((0..teeth).rev().flat_map(|tooth| {
            let left = f64::from(2 * tooth);
            [[left + 1.0, top], [left, top]].into_iter().chain((tooth > 0).then_some([[left, 1.0], [left - 1.0, 1.0]]).into_iter().flatten())
        }))
        .map(|[x, y]| Point2::new(x + dx, y + dy))
        .collect()
}

fn zigzag(index: u32) -> f64 { if index.is_multiple_of(2) { 1.0 } else { -1.0 } }

fn area(surface: &Region) -> f64 { iter::chain(&surface.shape.ccw_plines, &surface.shape.cw_plines).map(|ring| ring.polyline.area()).sum() }

fn offset(outline: Outline, vertices: u32) -> Offset {
    let (corners, growth) = (outline.footprint(vertices), -DISTANCE.get());
    let perimeter = corners.iter().circular_array_windows().map(|[first, second]| (second - first).norm()).sum::<f64>();
    let turns = corners
        .iter()
        .circular_array_windows()
        .map(|[previous, center, next]| {
            let (incoming, outgoing) = (center - previous, next - center);
            match incoming.perp(&outgoing).atan2(incoming.dot(&outgoing)) {
                convex @ 0.0.. => convex * 0.5,
                reflex => (reflex * 0.5).tan(),
            }
        })
        .sum::<f64>();
    let signed = corners.iter().circular_array_windows().map(|[first, second]| first.x.mul_add(second.y, -first.y * second.x)).sum::<f64>() * 0.5;
    Offset { footprint: Region::from(closed(corners)), area: growth.powi(2).mul_add(turns, growth.mul_add(perimeter, signed)), slack: TOLERANCE.get() * (2.0 * growth).mul_add(turns, perimeter) }
}

fn crossing(density: Density, segments: u32) -> Crossing {
    let spans = segments / 2;
    let lefts = (0..=spans).map(zigzag).collect_vec();
    let rights = (0..=spans).map(|index| density.right(index)).collect_vec();
    let expected = (0..spans)
        .zip(lefts.array_windows::<2>().zip(rights.array_windows::<2>()))
        .filter_map(|(index, ([left_start, left_end], [right_start, right_end]))| {
            let [before, after] = [right_start - left_start, right_end - left_end];
            (before * after < 0.0).then(|| {
                let along = f64::from(index) + before / (before - after);
                (Point2::new(along, (along - f64::from(index)).mul_add(left_end - left_start, *left_start)), along * 5.0_f64.sqrt())
            })
        })
        .collect();
    let line = |heights: &[f64]| open((0_u32..).zip(heights).map(|(index, &height)| Point2::new(f64::from(index), height)));
    Crossing { left: line(&lefts), right: line(&rights), expected }
}

fn islands(meshing: Meshing, grid: u32) -> Islands {
    let square = |center: Point2<f64>, half: f64| closed([[-half, -half], [half, -half], [half, half], [-half, half]].map(|corner| center + Vector2::from(corner)));
    let centers = iproduct!(0..grid, 0..grid).map(|(x, y)| Point2::new(f64::from(x) * PITCH, f64::from(y) * PITCH)).collect_vec();
    let boundary = must(Region::new(centers.iter().flat_map(|&center| ANNULI.map(|[outer, inner]| (square(center, outer), [square(center, inner)]))), TOLERANCE));
    let sites = centers.iter().flat_map(|center| PROBED.map(|offset| Point2::new(center.x + offset, center.y))).collect();
    Islands { boundary, sites, meshing, refinement: meshing.refinement(), grid }
}

fn cells(count: u32) -> Cells {
    let side = f64::from(count).sqrt();
    let square = |low: f64, high: f64| closed([[low, low], [high, low], [high, high], [low, high]].map(|[x, y]| Point2::new(x, y)));
    let mut rng = ChaCha8Rng::seed_from_u64(SEED);
    Cells {
        boundary: must(Region::new([(square(0.0, side), [square(side / 3.0, 2.0 * side / 3.0)])], TOLERANCE)),
        sites: iter::repeat_with(|| Point2::new(rng.random_range(0.0..side), rng.random_range(0.0..side))).take(count.strict_cast::<usize>()).collect(),
        area: side.powi(2) - (side / 3.0).powi(2),
    }
}

fn checked_union(input: &Union, output: &Result<Region, PlanarError>) -> Result<u64, Refused> {
    let united = output.as_ref().or_refuse("boolean refused")?;
    Refused::near(area(united), input.area, 1.0e-9 * input.area, "union area by inclusion and exclusion")?;
    Ok(digest([united.shape.ccw_plines.len(), united.shape.cw_plines.len()].map(|count| count.strict_cast::<u64>().to_le_bytes())))
}

fn checked_offset(input: &Offset, output: &Result<Region, PlanarError>) -> Result<u64, Refused> {
    let grown = output.as_ref().or_refuse("offset refused")?;
    let partitions = grown.polygons();
    let (_, holes) = partitions.iter().exactly_one().ok().or_refuse("small outward offset splits the footprint")?;
    Refused::unless(holes.is_empty(), "outward offset opened a hole")?;
    Refused::near(area(grown), input.area, input.slack, "offset area by the Steiner formula")?;
    Ok(digest([grown.shape.ccw_plines[0].polyline.vertex_count().strict_cast::<u64>().to_le_bytes()]))
}

fn checked_crossings(input: &Crossing, output: &[Either<Station<2>, [Station<2>; 2]>]) -> Result<u64, Refused> {
    Refused::equal(output.len(), input.expected.len(), "crossing count")?;
    iter::zip(output, &input.expected).try_for_each(|(contact, &(point, along))| match contact {
        Either::Left(Station { point: found, lengths: [length, _], .. }) => {
            Refused::near((found - point).norm(), 0.0, 1.0e-9, "crossing point")?;
            Refused::near(*length, along, 1.0e-9 * along.max(1.0), "arc length to the crossing along the left polyline")
        }
        Either::Right(_) => Err(Refused::from("zigzags reported an overlapping span")),
    })?;
    Ok(digest([output.len().strict_cast::<u64>().to_le_bytes()]))
}

fn checked_triangulation(input: &Islands, output: &Result<Triangulation, PlanarError>) -> Result<u64, Refused> {
    let triangulation = output.as_ref().or_refuse("triangulation refused")?;
    let (points, triangles, islands) = (&triangulation.vertices, &triangulation.triangles, input.grid.pow(2).strict_cast::<usize>());
    let area = triangles
        .iter()
        .map(|triangle| {
            let [first, second, third] = triangle.map(|index| points[index]);
            let center = Point2::from((first.coords + second.coords + third.coords) / 3.0);
            let reach = [center.x, center.y].map(|coordinate| (coordinate / PITCH).round().mul_add(-PITCH, coordinate).abs());
            Refused::unless(ANNULI.iter().any(|&[outer, inner]| (inner..=outer).contains(&reach[0].max(reach[1]))), "triangle inside a hole")?;
            Some((second - first).perp(&(third - first)) * 0.5).filter(|&area| area > 0.0).or_refuse("triangle not positively oriented")
        })
        .sum::<Result<f64, Refused>>()?;
    Refused::near(area, ANNULI.iter().map(|&[outer, inner]| 4.0 * outer.mul_add(outer, -inner * inner)).sum::<f64>() * islands as f64, 1.0e-6, "triangulated area")?;
    let edges = triangles.iter().flat_map(|&[first, second, third]| [[first, second], [second, third], [third, first]].map(|[from, to]| (from.min(to), from.max(to)))).unique().count();
    Refused::equal(points.len().cast_signed() - edges.cast_signed() + triangles.len().cast_signed(), 0, "Euler characteristic of the annuli")?;
    Refused::equal(triangulation.sites.len(), PROBES.len() * islands, "classified sites")?;
    Refused::unless(
        iter::zip(triangulation.sites.iter(), iproduct!(0..input.grid, 0..input.grid).flat_map(|(x, y)| PROBES.map(|offset| offset.map(|offset| Point2::new(f64::from(x).mul_add(PITCH, offset), f64::from(y) * PITCH))))).all(
            |(site, wanted)| match (site.map(|index| points[index]), wanted) {
                (Some(actual), Some(target)) => (actual - target).norm() <= 1.0e-9,
                (None, None) => true,
                (Some(_), None) | (None, Some(_)) => false,
            },
        ),
        "nested holes misclassify a site",
    )?;
    match input.meshing {
        Meshing::NestedHoles => {
            Refused::equal(points.len(), 9 * ANNULI.len() * islands, "eight boundary vertices and one retained site per annulus")?;
            Refused::equal(triangles.len(), 10 * ANNULI.len() * islands, "ten triangles per annulus with one interior site")
        }
        Meshing::Refined => Refused::unless(triangulation.refinement_complete, "refinement stopped short of its area bound"),
    }?;
    Ok(digest([points.len(), triangles.len()].map(|count| count.strict_cast::<u64>().to_le_bytes())))
}

fn checked_cells(input: &Cells, output: &Result<Vec<Region>, PlanarError>) -> Result<u64, Refused> {
    let found = output.as_ref().or_refuse("voronoi refused")?;
    Refused::equal(found.len(), input.sites.len(), "one cell per site")?;
    Refused::near(found.iter().map(area).sum(), input.area, 1.0e-6 * input.area, "cell areas against the clipped region's")?;
    Ok(digest([found.iter().filter(|cell| !cell.shape.ccw_plines.is_empty()).count().strict_cast::<u64>().to_le_bytes()]))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let unions = iproduct!(Overlap::VARIANTS, VERTICES).map(|(&overlap, vertices)| {
        Case::new(
            Id::new("polyline-boolean", overlap.into(), Size::new(u64::from(vertices), "vertices")),
            Throughput::Elements(u64::from(vertices)),
            move || overlap.union(vertices),
            |input| boolean(&input.left, &input.right, BooleanOp::Or, TOLERANCE),
            checked_union,
        )
        .concurrent()
    });
    let offsets = iproduct!(Outline::VARIANTS, VERTICES).map(|(&outline, vertices)| {
        Case::new(
            Id::new("region-offset", outline.into(), Size::new(u64::from(vertices), "vertices")),
            Throughput::Elements(u64::from(vertices)),
            move || offset(outline, vertices),
            |input| region(&input.footprint, DISTANCE, TOLERANCE),
            checked_offset,
        )
        .concurrent()
    });
    let crossings = iproduct!(Density::VARIANTS, SEGMENTS).map(|(&density, segments)| {
        Case::new(
            Id::new("segment-intersections", density.into(), Size::new(u64::from(segments), "segments")),
            Throughput::Elements(u64::from(segments)),
            move || crossing(density, segments),
            |input| intersections(&input.left, &input.right, TOLERANCE),
            |input, output| checked_crossings(input, output),
        )
        .concurrent()
    });
    let triangulations = iproduct!(Meshing::VARIANTS, ISLANDS).map(|(&meshing, grid)| {
        Case::new(
            Id::new("cdt", meshing.into(), Size::new(u64::from(grid).pow(2), "islands")),
            Throughput::Elements(u64::from(grid).pow(2)),
            move || islands(meshing, grid),
            |input| Triangulation::new(&input.boundary, &input.sites, TOLERANCE, input.refinement.clone()),
            checked_triangulation,
        )
        .concurrent()
    });
    let diagrams = SITES.into_iter().map(|count| {
        Case::new(
            Id::new("voronoi", "clipped", Size::new(u64::from(count), "sites")),
            Throughput::Elements(u64::from(count)),
            move || cells(count),
            |input| voronoi(&input.sites, &input.boundary, TOLERANCE),
            checked_cells,
        )
        .concurrent()
    });
    unions.chain(offsets).chain(crossings).chain(triangulations).chain(diagrams)
}
