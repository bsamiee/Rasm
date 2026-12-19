use core::num::NonZero;
use core::panic::Location;
use core::{assert_matches, iter};
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use color::{OpaqueColor, Srgb};
use itertools::{EitherOrBoth, Itertools as _};
use kurbo::{BezPath, Circle, Line, ParamCurve as _, PathEl, PathSeg, Point, Shape as _, Size};
use nonempty_collections::nev;
use rasm_drafting::leaders::{Curve, Leader, Leg};
use rasm_drafting::legends::{Entry, Legend, Swatch};
use rasm_drafting::marks::{Breakline, Mark};
use rasm_drafting::symbols::Base;
use rasm_drafting::terminators::Head;
use rasm_drafting::text::{Frame, Label};
use rasm_drafting::tolerances::{Characteristic, Datum, FeatureControl, Modifier, Zone};
use rasm_drafting::{Annotation, Content, DraftingError, Geometry};
use rasm_drawing::text::{Anchor, Baseline, Text};
use rasm_drawing::{Color, Element, Path, Placement};
use rstest::rstest;
use rust_decimal::Decimal;
use typed_floats::as_const;
use uom::ConstZero;
use uom::si::f64::Length;
use uom::si::length::millimeter;

use crate::errors::Failure;
use crate::{Drafting, black_pen, fill_region, first_line, glyph_run, glyph_texts, stroke_path};

// --- [CONSTANTS] -----------------------------------------------------------------------

const SWATCH_SVG: &[u8] = br##"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect x="0" y="0" width="10" height="10" fill="#112233"/></svg>"##;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn leader_with_underline_frame_draws_single_landing_underline_without_double_stroke() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let leader = Leader {
        legs: nev![Leg { tip: Point::new(0.0, 0.0), .. }],
        elbow: Point::new(10.0, 10.0),
        content: Content::Label(Label { content: Arc::from("CALLOUT"), frame: Some(Frame::Underline), .. }),
        curve: Curve::Straight,
    };
    let drawn = drafting.draw([Annotation::Leader(leader)])?;
    let [stroke] = drawn.graphics[0].elements.iter().filter_map(stroke_path).collect_array().ok_or(Location::caller())?;
    let landing = first_line(stroke).ok_or(Location::caller())?;
    let mask = drawn.mask.bounding_box();
    assert_eq!(landing.p0, Point::new(10.0, 10.0));
    assert_abs_diff_eq!(landing.p1.x, mask.x1, epsilon = 1.0e-6);
    assert_abs_diff_eq!(landing.p1.y, mask.y1, epsilon = 1.0e-6);
    assert_eq!(stroke.segments().last().map(|segment| segment.end()), Some(Point::new(10.0, 10.0)));
    Ok(())
}

