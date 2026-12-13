use core::hint::black_box;
use core::iter;

use kurbo::{BezPath, Line, ParamCurve as _, PathEl, PathSeg, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::nev;
use rasm_bench::{SeededRng, must};
use rasm_drawing::{Cmyk, Color, Descriptor, Element, Family, Path, Pattern, Pen, Placement, Region, Target, cleanup, hatches};
use typed_floats::as_const;
use typed_floats::tf64::PositiveFinite;
use uom::si::angle::radian;
use uom::si::f64::Angle;

use super::{Case, Measurement, Prepared, checked_keys, coordinate, segment_key, tolerance, value};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Accuracy {
    Exact,
    MicroGap,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    let coincident = |count: u32, accuracy: Accuracy| {
        let pen = Pen { width: as_const!(PositiveFinite, 0.25), color: Color::Cmyk(Cmyk { cyan: 0, magenta: 0, yellow: 0, black: 100 }), .. };
        let originals = (0..count / 2)
            .map(|index| {
                let origin = tile(index);
                Line::new(origin, origin + Vec2::new(8.0, 0.0))
            })
            .collect::<Vec<_>>();
        let offsets = {
            let mut rng = SeededRng::new(0x00FA_CADE);
            iter::repeat_with(move || match accuracy {
                Accuracy::Exact => 0.0,
                Accuracy::MicroGap => 0.000_05 * (1.0 + rng.next_f64()),
            })
        };
        let stroke = |line: Line| Element::Stroke { path: must(Path::try_new(line.to_path(tolerance().get()))), pen: pen.clone(), linetype: None };
        let elements = originals
            .iter()
            .copied()
            .zip(offsets)
            .flat_map(|(line, offset)| {
                let near = Line::new(line.p0 + Vec2::new(0.0, offset), line.p1 + Vec2::new(0.0, offset * 1.5));
                [line, near].map(stroke)
            })
            .collect::<Vec<_>>();
        Prepared::new(
            move || value(cleanup::coincident(black_box(elements.clone()), |_| (), tolerance())),
            |kept| {
                assert_eq!(kept.len(), originals.len(), "one drafting stroke remains per near-collinear pair");
                let actual = kept
                    .iter()
                    .filter_map(|element| match element {
                        Element::Stroke { path, .. } => Some(path),
                        Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
                    })
                    .flat_map(|path| path.segments())
                    .map(|segment| {
                        assert!((segment.end().distance(segment.start()) - 8.0).abs() < tolerance().get(), "cleanup must preserve the full unduplicated span");
                        segment_key([segment.start(), segment.end()])
                    });
                checked_keys(originals.iter().map(|line| segment_key([line.p0, line.p1])), actual)
            },
        )
    };
    let cycles = |count: u32, accuracy: Accuracy| {
        let rooms = (0..count / 8)
            .map(|index| {
                let origin = tile(index);
                [Rect::new(origin.x, origin.y, origin.x + 8.0, origin.y + 4.0), Rect::new(origin.x + 3.0, origin.y + 2.0, origin.x + 11.0, origin.y + 6.0)]
            })
            .collect::<Vec<_>>();
        let gap = match accuracy {
            Accuracy::Exact => 0.0,
            Accuracy::MicroGap => 0.000_2,
        };
        let segments = rooms
            .iter()
            .flatten()
            .flat_map(|&Rect { x0, y0, x1, y1 }| {
                let corners = [Point::new(x0, y0), Point::new(x1, y0), Point::new(x1, y1), Point::new(x0, y1)];
                iter::zip(corners, corners.into_iter().cycle().skip(1)).map(move |(start, end)| PathSeg::Line(Line::new(start + (end - start).normalize() * gap, end)))
            })
            .collect::<Vec<_>>();
        Prepared::new(
            move || {
                let paths = cleanup::chain(black_box(segments.iter().copied()), tolerance());
                let region = must(Region::new(paths.iter().flat_map(BezPath::iter).collect::<BezPath>(), FillRule::NonZero, tolerance()));
                (paths, region)
            },
            |(paths, region)| {
                let rectangle_key = |rect: Rect| segment_key([rect.origin(), Point::new(rect.x1, rect.y1)]);
                assert_eq!(paths.len(), rooms.len() * 2, "one connected chain per source room perimeter");
                assert!(paths.iter().all(|path| matches!(path.elements().last(), Some(PathEl::ClosePath))), "all room boundary chains must be closed");
                assert_eq!(region.contours.len(), rooms.len(), "one outer cycle per pair of crossing room perimeters");
                let expected_area = f64::from(count / 8) * 54.0;
                assert!((region.area().abs() - expected_area).abs() < f64::from(count / 8) * 0.02, "planar topology subtracts each ten-square-unit shared span from the two room footprints");
                let expected = rooms.iter().map(|[first, second]| {
                    let [x0, y0, x1, y1] = rectangle_key(first.union(*second));
                    [x0, y0, x1, y1, coordinate(54.0)]
                });
                let actual = region.contours.iter().map(|contour| {
                    let area = contour.path.area().abs();
                    assert!((area - 54.0).abs() < 0.02, "two eight-by-four rooms with a five-by-two overlap have a 54-square-unit outer footprint");
                    let [x0, y0, x1, y1] = rectangle_key(contour.path.bounding_box());
                    [x0, y0, x1, y1, coordinate(area.round())]
                });
                checked_keys(expected, actual)
            },
        )
    };
    [2_000, 50_000]
        .into_iter()
        .flat_map(move |count| {
            [("exact", Accuracy::Exact), ("micro-gap", Accuracy::MicroGap)].into_iter().flat_map(move |(regime, accuracy)| {
                [
                    Case::new(format!("cleanup/{regime}/{count}"), Measurement::Timing, move || coincident(count, accuracy)),
                    Case::new(format!("regions/{regime}/{count}"), Measurement::Native, move || cycles(count, accuracy)),
                ]
            })
        })
        .chain([50, 1250].map(|count| Case::new(format!("hatch/concave/{count}"), Measurement::Timing, move || hatch(count))))
}

fn tile(index: u32) -> Point { Point::new(f64::from(index % 128) * 12.0, f64::from(index / 128) * 12.0) }

fn hatch(count: u32) -> Prepared {
    let origins = (0..count).map(tile).collect::<Vec<_>>();
    let contours = origins
        .iter()
        .flat_map(|&origin| {
            let corners = [(0.0, 0.0), (8.0, 0.0), (8.0, 8.0), (6.0, 8.0), (6.0, 4.0), (2.0, 4.0), (2.0, 8.0), (0.0, 8.0)].map(|(x, y)| origin + Vec2::new(x, y));
            iter::once(PathEl::MoveTo(corners[0])).chain(corners.into_iter().skip(1).map(PathEl::LineTo)).chain([PathEl::ClosePath])
        })
        .collect::<BezPath>();
    let region = must(Region::new(contours, FillRule::NonZero, tolerance()));
    let pattern = Pattern { families: nev![must(Family::try_new(Descriptor { angle: Angle::new::<radian>(0.0), origin: Point::new(0.0, 0.25), delta: Vec2::new(0.0, 0.5), dashes: None }))], target: Target::Model };
    Prepared::new(
        move || value(hatches::expand(black_box(&region), black_box(&pattern), Placement::default(), tolerance())),
        |actual| {
            let expected = origins.iter().flat_map(|&origin| {
                (0..16).flat_map(move |row| {
                    let level = 0.5_f64.mul_add(f64::from(row), 0.25);
                    let ranges = match row {
                        0..=7 => [Some((0.0, 8.0)), None],
                        _ => [Some((0.0, 2.0)), Some((6.0, 8.0))],
                    };
                    ranges.into_iter().flatten().map(move |(left, right)| segment_key([origin + Vec2::new(left, level), origin + Vec2::new(right, level)]))
                })
            });
            assert_eq!(actual.segments().count(), must(usize::try_from(count * 24)), "the concavity splits the top eight hatch lines into two spans");
            assert!((f64::from(count).mul_add(-96.0, actual.perimeter(tolerance().get()))).abs() < 0.01, "hatch clipping must remove all spans within the notches");
            checked_keys(expected, actual.segments().map(|segment| segment_key([segment.start(), segment.end()])))
        },
    )
}
