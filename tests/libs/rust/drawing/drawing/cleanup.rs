use std::sync::Arc;

use approx::assert_abs_diff_eq;
use color::{OpaqueColor, Srgb};
use kurbo::{BezPath, Line, PathEl, PathSeg, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::nev;
use parlance::{FontFamily, GenericFamily};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::{Color, Content, Descriptor, Element, Family, Path, Pattern, Pen, Placement, Region, Side, Target, Text, Width, cleanup};
use rstest::rstest;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tol(value: f64) -> Result<StrictlyPositiveFinite, Failure> { Ok(StrictlyPositiveFinite::new(value)?) }

fn pen(red: f32) -> Result<Pen, Failure> { Ok(Pen { width: Width::try_new(0.25)?, color: Color::Srgb(OpaqueColor::<Srgb>::new([red, 0.0, 0.0])), .. }) }

fn stroke_line(p0: (f64, f64), p1: (f64, f64), red: f32) -> Result<Element, Failure> {
    Ok(Element::Stroke { path: Path::try_new(Line::new(p0, p1).to_path(1e-4))?, pen: pen(red)?, linetype: None })
}

#[stacksafe::stacksafe]
fn total_stroke_length(elements: &[Element]) -> f64 {
    elements
        .iter()
        .map(|element| match element {
            Element::Stroke { path, .. } => path.segments().map(|seg| seg.perimeter(1e-4)).sum(),
            Element::Clip { elements: inner, .. } => total_stroke_length(inner),
            Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } => 0.0,
        })
        .sum()
}

#[rstest]
#[case::inside(Side::Inside, 4.0, 16.0)]
#[case::outside(Side::Outside, 6.0, 84.0)]
#[stacksafe::stacksafe]
fn clip_trims_strokes_fills_hatches_and_wraps_maskable_elements(#[case] side: Side, #[case] want_stroke: f64, #[case] want_fill_area: f64) -> Result<(), Failure> {
    let tolerance = tol(1e-4)?;
    let mask = Region::new(Rect::new(3.0, 3.0, 7.0, 7.0), FillRule::NonZero, tolerance)?;
    let full_square = Region::new(Rect::new(0.0, 0.0, 10.0, 10.0), FillRule::NonZero, tolerance)?;
    let pattern = Pattern { families: nev![Family::try_new(Descriptor { angle: 0.0, origin: Point::ORIGIN, delta: Vec2::new(0.0, 2.0), dashes: None })?], target: Target::Model };
    let text = Text {
        content: Arc::from("NOTE"),
        family: FontFamily::Single(GenericFamily::SansSerif.into()),
        size: StrictlyPositiveFinite::new(2.5)?,
        placement: Placement::default(),
        ..
    };
    let elements = vec![
        stroke_line((0.0, 5.0), (10.0, 5.0), 1.0)?,
        Element::Fill { region: full_square.clone(), color: pen(0.5)?.color, .. },
        Element::Hatch { region: full_square, pattern, placement: Placement::default(), pen: pen(0.2)? },
        Element::Text { text, color: pen(0.0)?.color, .. },
        Element::Placed { content: Content::Svg(Arc::from(b"<svg/>".as_slice())), placement: Placement::default(), .. },
    ];
    let clipped = cleanup::clip(elements, &mask, side, tolerance)?;
    assert_abs_diff_eq!(total_stroke_length(&clipped), want_stroke, epsilon = 1e-2);
    let fill_area = clipped
        .iter()
        .find_map(|el| match el {
            Element::Fill { region, .. } => Some(region.area().abs()),
            _ => None,
        })
        .ok_or(Failure::Missing("clipped Fill"))?;
    assert_abs_diff_eq!(fill_area, want_fill_area, epsilon = 1e-2);
    let grouped_maskable = clipped
        .iter()
        .find_map(|el| match el {
            Element::Clip { keep, elements: inner, .. } if *keep == side => Some(inner.len()),
            _ => None,
        })
        .ok_or(Failure::Missing("wrapped maskable Clip"))?;
    assert_eq!(grouped_maskable, 2, "adjacent Text + Placed must group into one Clip");
    Ok(())
}

#[test]
fn clip_against_empty_region_short_circuits_by_side() -> Result<(), Failure> {
    let tolerance = tol(1e-4)?;
    let empty = Region::default();
    let elems = vec![stroke_line((0.0, 0.0), (5.0, 0.0), 1.0)?];
    assert_eq!(cleanup::clip(elems.clone(), &empty, Side::Inside, tolerance)?, Vec::<Element>::new());
    assert_eq!(cleanup::clip(elems.clone(), &empty, Side::Outside, tolerance)?, elems);
    Ok(())
}

#[test]
fn coincident_keeps_higher_priority_stroke_and_trims_overlap_only() -> Result<(), Failure> {
    let tolerance = tol(1e-3)?;
    let high = stroke_line((2.0, 0.0), (6.0, 0.0), 1.0)?;
    let low = stroke_line((0.0, 0.0), (10.0, 0.0), 0.0)?;
    let cleaned = cleanup::coincident(
        vec![low, high],
        |el| match el {
            Element::Stroke { pen, .. } if pen.color == Color::Srgb(OpaqueColor::<Srgb>::new([1.0, 0.0, 0.0])) => 1_u8,
            _ => 0_u8,
        },
        tolerance,
    )?;
    assert_abs_diff_eq!(total_stroke_length(&cleaned), 10.0, epsilon = 1e-2);
    let low_len = cleaned
        .iter()
        .filter_map(|el| match el {
            Element::Stroke { path, pen, .. } if pen.color == Color::Srgb(OpaqueColor::<Srgb>::new([0.0, 0.0, 0.0])) => Some(path.segments().map(|seg| seg.perimeter(1e-4)).sum::<f64>()),
            _ => None,
        })
        .sum::<f64>();
    assert_abs_diff_eq!(low_len, 6.0, epsilon = 1e-2);
    Ok(())
}

