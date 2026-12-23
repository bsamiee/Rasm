use core::cmp;
use core::panic::Location;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use kurbo::{Line, ParamCurve as _, PathEl, PathSeg, Rect, Shape as _};
use linesweeper::FillRule;
use parlance::{FontFamily, GenericFamily};
use proptest::property_test;
use proptest::strategy::Just;
use rasm_drawing::regions::Region;
use rasm_drawing::text::Text;
use rasm_drawing::{Content, Element, Placement, Side, Target, cleanup};
use rstest::rstest;
use typed_floats::as_const;

use crate::{Failure, TOLERANCE, horizontal_pattern, line_path, pen, sample_glyph_run, srgb};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[stacksafe::stacksafe]
fn total_stroke_length(elements: &[Element]) -> f64 {
    elements
        .iter()
        .map(|element| match element {
            Element::Stroke { path, .. } => path.perimeter(TOLERANCE.get()),
            Element::Clip { elements: inner, .. } => total_stroke_length(inner),
            Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } => 0.0,
        })
        .sum()
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn stroke_line(start: (f64, f64), end: (f64, f64), red: f32) -> Result<Element, Failure> { Ok(Element::Stroke { path: line_path(start, end)?, pen: pen([red, 0.0, 0.0]), linetype: None }) }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CLIPPING]

