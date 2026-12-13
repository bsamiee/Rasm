use std::sync::Arc;

use approx::assert_abs_diff_eq;
use color::{OpaqueColor, Srgb};
use kurbo::{Line, ParamCurve as _, PathEl, PathSeg, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::nev;
use parlance::{FontFamily, GenericFamily};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::{Color, Content, Descriptor, Element, Family, Path, Pattern, Pen, Placement, Region, Side, Target, Text, cleanup};
use rstest::rstest;
use typed_floats::as_const;
use uom::si::angle::radian;
use uom::si::f64::Angle;

use crate::{Failure, Missing, TOLERANCE, sample_glyph_run};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn pen(red: f32) -> Pen { Pen { width: as_const!(PositiveFinite, 0.25), color: Color::Srgb(OpaqueColor::<Srgb>::new([red, 0.0, 0.0])), .. } }

fn stroke_line(p0: (f64, f64), p1: (f64, f64), red: f32) -> Result<Element, Failure> { Ok(Element::Stroke { path: Path::try_new(Line::new(p0, p1).to_path(1.0e-4))?, pen: pen(red), linetype: None }) }

#[stacksafe::stacksafe]
fn total_stroke_length(elements: &[Element]) -> f64 {
    elements
        .iter()
        .map(|element| match element {
            Element::Stroke { path, .. } => path.segments().map(|seg| seg.perimeter(1.0e-4)).sum(),
            Element::Clip { elements: inner, .. } => total_stroke_length(inner),
            Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } => 0.0,
        })
        .sum()
}

#[rstest]
#[case::inside(Side::Inside, 4.0, 16.0, 4.0)]
#[case::outside(Side::Outside, 6.0, 84.0, 2.0)]
#[stacksafe::stacksafe]
fn clip_trims_strokes_fills_hatches_and_wraps_maskable_elements(#[case] side: Side, #[case] want_stroke: f64, #[case] want_fill_area: f64, #[case] want_nested: f64) -> Result<(), Failure> {
    let mask = Region::new(Rect::new(3.0, 3.0, 7.0, 7.0), FillRule::NonZero, TOLERANCE)?;
    let full_square = Region::new(Rect::new(0.0, 0.0, 10.0, 10.0), FillRule::NonZero, TOLERANCE)?;
    let pattern = Pattern { families: nev![Family::try_new(Descriptor { angle: Angle::new::<radian>(0.0), origin: Point::ORIGIN, delta: Vec2::new(0.0, 2.0), dashes: None })?], target: Target::Model };
    let text = Text { content: Arc::from("NOTE"), family: FontFamily::Single(GenericFamily::SansSerif.into()), size: as_const!(StrictlyPositiveFinite, 2.5), placement: Placement::default(), .. };
    let nested_mask = Region::new(Rect::new(2.0, 4.0, 8.0, 6.0), FillRule::NonZero, TOLERANCE)?;
    let maskable = vec![
        Element::Text { text, color: pen(0.0).color, .. },
        Element::Glyphs { run: sample_glyph_run(Target::Model, Placement::default()), color: pen(0.0).color, .. },
        Element::Placed { content: Content::Svg(Arc::from(b"<svg/>".as_slice())), placement: Placement::default(), .. },
    ];
    let elements = vec![
        stroke_line((0.0, 5.0), (10.0, 5.0), 1.0)?,
        Element::Fill { region: full_square.clone(), color: pen(0.5).color, .. },
        Element::Hatch { region: full_square, pattern, placement: Placement::default(), pen: pen(0.2) },
        maskable[0].clone(),
        maskable[1].clone(),
        maskable[2].clone(),
        Element::Clip { region: nested_mask.clone(), keep: Side::Inside, elements: vec![stroke_line((2.0, 5.0), (8.0, 5.0), 0.0)?].into() },
    ];
    let clipped = cleanup::clip(elements, &mask, side, TOLERANCE)?;
    let (path, [fill, hatch], (wrapping_mask, keep, inner), (existing_mask, existing_side, nested)) = match &clipped {
        [
            Element::Stroke { path, .. },
            Element::Fill { region: fill, .. },
            Element::Hatch { region: hatch, .. },
            Element::Clip { region: wrapping_mask, keep, elements: inner },
            Element::Clip { region: existing_mask, keep: existing_side, elements: nested },
        ] => Ok((path, [fill, hatch], (wrapping_mask, keep, inner), (existing_mask, existing_side, nested))),
        _ => Err(Failure::Missing(Missing::ClippedElements)),
    }?;
    assert_abs_diff_eq!(path.perimeter(1.0e-4), want_stroke, epsilon = 1.0e-2);
    assert_abs_diff_eq!([fill, hatch].map(|area| area.area().abs()), [want_fill_area; 2], epsilon = 1.0e-2);
    assert_eq!((wrapping_mask, *keep, inner.as_slice()), (&mask, side, maskable.as_slice()));
    assert_eq!((existing_mask, *existing_side), (&nested_mask, Side::Inside));
    assert_abs_diff_eq!(total_stroke_length(nested), want_nested, epsilon = 1.0e-2);
    Ok(())
}