#[test]
fn spline_leader_places_a_circular_dot_and_approaches_its_horizontal_landing() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let spline_leader = Leader {
        legs: nev![Leg { tip: Point::new(20.0, 0.0), vertices: vec![Point::new(15.0, 4.0)], head: Some(Head::Dot) }],
        elbow: Point::new(5.0, 10.0),
        content: Content::Label(Label { content: Arc::from("LEFT"), .. }),
        curve: Curve::Spline,
    };
    let spline_drawn = drafting.draw([Annotation::Leader(spline_leader)])?;
    let [dot] = spline_drawn.graphics[0].elements.iter().filter_map(fill_region).collect_array().ok_or(Location::caller())?;
    assert_abs_diff_eq!(dot.area().abs(), core::f64::consts::PI * 1.25_f64.powi(2), epsilon = 1.0e-2);
    assert_abs_diff_eq!(dot.bounding_box().center().x, 20.0, epsilon = 1.0e-3);
    assert_abs_diff_eq!(dot.bounding_box().center().y, 0.0, epsilon = 1.0e-3);
    let stroke = spline_drawn.graphics[0].elements.iter().find_map(stroke_path).ok_or(Location::caller())?;
    assert_matches!(stroke.segments().next(), Some(PathSeg::Line(line)) if line == Line::new((5.0, 10.0), (2.0, 10.0)));
    let approach = match stroke.segments().last() {
        Some(PathSeg::Quad(quad)) => Ok(quad),
        Some(PathSeg::Line(_) | PathSeg::Cubic(_)) | None => Err(Failure::Missing(Location::caller())),
    }?;
    assert_eq!(approach.p2, Point::new(5.0, 10.0));
    assert_abs_diff_eq!(approach.p1.y, approach.p2.y, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn feature_control_frame_renders_gdt_characteristic_zone_modifiers_and_datums() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let gdt = FeatureControl {
        at: Point::ORIGIN,
        characteristic: Characteristic::Position,
        zone: Zone::Diameter,
        tolerance: Length::new::<millimeter>(0.2),
        modifiers: vec![Modifier::MaximumMaterial],
        datums: vec![Datum { letter: Arc::from("A"), .. }, Datum { letter: Arc::from("B"), modifiers: vec![Modifier::MaximumMaterial] }],
    };
    let drawn = drafting.draw([Annotation::FeatureControl(gdt)])?;
    let cells = ["⌖", "⌀0.2Ⓜ", "A", "BⓂ"];
    let elements = &drawn.graphics[0].elements;
    assert_eq!(glyph_texts(elements).collect::<Vec<_>>(), cells);
    let gap = drafting.style.gap.get();
    let lettering = &drafting.style.lettering;
    let sizes = cells.try_map(|content| {
        drafting
            .typesetter
            .typeset(&Text {
                content: Arc::from(content),
                family: lettering.family.clone(),
                size: lettering.size,
                placement: Placement::default(),
                anchor: Anchor::Middle,
                baseline: Baseline::Top,
                ..
            })
            .map(|block| block.extent.inflate(gap, gap).size())
    })?;
    let width = sizes.iter().map(|size| size.width).sum::<f64>();
    let height = sizes.iter().map(|size| size.height).fold(0.0, f64::max);
    let [border, columns] = elements.iter().filter_map(stroke_path).collect_array().ok_or(Location::caller())?;
    let frame = border.bounding_box();
    assert_abs_diff_eq!(frame.x0, 0.0, epsilon = 1.0e-3);
    assert_abs_diff_eq!(frame.y0, 0.0, epsilon = 1.0e-3);
    assert_abs_diff_eq!(frame.width(), width, epsilon = 1.0e-3);
    assert_abs_diff_eq!(frame.height(), height, epsilon = 1.0e-3);
    let verticals = columns.segments().map(|segment| segment.bounding_box()).sorted_by(|left, right| left.x0.total_cmp(&right.x0));
    assert_eq!(verticals.len(), cells.len() - 1);
    let expected_boundaries = sizes.iter().scan(0.0, |boundary, size| {
        *boundary += size.width;
        Some(*boundary)
    });
    iter::zip(verticals, expected_boundaries).for_each(|(divider, x)| {
        assert_abs_diff_eq!(divider.x0, x, epsilon = 1.0e-3);
        assert_abs_diff_eq!(divider.x1, x, epsilon = 1.0e-3);
        assert_abs_diff_eq!(divider.y0, 0.0, epsilon = 1.0e-3);
        assert_abs_diff_eq!(divider.y1, height, epsilon = 1.0e-3);
    });
    Ok(())
}