#[test]
fn coincident_handles_subnormal_segment_without_whisker_nan_panic() -> Result<(), Failure> {
    let tolerance = tol(1e-2)?;
    let subnormal = stroke_line((0.0, 0.0), (1e-315, 0.0), 0.0)?;
    let normal = stroke_line((0.0, 0.0), (10.0, 0.0), 1.0)?;
    let cleaned = cleanup::coincident(vec![subnormal, normal], |_| 0_u8, tolerance)?;
    assert_abs_diff_eq!(total_stroke_length(&cleaned), 10.0, epsilon = 1e-2);
    Ok(())
}

#[test]
fn chain_prefers_straight_continuation_at_t_junction_and_closes_loops() -> Result<(), Failure> {
    let tolerance = tol(1e-3)?;
    let t_junction = [
        PathSeg::Line(Line::new((0.0, 0.0), (5.0, 0.0))),
        PathSeg::Line(Line::new((5.0, 0.0), (5.0, 5.0))),
        PathSeg::Line(Line::new((5.0, 0.0), (10.0, 0.0))),
    ];
    let chained = cleanup::chain(t_junction, tolerance);
    assert_eq!(chained.len(), 2);
    let straight = chained.iter().find(|path| path.perimeter(1e-4) > 8.0).ok_or(Failure::Missing("straight run"))?;
    assert_abs_diff_eq!(straight.perimeter(1e-4), 10.0, epsilon = 1e-3);

    let square_segs = [
        PathSeg::Line(Line::new((0.0, 0.0), (4.0, 0.0))),
        PathSeg::Line(Line::new((4.0, 4.0), (4.0, 0.0))),
        PathSeg::Line(Line::new((0.0, 4.0), (4.0, 4.0))),
        PathSeg::Line(Line::new((0.0, 4.0), (0.0, 0.0))),
    ];
    let looped = cleanup::chain(square_segs, tolerance);
    assert_eq!(looped.len(), 1);
    assert!(matches!(looped[0].elements().last(), Some(PathEl::ClosePath)));
    assert_abs_diff_eq!(looped[0].perimeter(1e-4), 16.0, epsilon = 1e-3);
    Ok(())
}

fn check_coincident_idempotent(spans: &[(f64, f64)]) -> Result<(), Failure> {
    let tolerance = StrictlyPositiveFinite::new(1e-3)?;
    let elements = spans
        .iter()
        .enumerate()
        .map(|(idx, &(origin_x, len))| {
            let path = Path::try_new(Line::new((origin_x, 0.0), (origin_x + len, 0.0)).to_path(1e-4))?;
            Ok(Element::Stroke { path, pen: pen(if idx.is_multiple_of(2) { 1.0 } else { 0.0 })?, linetype: None })
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    let once = cleanup::coincident(elements, |_| 0_u8, tolerance)?;
    let twice = cleanup::coincident(once.clone(), |_| 0_u8, tolerance)?;
    assert_abs_diff_eq!(total_stroke_length(&once), total_stroke_length(&twice), epsilon = 1e-2);
    Ok(())
}

#[property_test]
fn coincident_is_idempotent_on_collinear_overlapping_strokes(#[strategy = prop::collection::vec((0.0_f64..10.0, 0.5_f64..5.0), 1..8)] spans: Vec<(f64, f64)>) {
    if let Err(err) = check_coincident_idempotent(&spans) {
        prop_assert!(false, "{err}");
    }
}

fn check_chain_invariance(flips: &[bool], order: [usize; 4]) -> Result<(), Failure> {
    let tolerance = StrictlyPositiveFinite::new(1e-3)?;
    let base = [
        PathSeg::Line(Line::new((0.0, 0.0), (3.0, 0.0))),
        PathSeg::Line(Line::new((3.0, 0.0), (6.0, 2.0))),
        PathSeg::Line(Line::new((6.0, 2.0), (4.0, 5.0))),
        PathSeg::Line(Line::new((4.0, 5.0), (0.0, 0.0))),
    ];
    let want: f64 = base.iter().map(|seg| seg.perimeter(1e-4)).sum();
    let permuted = order.into_iter().map(|idx| if flips[idx] { base[idx].reverse() } else { base[idx] });
    let chained = cleanup::chain(permuted, tolerance);
    assert_eq!(chained.len(), 1);
    let got: f64 = chained.iter().map(|path: &BezPath| path.perimeter(1e-4)).sum();
    assert_abs_diff_eq!(got, want, epsilon = 1e-3);
    Ok(())
}

#[property_test]
fn chain_preserves_total_perimeter_under_shuffle_and_reversal(#[strategy = prop::collection::vec(any::<bool>(), 4)] flips: Vec<bool>, #[strategy = Just([0_usize, 1, 2, 3]).prop_shuffle()] order: [usize; 4]) {
    if let Err(err) = check_chain_invariance(&flips, order) {
        prop_assert!(false, "{err}");
    }
}