#[test]
fn clip_against_empty_region_short_circuits_by_side() -> Result<(), Failure> {
    let empty = Region::default();
    let elems = vec![stroke_line((0.0, 0.0), (5.0, 0.0), 1.0)?];
    assert_eq!(cleanup::clip(elems.clone(), &empty, Side::Inside, TOLERANCE)?, Vec::<Element>::new());
    assert_eq!(cleanup::clip(elems.clone(), &empty, Side::Outside, TOLERANCE)?, elems);
    Ok(())
}

#[test]
fn coincident_keeps_higher_priority_stroke_and_trims_overlap_only() -> Result<(), Failure> {
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-3);
    let high = stroke_line((2.0, 0.0), (6.0, 0.0), 1.0)?;
    let low = stroke_line((0.0, 0.0), (10.0, 0.0), 0.0)?;
    let cleaned = cleanup::coincident(
        vec![low, high],
        |el| match el {
            Element::Stroke { pen, .. } if pen.color == Color::Srgb(OpaqueColor::<Srgb>::new([1.0, 0.0, 0.0])) => 1_u8,
            Element::Stroke { .. } | Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => 0_u8,
        },
        tolerance,
    )?;
    assert_abs_diff_eq!(total_stroke_length(&cleaned), 10.0, epsilon = 1.0e-2);
    let low_len = cleaned
        .iter()
        .filter_map(|el| match el {
            Element::Stroke { path, pen, .. } if pen.color == Color::Srgb(OpaqueColor::<Srgb>::new([0.0, 0.0, 0.0])) => Some(path.segments().map(|seg| seg.perimeter(1.0e-4)).sum::<f64>()),
            Element::Stroke { .. } | Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
        })
        .sum::<f64>();
    assert_abs_diff_eq!(low_len, 6.0, epsilon = 1.0e-2);
    Ok(())
}

#[test]
#[stacksafe::stacksafe]
fn coincident_preserves_nested_clips_while_trimming_overlapping_strokes() -> Result<(), Failure> {
    let region = Region::new(Rect::new(0.0, -1.0, 10.0, 1.0), FillRule::NonZero, TOLERANCE)?;
    let group = |elements: Vec<Element>| Element::Clip { region: region.clone(), keep: Side::Inside, elements: elements.into() };
    let elements = vec![group(vec![group(vec![stroke_line((0.0, 0.0), (5.0, 0.0), 0.0)?])]), group(vec![stroke_line((2.0, 0.0), (10.0, 0.0), 1.0)?])];
    let cleaned = cleanup::coincident(elements, |_| 0_u8, TOLERANCE)?;
    let [Element::Clip { elements: first, .. }, Element::Clip { elements: second, .. }] = cleaned.as_slice() else { return Err(Failure::Missing(Missing::ClippedElements)) };
    let [Element::Clip { elements: inner, .. }] = first.as_slice() else { return Err(Failure::Missing(Missing::ClippedElements)) };
    assert_abs_diff_eq!(total_stroke_length(inner) + total_stroke_length(second), 10.0, epsilon = 1.0e-2);
    Ok(())
}

#[test]
fn coincident_handles_subnormal_segment_without_whisker_nan_panic() -> Result<(), Failure> {
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-2);
    let subnormal = stroke_line((0.0, 0.0), (1.0e-315, 0.0), 0.0)?;
    let normal = stroke_line((0.0, 0.0), (10.0, 0.0), 1.0)?;
    let cleaned = cleanup::coincident(vec![subnormal, normal], |_| 0_u8, tolerance)?;
    assert_abs_diff_eq!(total_stroke_length(&cleaned), 10.0, epsilon = 1.0e-2);
    Ok(())
}