#[rstest]
#[case::inside(Side::Inside, 4.0, 16.0, 4.0)]
#[case::outside(Side::Outside, 6.0, 84.0, 2.0)]
#[stacksafe::stacksafe]
fn clip_trims_strokes_fills_hatches_and_wraps_maskable_elements(#[case] side: Side, #[case] want_stroke: f64, #[case] want_fill_area: f64, #[case] want_nested: f64) -> Result<(), Failure> {
    let mask = Region::new(Rect::new(3.0, 3.0, 7.0, 7.0), FillRule::NonZero, TOLERANCE)?;
    let full_square = Region::new(Rect::new(0.0, 0.0, 10.0, 10.0), FillRule::NonZero, TOLERANCE)?;
    let pattern = horizontal_pattern(Target::Model)?;
    let text = Text { content: Arc::from("NOTE"), family: FontFamily::Single(GenericFamily::SansSerif.into()), size: as_const!(StrictlyPositiveFinite, 2.5), placement: Placement::default(), .. };
    let nested_mask = Region::new(Rect::new(2.0, 4.0, 8.0, 6.0), FillRule::NonZero, TOLERANCE)?;
    let maskable = [Element::Text { text, color: srgb([0.0; 3]), .. }, Element::Glyphs { run: sample_glyph_run(Target::Model, Placement::default()), color: srgb([0.0; 3]), .. }, Element::Placed {
        content: Content::Svg(Arc::from(b"<svg/>".as_slice())),
        placement: Placement::default(),
        ..
    }];
    let elements = [stroke_line((0.0, 5.0), (10.0, 5.0), 1.0)?, Element::Fill { region: full_square.clone(), color: srgb([0.5, 0.0, 0.0]), .. }, Element::Hatch {
        region: full_square,
        pattern,
        placement: Placement::default(),
        pen: pen([0.2, 0.0, 0.0]),
    }]
    .into_iter()
    .chain(maskable.iter().cloned())
    .chain([Element::Clip { region: nested_mask.clone(), keep: Side::Inside, elements: vec![stroke_line((2.0, 5.0), (8.0, 5.0), 0.0)?].into() }])
    .collect::<Vec<_>>();
    let clipped = cleanup::clip(elements, &mask, side, TOLERANCE)?;
    let (path, [fill, hatch], (wrapping_mask, keep, inner), (existing_mask, existing_side, nested)) = match &clipped {
        [
            Element::Stroke { path, .. },
            Element::Fill { region: fill, .. },
            Element::Hatch { region: hatch, .. },
            Element::Clip { region: wrapping_mask, keep, elements: inner },
            Element::Clip { region: existing_mask, keep: existing_side, elements: nested },
        ] => Ok((path, [fill, hatch], (wrapping_mask, keep, inner), (existing_mask, existing_side, nested))),
        _ => Err(Failure::Missing(Location::caller())),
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
    assert_eq!(cleanup::clip(elems.clone(), &empty, Side::Inside, TOLERANCE)?, []);
    assert_eq!(cleanup::clip(elems.clone(), &empty, Side::Outside, TOLERANCE)?, elems);
    Ok(())
}

// --- [COINCIDENT_STROKES]

#[test]
fn coincident_keeps_higher_priority_stroke_and_trims_overlap_only() -> Result<(), Failure> {
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-3);
    let high = stroke_line((2.0, 0.0), (6.0, 0.0), 1.0)?;
    let low = stroke_line((0.0, 0.0), (10.0, 0.0), 0.0)?;
    let cleaned = cleanup::coincident(vec![low, high], |element| u8::from(matches!(element, Element::Stroke { pen, .. } if pen.color == srgb([1.0, 0.0, 0.0]))), tolerance)?;
    assert_abs_diff_eq!(total_stroke_length(&cleaned), 10.0, epsilon = 1.0e-2);
    let low_len = cleaned
        .iter()
        .filter_map(|element| match element {
            Element::Stroke { path, pen, .. } => (pen.color == srgb([0.0; 3])).then(|| path.perimeter(TOLERANCE.get())),
            Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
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
    let (inner, second) = match &cleaned {
        [Element::Clip { elements: first, .. }, Element::Clip { elements: second, .. }] if let Some([Element::Clip { elements: inner, .. }]) = first.as_array::<1>() => Ok((inner, second)),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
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

#[property_test]
fn coincident_preserves_single_coverage_under_repeated_cleanup(#[strategy = proptest::collection::vec((0_u32..10, 1_u32..6), 1..8)] spans: Vec<(u32, u32)>) {
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-3);
    let elements = spans.iter().map(|&(origin_x, len)| stroke_line((f64::from(origin_x), 0.0), (f64::from(origin_x + len), 0.0), 0.0)).collect::<Result<Vec<_>, _>>()?;
    let once = cleanup::coincident(elements, |_| 0_u8, tolerance).map_err(Failure::from)?;
    let twice = cleanup::coincident(once.clone(), |_| 0_u8, tolerance).map_err(Failure::from)?;
    let expected = (0_u32..15).map(|cell| usize::from(spans.iter().any(|&(start, len)| (start..start + len).contains(&cell)))).collect::<Vec<_>>();
    let length = expected.iter().filter(|&&present| present != 0).map(|_| 1.0).sum::<f64>();
    [once, twice].iter().for_each(|cleaned| {
        let segments = cleaned
            .iter()
            .filter_map(|element| match element {
                Element::Stroke { path, .. } => Some(path.segments()),
                Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
            })
            .flatten()
            .collect::<Vec<_>>();
        let coverage = (0_u32..15)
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
        assert_eq!(coverage, expected, "each covered unit interval must have exactly one stroke");
        assert_abs_diff_eq!(total_stroke_length(cleaned), length, epsilon = 1.0e-2);
    });
}

// --- [PATH_CHAINING]

#[test]
fn chain_prefers_straight_continuation_at_t_junction() -> Result<(), Failure> {
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-3);
    let t_junction = [PathSeg::Line(Line::new((0.0, 0.0), (5.0, 0.0))), PathSeg::Line(Line::new((5.0, 0.0), (5.0, 5.0))), PathSeg::Line(Line::new((5.0, 0.0), (10.0, 0.0)))];
    let chained = cleanup::chain(t_junction, tolerance);
    let [first, second] = chained.iter().map(|path| path.perimeter(TOLERANCE.get())).collect_array().ok_or(Location::caller())?;
    assert_abs_diff_eq!(cmp::minmax_by(first, second, f64::total_cmp), [5.0, 10.0], epsilon = 1.0e-3);
    Ok(())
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
    let [looped] = chained.as_array::<1>().ok_or(Failure::Missing(Location::caller()))?;
    assert_eq!(looped.elements().last(), Some(&PathEl::ClosePath));
    let got = looped.segments().collect_array::<4>().ok_or(Failure::Missing(Location::caller()))?;
    assert_eq!(base.map(|segment| got.iter().filter(|&&held| held == segment || held == segment.reverse()).count()), [1; 4]);
}
