use core::f64::consts::FRAC_PI_4;
use core::iter;

use criterion::Throughput;
use itertools::{Itertools as _, iproduct};
use kurbo::{Affine, BezPath, Cap, Join, Line, ParamCurve as _, ParamCurveArclen as _, PathEl, PathSeg, Point, Rect, Shape as _, Vec2};
use linesweeper::topology::ContourIdx;
use linesweeper::{BinaryOp, FillRule};
use nonempty_collections::nev;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_drawing::{
    Alignment, Dashes, Deflection, Descriptor, Element, Family, Linetype, MiterLimit, Path, Pattern, Pen, Placement, Region, Side, Target, cleanup, hatches, regions, strokes, transform,
};
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;
use typed_floats::tf64::PositiveFinite;
use uom::ConstZero as _;
use uom::si::angle::degree;
use uom::si::f64::Angle;

use super::{INK, TOLERANCE, key, stroke_paths};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Accuracy {
    Exact,
    MicroGap,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Corner {
    Miter,
    Round,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Phase {
    Start,
    Corners,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MICRO_GAP: f64 = 0.000_05;
const PITCH: f64 = 12.0;
const ROW: u32 = 128;
const CHORDS: u32 = 16;
const GROUP: u32 = 8;
const STEP: f64 = 10.0;
const DASH: f64 = 2.5;
const GAP: f64 = 1.5;
const STROKE: PositiveFinite = as_const!(PositiveFinite, 1.0);
const OFFSET: PositiveFinite = as_const!(PositiveFinite, 0.5);
const NOTCH: [(f64, f64); 8] = [(0.0, 0.0), (8.0, 0.0), (8.0, 8.0), (6.0, 8.0), (6.0, 4.0), (2.0, 4.0), (2.0, 8.0), (0.0, 8.0)];

// --- [MODELS] --------------------------------------------------------------------------

struct Duplicates {
    elements: Vec<Element>,
    originals: Vec<[u64; 4]>,
}

struct Rings {
    segments: Vec<PathSeg>,
    count: usize,
}

struct Islands {
    path: BezPath,
    count: u32,
}

struct Notched {
    elements: Vec<Element>,
    region: Region,
    tiles: u32,
}

struct Hatched {
    region: Region,
    pattern: Pattern,
    expected: Vec<[u64; 4]>,
    rooms: u32,
}

struct Overlaps {
    target: Region,
    tools: Region,
    rooms: u32,
}

struct Footprints {
    region: Region,
    rooms: u32,
}

struct Staircase {
    path: BezPath,
    pen: Pen,
    area: f64,
}

struct Dashing {
    path: BezPath,
    linetype: Linetype,
    dashes: usize,
    length: f64,
}

struct Nested {
    elements: Vec<Element>,
    original: Vec<Point>,
    placement: Placement,
    inverse: Placement,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tile(index: u32) -> Point { Point::new(f64::from(index % ROW) * PITCH, f64::from(index / ROW) * PITCH) }

fn steps(count: u32) -> BezPath {
    let point = |step: u32| Point::new(STEP * f64::from(step.div_ceil(2)), STEP * f64::from(step / 2));
    iter::once(PathEl::MoveTo(point(0))).chain((1..=count).map(|step| PathEl::LineTo(point(step)))).collect()
}

fn stroke(path: BezPath) -> Element { Element::Stroke { path: must(Path::try_new(path)), pen: Pen { width: as_const!(PositiveFinite, 0.25), color: INK, .. }, linetype: None } }

fn outline(origin: Point, corners: &'static [(f64, f64)]) -> impl Iterator<Item = PathEl> {
    corners
        .iter()
        .map(move |&(x, y)| origin + Vec2::new(x, y))
        .enumerate()
        .map(|(index, point)| match index {
            0 => PathEl::MoveTo(point),
            _ => PathEl::LineTo(point),
        })
        .chain([PathEl::ClosePath])
}

fn rooms(count: u32, offset: Vec2) -> Region {
    must(Region::new((0..count).flat_map(|index| Rect::from_origin_size(tile(index) + offset, (8.0, 4.0)).path_elements(0.0)).collect::<BezPath>(), FillRule::NonZero, TOLERANCE))
}

fn lines(elements: &[Element]) -> Vec<PathSeg> { stroke_paths(elements).flat_map(|path| path.segments()).collect() }

fn points(elements: &[Element]) -> Vec<Point> {
    elements
        .iter()
        .flat_map(|element| match element {
            Element::Stroke { path, .. } => path.elements().iter().filter_map(PathEl::end_point).collect(),
            Element::Clip { region, elements: grouped, .. } => region.contours.iter().flat_map(|contour| contour.path.elements().iter().filter_map(PathEl::end_point)).chain(points(grouped)).collect(),
            Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } => Vec::new(),
        })
        .collect()
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    const SIZES: [u32; 2] = [1_000, 100_000];
    iproduct!(Accuracy::VARIANTS, SIZES)
        .map(|(&accuracy, count)| {
            Case::per_call(
                Id::new("coincident", accuracy.into(), Size::new(u64::from(count), "segments")),
                Throughput::Elements(u64::from(count)),
                move || {
                    let originals = (0..count / 2)
                        .map(|index| {
                            let origin = tile(index);
                            Line::new(origin, origin + Vec2::new(8.0, 0.0))
                        })
                        .collect::<Vec<_>>();
                    let mut generator = ChaCha8Rng::seed_from_u64(0x00FA_CADE);
                    let offsets = iter::repeat_with(move || match accuracy {
                        Accuracy::Exact => 0.0,
                        Accuracy::MicroGap => MICRO_GAP * (1.0 + generator.random::<f64>()),
                    });
                    Duplicates {
                        elements: iter::zip(&originals, offsets)
                            .flat_map(|(&line, offset)| [line, Line::new(line.p0 + Vec2::new(0.0, offset), line.p1 + Vec2::new(0.0, offset * 1.5))])
                            .map(|line| stroke(line.to_path(TOLERANCE.get())))
                            .collect(),
                        originals: originals.iter().map(|line| must(key([line.p0, line.p1]).ok_or("fixture span off the grid"))).sorted_unstable().collect(),
                    }
                },
                |duplicates| duplicates.elements.clone(),
                |_, elements| cleanup::coincident(elements, |_| (), TOLERANCE),
                |duplicates, kept| {
                    let segments = lines(kept.as_ref().map_err(|errors| Refused::joined("coincident refused the strokes", errors))?);
                    let keys = segments.iter().map(|segment| key([segment.start(), segment.end()])).collect::<Option<Vec<_>>>().or_refuse("kept span off the fixture grid")?;
                    Refused::unless(segments.iter().all(|segment| (segment.end().distance(segment.start()) - 8.0).abs() < TOLERANCE.get()), "cleanup keeps each full span")?;
                    Refused::unless(keys.into_iter().sorted_unstable().eq(duplicates.originals.iter().copied()), "one stroke remains per near-coincident pair")?;
                    Ok(digest(duplicates.originals.iter().flatten().map(|word| word.to_le_bytes())))
                },
            )
            .pooled()
        })
        .chain({
            // --- [CHAIN]

            const SIZES: [u32; 2] = [1_000, 100_000];
            iproduct!(Accuracy::VARIANTS, SIZES).map(|(&accuracy, count)| {
                Case::new(
                    Id::new("chain", accuracy.into(), Size::new(u64::from(count), "segments")),
                    Throughput::Elements(u64::from(count)),
                    move || {
                        let gap = match accuracy {
                            Accuracy::Exact => 0.0,
                            Accuracy::MicroGap => 4.0 * MICRO_GAP,
                        };
                        let rooms = (0..count / 8)
                            .flat_map(|index| {
                                let origin = tile(index);
                                [Rect::from_origin_size(origin, (8.0, 4.0)), Rect::from_origin_size(origin + Vec2::new(3.0, 2.0), (8.0, 4.0))]
                            })
                            .collect::<Vec<_>>();
                        Rings {
                            segments: rooms
                                .iter()
                                .flat_map(|&Rect { x0, y0, x1, y1 }| {
                                    [Point::new(x0, y0), Point::new(x1, y0), Point::new(x1, y1), Point::new(x0, y1)]
                                        .into_iter()
                                        .circular_tuple_windows()
                                        .map(move |(start, end)| PathSeg::Line(Line::new(start + (end - start).normalize() * gap, end)))
                                })
                                .collect(),
                            count: rooms.len(),
                        }
                    },
                    |rings| cleanup::chain(rings.segments.iter().copied(), TOLERANCE),
                    |rings, paths| {
                        Refused::equal(paths.len(), rings.count, "one chain per room perimeter")?;
                        Refused::unless(paths.iter().all(|path| matches!(path.elements().last(), Some(PathEl::ClosePath))), "every chain closes")?;
                        paths.iter().try_for_each(|path| Refused::near(path.perimeter(TOLERANCE.get()), 24.0, 0.01, "each ring's perimeter equals its room's"))?;
                        Ok(digest([paths.len().to_le_bytes()]))
                    },
                )
                .concurrent()
            })
        })
        .chain({
            // --- [REGION_BUILD]

            const SIZES: [u32; 2] = [9, 900];
            SIZES.into_iter().map(|count| {
                Case::new(
                    Id::new("region-build", "islands", Size::new(u64::from(count), "islands")),
                    Throughput::Elements(u64::from(count)),
                    move || Islands {
                        path: (0..count)
                            .flat_map(|index| {
                                let origin = tile(index);
                                [(0.0, 10.0), (2.0, 8.0), (4.0, 6.0)]
                                    .into_iter()
                                    .flat_map(move |(low, high)| Rect::new(origin.x + low, origin.y + low, origin.x + high, origin.y + high).path_elements(0.0))
                            })
                            .collect(),
                        count,
                    },
                    |islands| Region::new(islands.path.elements(), FillRule::EvenOdd, TOLERANCE),
                    |islands, built| {
                        let region = built.as_ref().or_refuse("region refused the islands")?;
                        let contours = &region.contours;
                        let depth = |index: usize| iter::successors(Some(index), |&at| contours.get(at)?.parent.as_ref().map(|ContourIdx(parent)| *parent)).count();
                        let nesting = contours.iter().enumerate().map(|(index, contour)| (depth(index), contour.outer)).counts();
                        let each = islands.count.strict_cast::<usize>();
                        Refused::unless(
                            nesting.len() == 3 && [(1, true), (2, false), (3, true)].iter().all(|nest| nesting.get(nest) == Some(&each)),
                            "each island nests an outline, a hole, and an inner island",
                        )?;
                        Refused::near(region.area().abs(), 68.0 * f64::from(islands.count), 1.0e-6, "region area subtracts each hole")?;
                        Ok(digest([contours.len().to_le_bytes()]))
                    },
                )
                .concurrent()
            })
        })
        .chain({
            // --- [CLIP]

            const SIZES: [u32; 2] = [800, 80_000];
            SIZES.into_iter().map(|count| {
                Case::per_call(
                    Id::new("clip", "concave", Size::new(u64::from(count), "strokes")),
                    Throughput::Elements(u64::from(count)),
                    move || {
                        let tiles = count / CHORDS;
                        Notched {
                            elements: (0..tiles)
                                .flat_map(|index| {
                                    let origin = tile(index);
                                    (0..CHORDS).map(move |chord| {
                                        let height = 0.5_f64.mul_add(f64::from(chord), 0.25);
                                        stroke(Line::new(origin + Vec2::new(-1.0, height), origin + Vec2::new(9.0, height)).to_path(TOLERANCE.get()))
                                    })
                                })
                                .collect(),
                            region: must(Region::new((0..tiles).flat_map(|index| outline(tile(index), &NOTCH)).collect::<BezPath>(), FillRule::NonZero, TOLERANCE)),
                            tiles,
                        }
                    },
                    |notched| notched.elements.clone(),
                    |notched, elements| cleanup::clip(elements, &notched.region, Side::Inside, TOLERANCE),
                    |notched, clipped| {
                        let kept = clipped.as_ref().map_err(|errors| Refused::joined("clip refused the strokes", errors))?;
                        let pieces = stroke_paths(kept).map(|path| path.subpaths().count()).sum::<usize>();
                        let length = lines(kept).iter().map(|segment| segment.arclen(TOLERANCE.get())).sum::<f64>();
                        Refused::equal(pieces, (24 * notched.tiles).strict_cast::<usize>(), "the notch splits each upper chord in two")?;
                        Refused::near(length, 96.0 * f64::from(notched.tiles), TOLERANCE.get() * f64::from(24 * notched.tiles), "kept chords sum to the analytic length")?;
                        Ok(digest([pieces.to_le_bytes()]))
                    },
                )
                .pooled()
            })
        })
        .chain({
            // --- [HATCH]

            const SIZES: [u32; 2] = [50, 5_000];
            SIZES.into_iter().map(|count| {
                Case::new(
                    Id::new("hatch", "concave", Size::new(u64::from(count), "rooms")),
                    Throughput::Elements(u64::from(count)),
                    move || {
                        let origins = (0..count).map(tile).collect::<Vec<_>>();
                        Hatched {
                            region: must(Region::new(origins.iter().flat_map(|&origin| outline(origin, &NOTCH)).collect::<BezPath>(), FillRule::NonZero, TOLERANCE)),
                            pattern: Pattern {
                                families: nev![must(Family::try_new(Descriptor { angle: Angle::ZERO, origin: Point::new(0.0, 0.25), delta: Vec2::new(0.0, 0.5), dashes: None }))],
                                target: Target::Model,
                            },
                            expected: origins
                                .iter()
                                .flat_map(|&origin| {
                                    (0..CHORDS).flat_map(move |row| {
                                        let level = 0.5_f64.mul_add(f64::from(row), 0.25);
                                        let spans: &[(f64, f64)] = match row {
                                            0..8 => &[(0.0, 8.0)],
                                            _ => &[(0.0, 2.0), (6.0, 8.0)],
                                        };
                                        spans.iter().map(move |&(left, right)| [origin + Vec2::new(left, level), origin + Vec2::new(right, level)])
                                    })
                                })
                                .map(|ends| must(key(ends).ok_or("fixture hatch off the grid")))
                                .sorted_unstable()
                                .collect(),
                            rooms: count,
                        }
                    },
                    |hatched| hatches::expand(&hatched.region, &hatched.pattern, Placement::default(), TOLERANCE),
                    |hatched, expanded| {
                        let rows = expanded.as_ref().map_err(|errors| Refused::joined("hatch expansion refused the rooms", errors))?;
                        let keys = rows.segments().map(|segment| key([segment.start(), segment.end()])).collect::<Option<Vec<_>>>().or_refuse("hatch span off the fixture grid")?;
                        let expected = 96.0 * f64::from(hatched.rooms);
                        Refused::near(rows.perimeter(TOLERANCE.get()), expected, 1.0e-6 * expected, "hatch spans sum to the clipped row length")?;
                        Refused::unless(keys.into_iter().sorted_unstable().eq(hatched.expected.iter().copied()), "the concavity splits each upper row in two")?;
                        Ok(digest(hatched.expected.iter().flatten().map(|word| word.to_le_bytes())))
                    },
                )
                .pooled()
            })
        })
        .chain({
            // --- [REGION_BOOLEAN]

            const SIZES: [u32; 2] = [50, 5_000];
            SIZES.into_iter().map(|count| {
                Case::new(
                    Id::new("region-boolean", "rooms", Size::new(u64::from(count), "rooms")),
                    Throughput::Elements(u64::from(count)),
                    move || Overlaps { target: rooms(count, Vec2::ZERO), tools: rooms(count, Vec2::new(3.0, 2.0)), rooms: count },
                    |overlaps| regions::boolean(&overlaps.target, [&overlaps.tools], BinaryOp::Union, TOLERANCE),
                    |overlaps, united| {
                        let region = united.as_ref().or_refuse("boolean refused the rooms")?;
                        let expected = 54.0 * f64::from(overlaps.rooms);
                        Refused::equal(region.contours.len(), overlaps.rooms.strict_cast::<usize>(), "each overlapping pair unites into one footprint")?;
                        Refused::near(region.area().abs(), expected, 1.0e-6 * expected, "union area equals the inclusion-exclusion sum")?;
                        Ok(digest([region.contours.len().to_le_bytes()]))
                    },
                )
                .concurrent()
            })
        })
        .chain({
            // --- [REGION_OFFSET]

            const SIZES: [u32; 2] = [50, 5_000];
            SIZES.into_iter().map(|count| {
                Case::new(
                    Id::new("region-offset", "rooms", Size::new(u64::from(count), "rooms")),
                    Throughput::Elements(u64::from(count)),
                    move || Footprints { region: rooms(count, Vec2::ZERO), rooms: count },
                    |footprints| regions::offset(&footprints.region, OFFSET, Side::Outside, Join::Miter, MiterLimit::DEFAULT, TOLERANCE),
                    |footprints, grown| {
                        let region = grown.as_ref().or_refuse("offset refused the rooms")?;
                        let margin = 2.0 * OFFSET.get();
                        let expected = (8.0 + margin) * (4.0 + margin) * f64::from(footprints.rooms);
                        Refused::equal(region.contours.len(), footprints.rooms.strict_cast::<usize>(), "each room grows into one footprint")?;
                        Refused::near(region.area().abs(), expected, 1.0e-6 * expected, "mitred offset area equals the grown rectangles")?;
                        Ok(digest([region.contours.len().to_le_bytes()]))
                    },
                )
                .concurrent()
            })
        })
        .chain({
            // --- [STROKE_OUTLINE]

            const SIZES: [u32; 2] = [1_000, 100_000];
            iproduct!(Corner::VARIANTS, SIZES).map(|(&corner, count)| {
                Case::new(
                    Id::new("stroke-outline", corner.into(), Size::new(u64::from(count), "segments")),
                    Throughput::Elements(u64::from(count)),
                    move || {
                        let (join, joint) = match corner {
                            Corner::Miter => (Join::Miter, 0.0),
                            Corner::Round => (Join::Round, (STROKE.get() / 2.0).powi(2) * (FRAC_PI_4 - 1.0)),
                        };
                        Staircase {
                            path: steps(count),
                            pen: Pen { width: STROKE, color: INK, cap: Cap::Butt, join, .. },
                            area: f64::from(count - 1).mul_add(joint, STROKE.get() * STEP * f64::from(count)),
                        }
                    },
                    |staircase| strokes::outline(&staircase.path, &staircase.pen, None, TOLERANCE),
                    |staircase, outlined| {
                        let region = Region::new(outlined.elements(), FillRule::NonZero, TOLERANCE).or_refuse("outline closes into a region")?;
                        Refused::near(region.area().abs(), staircase.area, 1.0e-4 * staircase.area, "outline area equals the analytic stroke")?;
                        Ok(digest([outlined.elements().len().to_le_bytes()]))
                    },
                )
                .concurrent()
            })
        })
        .chain({
            // --- [STROKE_DASH]

            const SIZES: [u32; 2] = [1_000, 100_000];
            iproduct!(Phase::VARIANTS, SIZES).map(|(&phase, count)| {
                Case::new(
                    Id::new("stroke-dash", phase.into(), Size::new(u64::from(count), "segments")),
                    Throughput::Elements(u64::from(count)),
                    move || {
                        let (alignment, dashes) = match phase {
                            Phase::Start => (Alignment::Start { dash_offset: as_const!(NonNaNFinite, 1.0) }, count / 2 * 5 + 1),
                            Phase::Corners => (Alignment::Corners { angle: must(Deflection::try_new(Angle::new::<degree>(45.0))) }, 3 * count + 1),
                        };
                        Dashing {
                            path: steps(count),
                            linetype: Linetype { dashes: must(Dashes::try_new(nev![DASH, GAP])), alignment, target: Target::Model },
                            dashes: dashes.strict_cast::<usize>(),
                            length: STEP * f64::from(count) * DASH / (DASH + GAP),
                        }
                    },
                    |dashing| strokes::dash(&dashing.path, &dashing.linetype, TOLERANCE),
                    |dashing, dashed| {
                        Refused::equal(dashed.subpaths().count(), dashing.dashes, "dashes run through each corner as one piece")?;
                        Refused::near(dashed.perimeter(TOLERANCE.get()), dashing.length, 1.0e-6 * dashing.length, "dashes cover the pattern's share of the path")?;
                        Ok(digest([dashed.elements().len().to_le_bytes()]))
                    },
                )
                .concurrent()
            })
        })
        .chain({
            // --- [DRAWING_TRANSFORM]

            const SIZES: [u32; 2] = [1_000, 100_000];
            SIZES.into_iter().map(|count| {
                Case::per_call(
                    Id::new("drawing-transform", "nested", Size::new(u64::from(count), "elements")),
                    Throughput::Elements(u64::from(count)),
                    move || {
                        let square = |origin: Point, inset: f64| {
                            must(Region::new(Rect::new(origin.x + inset, origin.y + inset, origin.x + 10.0 - inset, origin.y + 10.0 - inset), FillRule::NonZero, TOLERANCE))
                        };
                        let elements = (0..count / GROUP)
                            .map(|index| {
                                let origin = tile(index);
                                let rows = (0..GROUP)
                                    .map(|row| {
                                        let height = origin.y + 1.0 + f64::from(row);
                                        stroke(Line::new((origin.x + 1.0, height), (origin.x + 9.0, height)).to_path(TOLERANCE.get()))
                                    })
                                    .collect::<Vec<_>>();
                                Element::Clip {
                                    region: square(origin, 0.0),
                                    keep: Side::Inside,
                                    elements: vec![Element::Clip { region: square(origin, 0.5), keep: Side::Inside, elements: rows.into() }].into(),
                                }
                            })
                            .collect::<Vec<_>>();
                        let placement = must(Placement::try_new(Affine::rotate(0.5).then_scale(2.0).then_translate(Vec2::new(100.0, -50.0))));
                        let original = points(&elements);
                        Nested { elements, original, placement, inverse: must(Placement::try_new(placement.inverse())) }
                    },
                    |nested| nested.elements.clone(),
                    |nested, elements| transform(elements, nested.placement),
                    |nested, moved| {
                        let moved = moved.as_ref().map_err(|errors| Refused::joined("transform refused the elements", errors))?;
                        let returned = points(&transform(moved.clone(), nested.inverse).map_err(|errors| Refused::joined("inverse transform refused the elements", errors))?);
                        Refused::equal(returned.len(), nested.original.len(), "every point survives the round trip")?;
                        Refused::unless(iter::zip(&returned, &nested.original).all(|(found, wanted)| found.distance(*wanted) < 1.0e-7), "the inverse returns the input")?;
                        Ok(digest([returned.len().to_le_bytes()]))
                    },
                )
            })
        })
}