#[rstest]
#[case::loop_curve(Point::new(5.0, 5.0), Point::new(5.0, -5.0), (0.0, -1.0))]
#[case::cusp(Point::new(5.0, 0.0), Point::new(5.0, 0.0), (1.0, 0.0))]
fn closed_arrow_first_segment_places_the_label_along_its_midpoint_tangent(#[case] first_control: Point, #[case] second_control: Point, #[case] direction: (f64, f64)) -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let closed_loop = Path::try_new(BezPath::from_vec(vec![PathEl::MoveTo(Point::ORIGIN), PathEl::CurveTo(first_control, second_control, Point::ORIGIN)]))?;
    let mark = Mark::Arrow { path: closed_loop, start: None, label: Some(Label { content: Arc::from("LOOP"), .. }) };
    let drawing = drafting.draw([Annotation::Mark(Box::new(mark))])?;
    let run = drawing.graphics[0].elements.iter().find_map(glyph_run).ok_or(Location::caller())?;
    assert_eq!(run.text.as_ref(), "LOOP");
    let [x, y, ..] = run.placement.as_coeffs();
    assert_abs_diff_eq!(x, direction.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!(y, direction.1, epsilon = 1.0e-8);
    Ok(())
}

fn zero_derivative_path() -> Result<Path, Failure> {
    Ok(Path::try_new(BezPath::from_vec(vec![PathEl::MoveTo(Point::ORIGIN), PathEl::CurveTo(Point::ORIGIN, Point::new(10.0, 0.0), Point::new(20.0, 0.0))]))?)
}

#[test]
fn cut_from_zero_derivative_endpoint_uses_one_sided_tangent_for_arrows() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let label = Label { content: Arc::from("A"), .. };
    let mark = Mark::Cut {
        path: zero_derivative_path()?,
        pen: black_pen(as_const!(PositiveFinite, 0.7)),
        end: as_const!(PositiveFinite, 3.0),
        linetype: None,
        labels: Some(EitherOrBoth::Both(label.clone(), label)),
    };
    let drawing = drafting.draw([Annotation::Mark(Box::new(mark))])?;
    let verticals = drawing.graphics[0].elements.iter().filter_map(stroke_path).filter_map(first_line).filter(|line| (line.p1.x - line.p0.x).abs() < 1.0e-6).collect::<Vec<_>>();
    assert_eq!(verticals, [Line::new((0.0, 0.0), (0.0, 3.0)), Line::new((20.0, 0.0), (20.0, 3.0))]);
    Ok(())
}

