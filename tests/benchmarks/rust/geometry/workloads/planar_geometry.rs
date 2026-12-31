use core::f64::consts::{PI, TAU};
use core::iter;

use cavalier_contours::polyline::BooleanOp;
use itertools::{Itertools as _, iproduct};
use nalgebra::{Point2, Vector2, Vector3};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, digest, must};
use rasm_planar_geometry::Region;
use rasm_planar_geometry::offsets::offset_region;
use rasm_planar_geometry::paths::{Closure, Polyline, Station, intersections};
use rasm_planar_geometry::tessellation::{Triangulation, Voronoi};
use spade::RefinementParameters;
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;
use typed_floats::tf64::{NonNaNFinite, StrictlyPositiveFinite};

// --- [VALUES] --------------------------------------------------------------------------

const DISTANCE: NonNaNFinite = as_const!(NonNaNFinite, -0.02);
const RADIUS: f64 = 10.0;
const TEETH: f64 = 4.0;
const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-7);
const VERTICES: [u32; 2] = [100, 10_000];

const ANNULI: [[f64; 2]; 2] = [[5.0, 4.0], [2.0, 1.0]];
const OFFSETS: [f64; 4] = [4.5, 3.0, 1.5, 0.0];
const PITCH: f64 = 15.0;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Overlap {
    Convex,
    Overlapping,
}

struct Union {
    left: Polyline<{ Closure::Closed }>,
    right: Polyline<{ Closure::Closed }>,
    area: f64,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Outline {
    Convex,
    AcuteSpikes,
}

struct Offset {
    footprint: Region,
    area: f64,
    slack: f64,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Density {
    Sparse,
    Dense,
}

struct Crossing {
    left: Polyline<{ Closure::Open }>,
    right: Polyline<{ Closure::Open }>,
    expected: Vec<(Point2<f64>, f64)>,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Meshing {
    NestedHoles,
    Refined,
}

struct Islands {
    boundary: Region,
    sites: Vec<Point2<f64>>,
    refinement: Option<RefinementParameters<f64>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn covered(reach: f64) -> bool { ANNULI.iter().any(|&[outer, inner]| (inner..=outer).contains(&reach)) }

// --- [FIXTURES] ------------------------------------------------------------------------

fn closed(points: impl IntoIterator<Item = Point2<f64>>) -> Polyline<{ Closure::Closed }> { must(Polyline::new(points.into_iter().map(|point| (point, 0.0)), TOLERANCE)) }
fn rectangle(low: Point2<f64>, high: Point2<f64>) -> Polyline<{ Closure::Closed }> { closed([low, Point2::new(high.x, low.y), high, Point2::new(low.x, high.y)]) }

fn comb(teeth: u32, [dx, dy]: [f64; 2]) -> impl Iterator<Item = Point2<f64>> {
    let top = 1.0 + TEETH;
    iter::chain(
        [[0.0, 0.0], [f64::from(2 * teeth - 1), 0.0]],
        (0..teeth).rev().flat_map(move |tooth| {
            let left = f64::from(2 * tooth);
            iter::chain([[left + 1.0, top], [left, top]], (tooth > 0).then_some([[left, 1.0], [left - 1.0, 1.0]]).into_iter().flatten())
        }),
    )
    .map(move |[x, y]| Point2::new(x + dx, y + dy))
}

fn polygon(vertices: u32, radius: f64, phase: f64) -> impl Iterator<Item = Point2<f64>> {
    (0..vertices).map(move |index| {
        let (sin, cos) = (TAU / f64::from(vertices)).mul_add(f64::from(index), phase).sin_cos();
        Point2::new(radius * cos, radius * sin)
    })
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

// --- [CONTOURS]

fn polyline_boolean() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Overlap::VARIANTS, VERTICES),
        |(&overlap, vertices)| Id::count("polyline-boolean", overlap.into(), vertices, "vertices"),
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
        |input| Region::boolean(&input.left, &input.right, BooleanOp::Or, TOLERANCE),
        |input, output| {
            let united = output.as_ref().or_refuse("boolean refused")?;
            Refused::near(united.area(), input.area, 1.0e-9 * input.area, "union area by inclusion and exclusion")?;
            let polygons = united.polygons();
            Ok(digest([polygons.len(), polygons.iter().map(|(_, holes)| holes.len()).sum()].map(|count| count.strict_cast::<u64>().to_le_bytes())))
        },
    )
}

fn region_offset() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Outline::VARIANTS, VERTICES),
        |(&outline, vertices)| Id::count("region-offset", outline.into(), vertices, "vertices"),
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
            let totals = corners
                .iter()
                .circular_array_windows()
                .map(|[previous, center, next]| {
                    let (incoming, outgoing) = (center - previous, next - center);
                    let turn = incoming.perp(&outgoing).atan2(incoming.dot(&outgoing));
                    Vector3::new(incoming.norm(), turn.max(0.0).mul_add(0.5, (turn.min(0.0) * 0.5).tan()), previous.x.mul_add(center.y, -previous.y * center.x))
                })
                .sum::<Vector3<f64>>();
            let [perimeter, turns, twice_area] = <[f64; 3]>::from(totals);
            Offset {
                footprint: Region::from(closed(corners)),
                area: growth.powi(2).mul_add(turns, growth.mul_add(perimeter, twice_area * 0.5)),
                slack: TOLERANCE.get() * (2.0 * growth).mul_add(turns, perimeter),
            }
        },
        |input| offset_region(&input.footprint, DISTANCE, TOLERANCE),
        |input, output| {
            let grown = output.as_ref().or_refuse("offset refused")?;
            let partitions = grown.polygons();
            let (outer, holes) = partitions.iter().exactly_one().ok().or_refuse("small outward offset splits the footprint")?;
            Refused::unless(holes.is_empty(), "outward offset opened a hole")?;
            Refused::near(grown.area(), input.area, input.slack, "offset area by the Steiner formula")?;
            Ok(digest([outer.vertices().count().strict_cast::<u64>().to_le_bytes()]))
        },
    )
}