#[test]
fn chain_prefers_straight_continuation_at_t_junction() {
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-3);
    let t_junction = [PathSeg::Line(Line::new((0.0, 0.0), (5.0, 0.0))), PathSeg::Line(Line::new((5.0, 0.0), (5.0, 5.0))), PathSeg::Line(Line::new((5.0, 0.0), (10.0, 0.0)))];
    let chained = cleanup::chain(t_junction, tolerance);
    assert_eq!(chained.len(), 2);
    let lengths = chained.iter().map(|path| path.perimeter(1.0e-4)).collect::<Vec<_>>();
    assert_abs_diff_eq!([lengths[0].min(lengths[1]), lengths[0].max(lengths[1])], [5.0, 10.0], epsilon = 1.0e-3);
}

#[property_test]
fn coincident_preserves_single_coverage_under_repeated_cleanup(#[strategy = prop::collection::vec((0_u32..10, 1_u32..6), 1..8)] spans: Vec<(u32, u32)>) {
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-3);
    let elements = spans.iter().map(|&(origin_x, len)| stroke_line((f64::from(origin_x), 0.0), (f64::from(origin_x + len), 0.0), 0.0)).try_collect::<Vec<_>>()?;
    let once = cleanup::coincident(elements, |_| 0_u8, tolerance).map_err(Failure::from)?;
    let twice = cleanup::coincident(once.clone(), |_| 0_u8, tolerance).map_err(Failure::from)?;
    let expected = (0_u32..15).map(|cell| usize::from(spans.iter().any(|&(start, len)| (start..start + len).contains(&cell)))).collect::<Vec<_>>();
    let [(first_coverage, first_length), (second_coverage, second_length)] = [once, twice].map(|cleaned| {
        let segments = cleaned
            .iter()
            .filter_map(|element| match element {
                Element::Stroke { path, .. } => Some(path.segments()),
                Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
            })
            .flatten()
            .collect::<Vec<_>>();
        let got = (0_u32..15)
            .map(|cell| {
                let middle = f64::from(cell) + 0.5;
                segments
                    .iter()
                    .filter(|segment| {
                        let (start, end) = (segment.start().x, segment.end().x);
                        (start.min(end)..start.max(end)).contains(&middle)
                    })
                    .count()
            })
            .collect::<Vec<_>>();
        (got, total_stroke_length(&cleaned))
    });
    let length = expected.iter().map(|&present| f64::from(u8::from(present != 0))).sum::<f64>();
    assert_eq!([first_coverage, second_coverage], [expected.clone(), expected], "each covered unit interval must have exactly one stroke");
    assert_abs_diff_eq!([first_length, second_length], [length; 2], epsilon = 1.0e-2);
}

#[property_test]
fn chain_preserves_undirected_cycle_under_shuffle_and_reversal(flips: [bool; 4], #[strategy = Just([0_usize, 1, 2, 3]).prop_shuffle()] order: [usize; 4]) {
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-3);
    let base = [
        PathSeg::Line(Line::new((0.0, 0.0), (3.0, 0.0))),
        PathSeg::Line(Line::new((3.0, 0.0), (6.0, 2.0))),
        PathSeg::Line(Line::new((6.0, 2.0), (4.0, 5.0))),
        PathSeg::Line(Line::new((4.0, 5.0), (0.0, 0.0))),
    ];
    let permuted = order.into_iter().map(|idx| if flips[idx] { base[idx].reverse() } else { base[idx] });
    let chained = cleanup::chain(permuted, tolerance);
    let [looped] = <&[_; 1]>::try_from(chained.as_slice()).map_err(|_| Failure::Missing(Missing::OneConnectedCycle))?;
    assert_eq!(looped.elements().last(), Some(&PathEl::ClosePath));
    let got = looped.segments().collect::<Vec<_>>();
    assert_eq!(got.len(), base.len());
    assert_eq!(base.map(|segment| got.iter().filter(|&&held| held == segment || held == segment.reverse()).count()), [1; 4]);
}