#[test]
fn insulation_from_zero_derivative_endpoint_alternates_sides_at_half_thickness_stations() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let mark = Mark::Insulation { path: zero_derivative_path()?, thickness: Length::new::<millimeter>(4.0) };
    let drawing = drafting.draw([Annotation::Mark(Box::new(mark))])?;
    let path = match &drawing.graphics[0].elements {
        [Element::Stroke { path, .. }] => Ok(path),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
    let points = path
        .elements()
        .iter()
        .filter_map(|&element| match element {
            PathEl::MoveTo(point) | PathEl::CurveTo(_, _, point) => Some(point),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(points.len(), 11, "20 mm path with stations every 2 mm");
    (0_u32..=10).zip(points).for_each(|(index, point)| {
        assert_abs_diff_eq!(point.x, f64::from(index) * 2.0, epsilon = 2.0 * drafting.style.tolerance.get());
        assert_abs_diff_eq!(point.y, if index.is_multiple_of(2) { -2.0 } else { 2.0 }, epsilon = 1.0e-7);
    });
    Ok(())
}

#[rstest]
#[case::overlap(nev![0.45, 0.55], Geometry::Gap)]
#[case::opening(nev![0.1], Geometry::Gap)]
#[case::closing(nev![0.9], Geometry::Gap)]
#[case::out_of_range(nev![1.2], Geometry::Station)]
fn break_stations_refuse_overlapping_or_overrunning_zigzags(#[case] stations: nonempty_collections::NEVec<f64>, #[case] want: Geometry) -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let mark = Mark::Break { line: Line::new((0.0, 0.0), (10.0, 0.0)), size: as_const!(PositiveFinite, 4.0), form: Breakline::Zigzag { stations } };
    let errors = drafting.draw([Annotation::Mark(Box::new(mark))]).err().ok_or(Location::caller())?;
    assert_matches!(
        errors.first(),
        DraftingError::Within { source: DraftingError::Geometry(got) | DraftingError::Within { source: DraftingError::Geometry(got), .. }, .. } if *got == want
    );
    Ok(())
}

#[test]
fn adjacent_zigzags_fit_at_exact_spacing_without_reversing() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let mark = Mark::Break { line: Line::new((0.0, 0.0), (10.0, 0.0)), size: as_const!(PositiveFinite, 2.0), form: Breakline::Zigzag { stations: nev![0.6, 0.4] } };
    let drawing = drafting.draw([Annotation::Mark(Box::new(mark))])?;
    let path = match &drawing.graphics[0].elements {
        [Element::Stroke { path, .. }] => Ok(path),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
    let expected = [(0.0, 0.0), (3.0, 0.0), (3.5, -1.0), (4.5, 1.0), (5.0, 0.0), (5.0, 0.0), (5.5, -1.0), (6.5, 1.0), (7.0, 0.0), (10.0, 0.0)].map(Point::from);
    let got = path
        .elements()
        .iter()
        .filter_map(|&element| match element {
            PathEl::MoveTo(point) | PathEl::LineTo(point) => Some(point),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(got, expected);
    Ok(())
}

#[test]
fn marks_generate_outward_clouds_alternating_waves_graduated_bars_and_extended_axes() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let rect_path = Path::try_new(kurbo::Rect::new(0.0, 0.0, 20.0, 10.0).to_path(1.0e-3))?;
    let bubble = Label { content: Arc::from("1"), frame: Some(Frame::Circle), .. };
    let marks = [
        Annotation::Mark(Box::new(Mark::Cloud { boundary: rect_path, arc: as_const!(StrictlyPositiveFinite, 3.0) })),
        Annotation::Mark(Box::new(Mark::Break { line: Line::new((0.0, 0.0), (12.0, 0.0)), size: as_const!(PositiveFinite, 2.0), form: Breakline::Wavy })),
        Annotation::Mark(Box::new(Mark::Bar {
            at: Point::ORIGIN,
            angle: ConstZero::ZERO,
            divisions: nev![Length::new::<millimeter>(10.0), Length::new::<millimeter>(10.0)],
            subdivisions: vec![Length::new::<millimeter>(5.0), Length::new::<millimeter>(5.0)],
            height: as_const!(PositiveFinite, 2.0),
            linear: None,
        })),
        Annotation::Mark(Box::new(Mark::Center { circle: Circle::new(Point::ORIGIN, 8.0), size: as_const!(PositiveFinite, 2.0), overshoot: Some(as_const!(PositiveFinite, 1.5)), linetype: None })),
        Annotation::Mark(Box::new(Mark::Axis {
            line: Line::new((0.0, 0.0), (0.0, 30.0)),
            overshoot: as_const!(PositiveFinite, 3.0),
            linetype: None,
            bubbles: Some(EitherOrBoth::Both(bubble.clone(), bubble)),
        })),
    ];
    let drawn = drafting.draw(marks)?;
    let [cloud, wave, bar, center, axis] = drawn.graphics.as_array().ok_or(Location::caller())?;
    let scallops = match &cloud.elements {
        [Element::Stroke { path, .. }] => Ok(path),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
    assert_eq!(scallops.elements().last(), Some(&PathEl::ClosePath));
    let cloud_box = scallops.bounding_box();
    assert!(cloud_box.x0 < 0.0 && cloud_box.y0 < 0.0 && cloud_box.x1 > 20.0 && cloud_box.y1 > 10.0, "outward cloud scallops {cloud_box:?}");
    let undulation = match &wave.elements {
        [Element::Stroke { path, .. }] => Ok(path),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
    assert_eq!(undulation.segments().next().map(|segment| segment.start()), Some(Point::ORIGIN));
    assert_eq!(undulation.segments().last().map(|segment| segment.end()), Some(Point::new(12.0, 0.0)));
    let extrema = undulation.segments().map(|segment| segment.eval(0.5)).collect::<Vec<_>>();
    assert_eq!(extrema, [(1.0, -1.0), (3.0, 1.0), (5.0, -1.0), (7.0, 1.0), (9.0, -1.0), (11.0, 1.0)].map(Point::from));
    let numbers = glyph_texts(&bar.elements).collect::<Vec<_>>();
    assert_eq!(numbers, ["10.0", "0", "10.0", "20.0"]);
    let region = bar.elements.first().and_then(fill_region).ok_or(Location::caller())?;
    assert_abs_diff_eq!(region.area().abs(), 30.0, epsilon = 1.0e-6);
    let scale_outline = bar.elements.get(1).and_then(stroke_path).ok_or(Location::caller())?;
    assert_abs_diff_eq!(scale_outline.bounding_box().x0, -10.0, epsilon = 1.0e-6);
    assert_abs_diff_eq!(scale_outline.bounding_box().x1, 20.0, epsilon = 1.0e-6);
    insta::assert_snapshot!("scale-bar", scale_outline.to_svg());
    let (short, long) = match &center.elements {
        [Element::Stroke { path: short, .. }, Element::Stroke { path: long, .. }] => Ok((short, long)),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
    assert_abs_diff_eq!(short.perimeter(1.0e-5), 8.0);
    assert_abs_diff_eq!(long.perimeter(1.0e-5), 38.0);
    let axis_line = axis.elements.first().and_then(stroke_path).ok_or(Location::caller())?;
    assert_eq!(axis_line.segments().next().map(|segment| segment.start()), Some(Point::new(0.0, -3.0)));
    assert_eq!(axis_line.segments().last().map(|segment| segment.end()), Some(Point::new(0.0, 33.0)));
    Ok(())
}

#[test]
fn legend_key_and_ramp_have_labels_and_equal_area_gradient_bands() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let sym = Arc::new(drafting.define(SWATCH_SVG, &Base::Center)?);

    let key = Legend::Key {
        at: Point::ORIGIN,
        entries: nev![
            Entry { swatches: nev![Swatch::Line { pen: black_pen(as_const!(PositiveFinite, 0.3)), linetype: None }], outline: None, label: Label { content: Arc::from("Wall"), .. } },
            Entry {
                swatches: nev![Swatch::Fill { color: Color::Srgb(OpaqueColor::<Srgb>::new([0.8, 0.2, 0.2])), .. }],
                outline: Some(black_pen(as_const!(PositiveFinite, 0.2))),
                label: Label { content: Arc::from("Core"), .. }
            },
            Entry { swatches: nev![Swatch::Symbol(sym)], outline: None, label: Label { content: Arc::from("Tree"), .. } },
        ],
        swatch: Size::new(6.0, 4.0),
        columns: const { NonZero::new(2).unwrap() },
    };
    let ramp = Legend::Ramp {
        at: Point::new(0.0, 30.0),
        gradient: Arc::new(colorgrad::preset::viridis()),
        bands: const { NonZero::new(8).unwrap() },
        ticks: vec![0.0, 0.5, 1.0],
        decimal: rasm_drafting::notation::Decimal { increment: rasm_drafting::notation::Increment::try_new(Decimal::new(1, 1))?, .. },
        extent: Size::new(40.0, 5.0),
    };
    let drawn = drafting.draw([Annotation::Legend(key), Annotation::Legend(ramp)])?;
    let [key_graphics, ramp_graphics] = drawn.graphics.as_array().ok_or(Location::caller())?;
    let key_labels = glyph_texts(&key_graphics.elements).collect::<Vec<_>>();
    assert_eq!(key_labels, ["Wall", "Core", "Tree"]);
    let band_areas = ramp_graphics.elements.iter().filter_map(fill_region).map(|region| region.area().abs()).collect::<Vec<_>>();
    assert_eq!(band_areas.len(), 8);
    band_areas.into_iter().for_each(|area| assert_abs_diff_eq!(area, 25.0, epsilon = 1.0e-6));
    let ticks = glyph_texts(&ramp_graphics.elements).collect::<Vec<_>>();
    assert_eq!(ticks, ["0", "0.5", "1.0"]);
    Ok(())
}

#[test]
fn legend_symbol_with_zero_height_refuses_geometry_extent() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let sym = Arc::new(drafting.define(SWATCH_SVG, &Base::Center)?);
    let zero_height_symbol = Legend::Key {
        at: Point::ORIGIN,
        entries: nev![Entry { swatches: nev![Swatch::Symbol(sym)], outline: None, label: Label { content: Arc::from("Bad"), .. } }],
        swatch: Size::new(6.0, 0.0),
        columns: NonZero::<u16>::MIN,
    };
    let errors = drafting.draw([Annotation::Legend(zero_height_symbol)]).err().ok_or(Location::caller())?;
    assert_matches!(errors.first(), DraftingError::Within { source: DraftingError::Within { source: DraftingError::Geometry(Geometry::Extent), .. } | DraftingError::Geometry(Geometry::Extent), .. });
    Ok(())
}