fn segment_intersections() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Density::VARIANTS, [1_000_u32, 100_000]),
        |(&density, segments)| Id::count("segment-intersections", density.into(), segments, "segments"),
        |(&density, segments)| {
            let right: fn(f64, f64) -> f64 = match density {
                Density::Sparse => |along, left| 2.5_f64.mul_add((TAU * (along + 0.5) / 64.0).cos(), left),
                Density::Dense => |_, left| -left,
            };
            let (lefts, rights): (Vec<_>, Vec<_>) = iter::zip((0..=segments / 2).map(f64::from), [1.0, -1.0].into_iter().cycle())
                .map(|(along, left)| ((Point2::new(along, left), 0.0), (Point2::new(along, right(along, left)), 0.0)))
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
}

// --- [TESSELLATION]

fn cdt() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Meshing::VARIANTS, [3_u32, 30]),
        |(&meshing, grid)| Id::count("cdt", meshing.into(), u64::from(grid).pow(2), "islands"),
        |(&meshing, grid)| {
            let centers = iproduct!(0..grid, 0..grid).map(|(x, y)| Point2::new(f64::from(x) * PITCH, f64::from(y) * PITCH));
            let boundary = must(Region::new(
                iproduct!(centers.clone(), ANNULI).map(|(center, [outer, inner])| {
                    (rectangle(center - Vector2::repeat(outer), center + Vector2::repeat(outer)), [rectangle(center - Vector2::repeat(inner), center + Vector2::repeat(inner))])
                }),
                TOLERANCE,
            ));
            let sites = iproduct!(centers, OFFSETS).map(|(center, offset)| Point2::new(center.x + offset, center.y)).collect();
            let refinement = match meshing {
                Meshing::NestedHoles => None,
                Meshing::Refined => Some(RefinementParameters::new().with_max_allowed_area(0.25)),
            };
            Islands { boundary, sites, refinement }
        },
        |input| Triangulation::new(&input.boundary, &input.sites, TOLERANCE, input.refinement.clone()),
        |input, output| {
            let triangulation = output.as_ref().or_refuse("triangulation refused")?;
            let (points, triangles, islands) = (&triangulation.vertices, &triangulation.triangles, input.sites.len() / OFFSETS.len());
            let area = triangles
                .iter()
                .map(|triangle| {
                    let [first, second, third] = triangle.map(|index| points[index]);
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
            Refused::equal(triangulation.sites.len(), input.sites.len(), "classified sites")?;
            Refused::unless(
                iter::zip(&triangulation.sites, &input.sites).zip(OFFSETS.into_iter().cycle()).all(|((actual, target), offset)| match (actual, covered(offset)) {
                    (Some(index), true) => (points[*index] - target).norm() <= 1.0e-9,
                    (None, false) => true,
                    (Some(_), false) | (None, true) => false,
                }),
                "nested holes misclassify a site",
            )?;
            match input.refinement {
                None => {
                    Refused::equal(points.len(), 9 * ANNULI.len() * islands, "eight boundary vertices and one retained site per annulus")?;
                    Refused::equal(triangles.len(), 10 * ANNULI.len() * islands, "ten triangles per annulus with one interior site")
                }
                Some(_) => Refused::unless(triangulation.refinement_complete, "refinement stopped short of its area bound"),
            }?;
            Ok(digest([points.len(), triangles.len()].map(|count| count.strict_cast::<u64>().to_le_bytes())))
        },
    )
}

fn voronoi() -> impl Iterator<Item = Case> {
    Case::new(
        [100_u32, 10_000],
        |count| Id::count("voronoi", "clipped", count, "sites"),
        |count| {
            let side = f64::from(count).sqrt();
            let mut rng = ChaCha8Rng::seed_from_u64(42);
            let boundary = must(Region::new([(rectangle(Point2::origin(), Point2::new(side, side)), [rectangle(Point2::from([side / 3.0; 2]), Point2::from([2.0 * side / 3.0; 2]))])], TOLERANCE));
            let sites = iter::repeat_with(|| Point2::new(rng.random_range(0.0..side), rng.random_range(0.0..side))).take(count.strict_cast::<usize>()).collect_vec();
            (boundary, sites)
        },
        |(boundary, sites)| Voronoi::new(sites).and_then(|voronoi| voronoi.clip(boundary, TOLERANCE)),
        |(_, sites), output| {
            let found = output.as_ref().or_refuse("voronoi refused")?;
            let area = sites.len() as f64 * 8.0 / 9.0;
            Refused::equal(found.len(), sites.len(), "one cell per site")?;
            Refused::near(found.iter().map(Region::area).sum(), area, 1.0e-6 * area, "cell areas against the clipped region's")?;
            Ok(digest([found.iter().filter(|cell| !cell.is_empty()).count().strict_cast::<u64>().to_le_bytes()]))
        },
    )
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> { polyline_boolean().chain(region_offset()).chain(segment_intersections()).chain(cdt()).chain(voronoi()) }
