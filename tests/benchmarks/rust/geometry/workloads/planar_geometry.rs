use core::f64::consts::{PI, TAU};
use core::iter;

use cavalier_contours::polyline::{BooleanOp, PlineSource as _};
use itertools::{Itertools as _, iproduct};
use nalgebra::{Point2, Vector2};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_planar_geometry::{Closure, Polyline, Region, Station, Triangulation, boolean, intersections, region, voronoi};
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

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Outline {
    Convex,
    AcuteSpikes,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Density {
    Sparse,
    Dense,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Meshing {
    NestedHoles,
    Refined,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const VERTICES: [u32; 2] = [100, 10_000];
const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-7);
const DISTANCE: NonNaNFinite = as_const!(NonNaNFinite, -0.02);
const RADIUS: f64 = 10.0;
const TEETH: f64 = 4.0;
const PITCH: f64 = 15.0;
const ANNULI: [[f64; 2]; 2] = [[5.0, 4.0], [2.0, 1.0]];
const OFFSETS: [f64; 4] = [4.5, 3.0, 1.5, 0.0];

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

fn rectangle(low: Point2<f64>, high: Point2<f64>) -> Polyline<{ Closure::Closed }> { closed([low, Point2::new(high.x, low.y), high, Point2::new(low.x, high.y)]) }

fn polygon(vertices: u32, radius: f64, phase: f64) -> impl Iterator<Item = Point2<f64>> {
    (0..vertices).map(move |index| {
        let (sin, cos) = (TAU / f64::from(vertices)).mul_add(f64::from(index), phase).sin_cos();
        Point2::new(radius * cos, radius * sin)
    })
}

fn comb(teeth: u32, [dx, dy]: [f64; 2]) -> Vec<Point2<f64>> {
    let top = 1.0 + TEETH;
    iter::chain(
        [[0.0, 0.0], [f64::from(2 * teeth - 1), 0.0]],
        (0..teeth).rev().flat_map(|tooth| {
            let left = f64::from(2 * tooth);
            iter::chain([[left + 1.0, top], [left, top]], (tooth > 0).then_some([[left, 1.0], [left - 1.0, 1.0]]).into_iter().flatten())
        }),
    )
    .map(|[x, y]| Point2::new(x + dx, y + dy))
    .collect()
}

fn zigzag(index: u32) -> f64 { if index.is_multiple_of(2) { 1.0 } else { -1.0 } }

fn covered(reach: f64) -> bool { ANNULI.iter().any(|&[outer, inner]| (inner..=outer).contains(&reach)) }

fn area(surface: &Region) -> f64 { iter::chain(&surface.shape.ccw_plines, &surface.shape.cw_plines).map(|ring| ring.polyline.area()).sum() }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Overlap::VARIANTS, VERTICES),
        |(&overlap, vertices)| Id::new("polyline-boolean", overlap.into(), Size::new(u64::from(vertices), "vertices")),
        |(&overlap, vertices)| {
            let count = f64::from(vertices);
            match overlap {
                Overlap::Convex => {
                    let step = PI / count;
                    let inradius = RADIUS * step.cos();
                    let single = count / 2.0 * RADIUS.powi(2) * (2.0 * step).sin();
                    let shared = 2.0 * count * inradius.powi(2) * (step / 2.0).tan();
                    Union { left: closed(polygon(vertices, RADIUS, 0.0)), right: closed(polygon(vertices, RADIUS, step)), area: 2.0_f64.mul_add(single, -shared) }
                }
                Overlap::Overlapping => {
                    let tooth_count = vertices / 4;
                    let teeth = f64::from(tooth_count);
                    let single = teeth.mul_add(TEETH, 2.0_f64.mul_add(teeth, -1.0));
                    let shared = 0.5 * teeth.mul_add(TEETH + 2.5, -2.0);
                    Union { left: closed(comb(tooth_count, [0.0, 0.0])), right: closed(comb(tooth_count, [0.5, 0.5])), area: 2.0_f64.mul_add(single, -shared) }
                }
            }
        },
        |input| boolean(&input.left, &input.right, BooleanOp::Or, TOLERANCE),
        |input, output| {
            let united = output.as_ref().or_refuse("boolean refused")?;
            Refused::near(area(united), input.area, 1.0e-9 * input.area, "union area by inclusion and exclusion")?;
            Ok(digest([united.shape.ccw_plines.len(), united.shape.cw_plines.len()].map(|count| count.strict_cast::<u64>().to_le_bytes())))
        },
    )
    .map(Case::concurrent)
    .chain(
        Case::new(
            iproduct!(Outline::VARIANTS, VERTICES),
            |(&outline, vertices)| Id::new("region-offset", outline.into(), Size::new(u64::from(vertices), "vertices")),
            |(&outline, vertices)| {
                let outer = f64::from(vertices) * 0.3;
                let radii = match outline {
                    Outline::Convex => [outer, outer],
                    Outline::AcuteSpikes => [outer, outer - 8.0],
                };
                let corners = iter::zip(0..vertices, radii.into_iter().cycle())
                    .map(|(index, radius)| {
                        let (sin, cos) = (TAU * f64::from(index) / f64::from(vertices)).sin_cos();
                        Point2::new(radius * cos, radius * sin)
                    })
                    .collect_vec();
                let growth = -DISTANCE.get();
                let perimeter = corners.iter().circular_array_windows().map(|[first, second]| (second - first).norm()).sum::<f64>();
                let turns = corners
                    .iter()
                    .circular_array_windows()
                    .map(|[previous, center, next]| {
                        let (incoming, outgoing) = (center - previous, next - center);
                        let turn = incoming.perp(&outgoing).atan2(incoming.dot(&outgoing));
                        turn.max(0.0).mul_add(0.5, (turn.min(0.0) * 0.5).tan())
                    })
                    .sum::<f64>();
                let signed = corners.iter().circular_array_windows().map(|[first, second]| first.x.mul_add(second.y, -first.y * second.x)).sum::<f64>() * 0.5;
                Offset {
                    footprint: Region::from(closed(corners)),
                    area: growth.powi(2).mul_add(turns, growth.mul_add(perimeter, signed)),
                    slack: TOLERANCE.get() * (2.0 * growth).mul_add(turns, perimeter),
                }
            },
            |input| region(&input.footprint, DISTANCE, TOLERANCE),
            |input, output| {
                let grown = output.as_ref().or_refuse("offset refused")?;
                let partitions = grown.polygons();
                let (_, holes) = partitions.iter().exactly_one().ok().or_refuse("small outward offset splits the footprint")?;
                Refused::unless(holes.is_empty(), "outward offset opened a hole")?;
                Refused::near(area(grown), input.area, input.slack, "offset area by the Steiner formula")?;
                Ok(digest([grown.shape.ccw_plines[0].polyline.vertex_count().strict_cast::<u64>().to_le_bytes()]))
            },
        )
        .map(Case::concurrent),
    )
    .chain(
        Case::new(
            iproduct!(Density::VARIANTS, [1_000_u32, 100_000]),
            |(&density, segments)| Id::new("segment-intersections", density.into(), Size::new(u64::from(segments), "segments")),
            |(&density, segments)| {
                let right: fn(u32) -> f64 = match density {
                    Density::Sparse => |index| 2.5_f64.mul_add((TAU * (f64::from(index) + 0.5) / 64.0).cos(), zigzag(index)),
                    Density::Dense => |index| -zigzag(index),
                };
                let (lefts, rights): (Vec<_>, Vec<_>) = (0..=segments / 2)
                    .map(|index| {
                        let along = f64::from(index);
                        ((Point2::new(along, zigzag(index)), 0.0), (Point2::new(along, right(index)), 0.0))
                    })
                    .unzip();
                let expected = iter::zip(lefts.array_windows::<2>(), rights.array_windows::<2>())
                    .map(|([(left_start, _), (left_end, _)], [(right_start, _), (right_end, _)])| (left_start, left_end, [right_start.y - left_start.y, right_end.y - left_end.y]))
                    .filter(|(.., [before, after])| before * after < 0.0)
                    .map(|(left_start, left_end, [before, after])| {
                        let along = left_start.x + before / (before - after);
                        (Point2::new(along, (along - left_start.x).mul_add(left_end.y - left_start.y, left_start.y)), along * 5.0_f64.sqrt())
                    })
                    .collect();
                Crossing { left: must(Polyline::new(lefts, TOLERANCE)), right: must(Polyline::new(rights, TOLERANCE)), expected }
            },
            |input| intersections(&input.left, &input.right, TOLERANCE),
            |input, output| {
                Refused::equal(output.len(), input.expected.len(), "crossing count")?;
                iter::zip(output, &input.expected).try_for_each(|(contact, &(point, along))| {
                    let Station { point: found, lengths: [length, _], .. } = contact.as_ref().left().or_refuse("zigzags reported an overlapping span")?;
                    Refused::near((found - point).norm(), 0.0, 1.0e-9, "crossing point")?;
                    Refused::near(*length, along, 1.0e-9 * along.max(1.0), "arc length to the crossing along the left polyline")
                })?;
                Ok(digest([output.len().strict_cast::<u64>().to_le_bytes()]))
            },
        )
        .map(Case::concurrent),
    )
    .chain(
        Case::new(
            iproduct!(Meshing::VARIANTS, [3_u32, 30]),
            |(&meshing, grid)| Id::new("cdt", meshing.into(), Size::new(u64::from(grid).pow(2), "islands")),
            |(&meshing, grid)| {
                let centers = iproduct!(0..grid, 0..grid).map(|(x, y)| Point2::new(f64::from(x) * PITCH, f64::from(y) * PITCH)).collect_vec();
                let boundary = must(Region::new(
                    iproduct!(&centers, ANNULI).map(|(&center, [outer, inner])| {
                        (rectangle(center - Vector2::repeat(outer), center + Vector2::repeat(outer)), [rectangle(center - Vector2::repeat(inner), center + Vector2::repeat(inner))])
                    }),
                    TOLERANCE,
                ));
                let sites = iproduct!(&centers, OFFSETS).map(|(center, offset)| Point2::new(center.x + offset, center.y)).collect();
                let refinement = match meshing {
                    Meshing::NestedHoles => None,
                    Meshing::Refined => Some(RefinementParameters::new().with_max_allowed_area(0.25)),
                };
                Islands { boundary, sites, meshing, refinement, grid }
            },
            |input| Triangulation::new(&input.boundary, &input.sites, TOLERANCE, input.refinement.clone()),
            |input, output| {
                let triangulation = output.as_ref().or_refuse("triangulation refused")?;
                let (points, triangles, islands) = (&triangulation.vertices, &triangulation.triangles, input.grid.pow(2).strict_cast::<usize>());
                let area = triangles
                    .iter()
                    .map(|&[first, second, third]| [points[first], points[second], points[third]])
                    .map(|[first, second, third]| {
                        let center = (first.coords + second.coords + third.coords) / 3.0;
                        Refused::unless(covered((center - (center / PITCH).map(f64::round) * PITCH).amax()), "triangle inside a hole")?;
                        let area = (second - first).perp(&(third - first)) * 0.5;
                        Refused::unless(area > 0.0, "triangle not positively oriented")?;
                        Ok(area)
                    })
                    .sum::<Result<f64, Refused>>()?;
                Refused::near(area, ANNULI.iter().map(|&[outer, inner]| 4.0 * outer.mul_add(outer, -inner * inner)).sum::<f64>() * islands as f64, 1.0e-6, "triangulated area")?;
                let edges = triangles.iter().flat_map(|&[first, second, third]| [[first, second], [second, third], [third, first]]).map(|[from, to]| (from.min(to), from.max(to))).unique().count();
                Refused::equal(points.len().cast_signed() - edges.cast_signed() + triangles.len().cast_signed(), 0, "Euler characteristic of the annuli")?;
                Refused::equal(triangulation.sites.len(), OFFSETS.len() * islands, "classified sites")?;
                let classified = iter::zip(
                    triangulation.sites.iter().map(|&site| Some(points[site?])),
                    iproduct!(0..input.grid, 0..input.grid, OFFSETS).map(|(x, y, offset)| covered(offset).then_some(Point2::new(f64::from(x).mul_add(PITCH, offset), f64::from(y) * PITCH))),
                );
                Refused::unless(
                    classified.clone().all(|(actual, wanted)| actual.is_some() == wanted.is_some())
                        && classified.filter_map(|(actual, wanted)| actual.zip(wanted)).all(|(actual, target)| (actual - target).norm() <= 1.0e-9),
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
            },
        )
        .map(Case::concurrent),
    )
    .chain(
        Case::new(
            [100_u32, 10_000],
            |count| Id::new("voronoi", "clipped", Size::new(u64::from(count), "sites")),
            |count| {
                let side = f64::from(count).sqrt();
                let mut rng = ChaCha8Rng::seed_from_u64(42);
                Cells {
                    boundary: must(Region::new([(rectangle(Point2::origin(), Point2::new(side, side)), [rectangle(Point2::from([side / 3.0; 2]), Point2::from([2.0 * side / 3.0; 2]))])], TOLERANCE)),
                    sites: iter::repeat_with(|| Point2::new(rng.random_range(0.0..side), rng.random_range(0.0..side))).take(count.strict_cast::<usize>()).collect(),
                    area: f64::from(count) * 8.0 / 9.0,
                }
            },
            |input| voronoi(&input.sites, &input.boundary, TOLERANCE),
            |input, output| {
                let found = output.as_ref().or_refuse("voronoi refused")?;
                Refused::equal(found.len(), input.sites.len(), "one cell per site")?;
                Refused::near(found.iter().map(area).sum(), input.area, 1.0e-6 * input.area, "cell areas against the clipped region's")?;
                Ok(digest([found.iter().filter(|cell| !cell.shape.ccw_plines.is_empty()).count().strict_cast::<u64>().to_le_bytes()]))
            },
        )
        .map(Case::concurrent),
    )
}
