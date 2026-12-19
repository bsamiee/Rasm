use core::iter;

use itertools::{Itertools as _, iproduct};
use kurbo::{Affine, BezPath, Join, Line, ParamCurve as _, ParamCurveArclen as _, PathEl, PathSeg, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::nev;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_drawing::hatches::{Descriptor, Family, Pattern};
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::{Alignment, Dashes, Linetype, MiterLimit, Pen};
use rasm_drawing::{Deflection, Element, Placement, Side, Target, cleanup, hatches, regions, strokes, transform};
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;
use typed_floats::tf64::PositiveFinite;
use uom::ConstZero as _;
use uom::si::angle::degree;
use uom::si::f64::Angle;

use super::{INK, TOLERANCE, grid_origin, key, stroke, stroke_paths};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Accuracy {
    Exact,
    MicroGap,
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
const CHORDS: u32 = 16;
const ROW_PITCH: f64 = 0.5;
const FIRST_ROW: f64 = ROW_PITCH / 2.0;
const GROUP: u32 = 8;
const STEP: f64 = 10.0;
const DASH: f64 = 2.5;
const GAP: f64 = 1.5;
const OFFSET: PositiveFinite = as_const!(PositiveFinite, 0.5);
const PEN: Pen = Pen { width: as_const!(PositiveFinite, 0.25), color: INK, .. };

// --- [MODELS] --------------------------------------------------------------------------

struct Duplicates {
    elements: Vec<Element>,
    originals: Vec<[u64; 4]>,
}

struct Notched {
    region: Region,
    count: u32,
}

impl Notched {
    fn new(rooms: u32) -> Self {
        let outline = (0..rooms).flat_map(|index| {
            let origin = grid_origin(index, PITCH);
            let [first, rest @ ..] = [(0.0, 0.0), (8.0, 0.0), (8.0, 8.0), (6.0, 8.0), (6.0, 4.0), (2.0, 4.0), (2.0, 8.0), (0.0, 8.0)].map(|(x, y)| origin + Vec2::new(x, y));
            iter::once(PathEl::MoveTo(first)).chain(rest.map(PathEl::LineTo)).chain([PathEl::ClosePath])
        });
        Self { region: must(Region::new(outline.collect::<BezPath>(), FillRule::NonZero, TOLERANCE)), count: rooms }
    }

    fn rows(&self) -> impl Iterator<Item = (Point, u32)> {
        iproduct!((0..self.count).map(|index| grid_origin(index, PITCH)), 0..CHORDS).map(|(origin, row)| (origin + Vec2::new(0.0, ROW_PITCH.mul_add(f64::from(row), FIRST_ROW)), row))
    }
}

struct Footprints {
    region: Region,
    rooms: u32,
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

fn points(elements: &[Element]) -> Vec<Point> {
    fn visit(branch: &[Element], path_points: &mut Vec<Point>) {
        branch.iter().for_each(|element| match element {
            Element::Stroke { path, .. } => path_points.extend(path.elements().iter().filter_map(PathEl::end_point)),
            Element::Clip { region, elements, .. } => {
                path_points.extend(region.contours.iter().flat_map(|contour| contour.path.elements().iter().filter_map(PathEl::end_point)));
                visit(elements, path_points);
            }
            Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } => (),
        });
    }
    let mut path_points = Vec::new();
    visit(elements, &mut path_points);
    path_points
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    const SEGMENTS: [u32; 2] = [1_000, 100_000];
    const STROKES: [u32; 2] = [800, 80_000];
    const ROOMS: [u32; 2] = [50, 5_000];
    Case::per_call(
        iproduct!(Accuracy::VARIANTS, SEGMENTS),
        |(&accuracy, count)| Id::new("coincident", accuracy.into(), Size::new(u64::from(count), "segments")),
        |(&accuracy, count)| {
            let originals = (0..count / 2)
                .map(|index| {
                    let origin = grid_origin(index, PITCH);
                    Line::new(origin, origin + Vec2::new(8.0, 0.0))
                })
                .collect::<Vec<_>>();
            let mut generator = ChaCha8Rng::seed_from_u64(0x00FA_CADE);
            let jitter = match accuracy {
                Accuracy::Exact => 0.0,
                Accuracy::MicroGap => MICRO_GAP,
            };
            let offsets = iter::repeat_with(move || jitter * (1.0 + generator.random::<f64>()));
            Duplicates {
                elements: iter::zip(&originals, offsets)
                    .flat_map(|(&line, offset)| [line, Line::new(line.p0 + Vec2::new(0.0, offset), line.p1 + Vec2::new(0.0, offset * 1.5))])
                    .map(|line| stroke(&line, PEN))
                    .collect(),
                originals: originals.iter().map(|line| must(key([line.p0, line.p1]).ok_or("fixture span off the grid"))).sorted_unstable().collect(),
            }
        },
        |duplicates| duplicates.elements.clone(),
        |_, elements| cleanup::coincident(elements, |_| (), TOLERANCE),
        |duplicates, kept| {
            let mut segments = stroke_paths(kept.as_ref().map_err(Refused::joining("coincident refused the strokes"))?).flat_map(|path| path.segments());
            let mut keys = segments.clone().map(|segment| key([segment.start(), segment.end()])).collect::<Option<Vec<_>>>().or_refuse("kept span off the fixture grid")?;
            Refused::unless(segments.all(|segment| (segment.end().distance(segment.start()) - 8.0).abs() < TOLERANCE.get()), "cleanup keeps each full span")?;
            keys.sort_unstable();
            Refused::unless(keys == duplicates.originals, "one stroke remains per near-coincident pair")?;
            Ok(digest(duplicates.originals.iter().flatten().map(|word| word.to_le_bytes())))
        },
    )
    .map(Case::pooled)
    .chain(Case::new(
        iproduct!(Accuracy::VARIANTS, SEGMENTS),
        |(&accuracy, count)| Id::new("chain", accuracy.into(), Size::new(u64::from(count), "segments")),
        |(&accuracy, count)| {
            let gap = match accuracy {
                Accuracy::Exact => 0.0,
                Accuracy::MicroGap => 4.0 * MICRO_GAP,
            };
            (0..count / 8)
                .flat_map(|index| {
                    let origin = grid_origin(index, PITCH);
                    [Rect::from_origin_size(origin, (8.0, 4.0)), Rect::from_origin_size(origin + Vec2::new(3.0, 2.0), (8.0, 4.0))]
                })
                .flat_map(|room| room.path_segments(0.0))
                .map(|side| PathSeg::Line(Line::new(side.start() + (side.end() - side.start()).normalize() * gap, side.end())))
                .collect::<Vec<_>>()
        },
        |segments| cleanup::chain(segments.iter().copied(), TOLERANCE),
        |segments, paths| {
            Refused::equal(paths.len(), segments.len() / 4, "one chain per room perimeter")?;
            Refused::unless(paths.iter().all(|path| matches!(path.elements().last(), Some(PathEl::ClosePath))), "every chain closes")?;
            paths.iter().try_for_each(|path| Refused::near(path.perimeter(TOLERANCE.get()), 24.0, 0.01, "each ring's perimeter equals its room's"))?;
            Ok(digest([paths.len().to_le_bytes()]))
        },
    ))
    .chain(
        Case::per_call(
            STROKES,
            |count| Id::new("clip", "concave", Size::new(u64::from(count), "strokes")),
            |count| {
                let rooms = Notched::new(count / CHORDS);
                let elements = rooms.rows().map(|(origin, _)| stroke(&Line::new(origin - Vec2::new(1.0, 0.0), origin + Vec2::new(9.0, 0.0)), PEN)).collect::<Vec<_>>();
                (rooms, elements)
            },
            |(_, elements)| elements.clone(),
            |(rooms, _), elements| cleanup::clip(elements, &rooms.region, Side::Inside, TOLERANCE),
            |(rooms, _), clipped| {
                let kept = clipped.as_ref().map_err(Refused::joining("clip refused the strokes"))?;
                let pieces = stroke_paths(kept).map(|path| path.subpaths().count()).sum::<usize>();
                let length = stroke_paths(kept).flat_map(|path| path.segments()).map(|segment| segment.arclen(TOLERANCE.get())).sum::<f64>();
                Refused::equal(pieces, (24 * rooms.count).strict_cast::<usize>(), "the notch splits each upper chord in two")?;
                Refused::near(length, 96.0 * f64::from(rooms.count), TOLERANCE.get() * f64::from(24 * rooms.count), "kept chords sum to the analytic length")?;
                Ok(digest([pieces.to_le_bytes()]))
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            ROOMS,
            |count| Id::new("hatch", "concave", Size::new(u64::from(count), "rooms")),
            |count| {
                let rooms = Notched::new(count);
                let expected = rooms
                    .rows()
                    .flat_map(|(origin, row)| {
                        let spans: &[(f64, f64)] = match row {
                            0..8 => &[(0.0, 8.0)],
                            _ => &[(0.0, 2.0), (6.0, 8.0)],
                        };
                        spans.iter().map(move |&(left, right)| [origin + Vec2::new(left, 0.0), origin + Vec2::new(right, 0.0)])
                    })
                    .map(|ends| must(key(ends).ok_or("fixture hatch off the grid")))
                    .sorted_unstable()
                    .collect::<Vec<_>>();
                let pattern = Pattern {
                    families: nev![must(Family::try_new(Descriptor { angle: Angle::ZERO, origin: Point::new(0.0, FIRST_ROW), delta: Vec2::new(0.0, ROW_PITCH), dashes: None }))],
                    target: Target::Model,
                };
                (rooms, pattern, expected)
            },
            |(rooms, pattern, _)| hatches::expand(&rooms.region, pattern, Placement::default(), TOLERANCE),
            |(rooms, _, expected), expanded| {
                let rows = expanded.as_ref().map_err(Refused::joining("hatch expansion refused the rooms"))?;
                let mut keys = rows.segments().map(|segment| key([segment.start(), segment.end()])).collect::<Option<Vec<_>>>().or_refuse("hatch span off the fixture grid")?;
                let length = 96.0 * f64::from(rooms.count);
                Refused::near(rows.perimeter(TOLERANCE.get()), length, 1.0e-6 * length, "hatch spans sum to the clipped row length")?;
                keys.sort_unstable();
                Refused::unless(&keys == expected, "the concavity splits each upper row in two")?;
                Ok(digest(expected.iter().flatten().map(|word| word.to_le_bytes())))
            },
        )
        .map(Case::pooled),
    )
    .chain(Case::new(
        ROOMS,
        |count| Id::new("region-offset", "rooms", Size::new(u64::from(count), "rooms")),
        |count| {
            let rectangles = (0..count).flat_map(|index| Rect::from_origin_size(grid_origin(index, PITCH), (8.0, 4.0)).path_elements(0.0)).collect::<BezPath>();
            Footprints { region: must(Region::new(rectangles, FillRule::NonZero, TOLERANCE)), rooms: count }
        },
        |footprints| regions::offset(&footprints.region, OFFSET, Side::Outside, Join::Miter, MiterLimit::DEFAULT, TOLERANCE),
        |footprints, grown| {
            let region = grown.as_ref().or_refuse("offset refused the rooms")?;
            let margin = 2.0 * OFFSET.get();
            let expected = (8.0 + margin) * (4.0 + margin) * f64::from(footprints.rooms);
            Refused::equal(region.contours.len(), footprints.rooms.strict_cast::<usize>(), "each room grows into one footprint")?;
            Refused::near(region.area().abs(), expected, 1.0e-6 * expected, "mitred offset area equals the grown rectangles")?;
            Ok(digest([region.contours.len().to_le_bytes()]))
        },
    ))
    .chain(Case::new(
        iproduct!(Phase::VARIANTS, SEGMENTS),
        |(&phase, count)| Id::new("stroke-dash", phase.into(), Size::new(u64::from(count), "segments")),
        |(&phase, count)| {
            let (alignment, dashes) = match phase {
                Phase::Start => (Alignment::Start { dash_offset: as_const!(NonNaNFinite, 1.0) }, count / 2 * 5 + 1),
                Phase::Corners => (Alignment::Corners { angle: must(Deflection::try_new(Angle::new::<degree>(45.0))) }, 3 * count + 1),
            };
            let step = |index: u32| Point::new(STEP * f64::from(index.div_ceil(2)), STEP * f64::from(index / 2));
            Dashing {
                path: iter::once(PathEl::MoveTo(Point::ORIGIN)).chain((1..=count).map(step).map(PathEl::LineTo)).collect(),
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
    ))
    .chain(Case::per_call(
        SEGMENTS,
        |count| Id::new("drawing-transform", "nested", Size::new(u64::from(count), "elements")),
        |count| {
            let square = |origin: Point, inset: f64| must(Region::new(Rect::new(origin.x + inset, origin.y + inset, origin.x + 10.0 - inset, origin.y + 10.0 - inset), FillRule::NonZero, TOLERANCE));
            let elements = (0..count / GROUP)
                .map(|index| {
                    let origin = grid_origin(index, PITCH);
                    let rows = (0..GROUP)
                        .map(|row| {
                            let height = origin.y + 1.0 + f64::from(row);
                            stroke(&Line::new((origin.x + 1.0, height), (origin.x + 9.0, height)), PEN)
                        })
                        .collect::<Vec<_>>();
                    Element::Clip { region: square(origin, 0.0), keep: Side::Inside, elements: vec![Element::Clip { region: square(origin, 0.5), keep: Side::Inside, elements: rows.into() }].into() }
                })
                .collect::<Vec<_>>();
            let placement = must(Placement::try_new(Affine::rotate(0.5).then_scale(2.0).then_translate(Vec2::new(100.0, -50.0))));
            let original = points(&elements);
            Nested { elements, original, placement, inverse: must(Placement::try_new(placement.inverse())) }
        },
        |nested| nested.elements.clone(),
        |nested, elements| transform(elements, nested.placement),
        |nested, moved| {
            let moved = moved.as_ref().map_err(Refused::joining("transform refused the elements"))?;
            let returned = points(&transform(moved.clone(), nested.inverse).map_err(Refused::joining("inverse transform refused the elements"))?);
            Refused::equal(returned.len(), nested.original.len(), "every point survives the round trip")?;
            Refused::unless(iter::zip(&returned, &nested.original).all(|(found, &wanted)| found.distance(wanted) < 1.0e-7), "the inverse returns the input")?;
            Ok(digest([returned.len().to_le_bytes()]))
        },
    ))
}
