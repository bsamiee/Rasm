use core::num::NonZero;
use core::panic::Location;
use core::{assert_matches, iter};
use std::sync::Arc;

use approx::{abs_diff_eq, assert_abs_diff_eq};
use color::{OpaqueColor, Srgb};
use itertools::{EitherOrBoth, Itertools as _, assert_equal};
use kurbo::{BezPath, Circle, Line, ParamCurve as _, PathEl, PathSeg, Point, Shape as _, Size};
use nonempty_collections::{NEVec, nev};
use rasm_drafting::errors::{Geometry, Subject};
use rasm_drafting::leaders::{Curve, Leader, Leg};
use rasm_drafting::legends::{Entry, Legend, Swatch};
use rasm_drafting::marks::{Breakline, Mark};
use rasm_drafting::symbols::Base;
use rasm_drafting::terminators::Head;
use rasm_drafting::text::{Frame, Label};
use rasm_drafting::tolerances::{Characteristic, Datum, FeatureControl, Modifier, Zone};
use rasm_drafting::{Annotation, Content, DraftingError};
use rasm_drawing::text::{Anchor, Baseline, Text};
use rasm_drawing::{Color, Element, Path, Placement};
use rstest::rstest;
use rust_decimal::Decimal;
use typed_floats::as_const;
use uom::ConstZero;
use uom::si::f64::Length;
use uom::si::length::millimeter;

use crate::errors::Failure;
use crate::fixture::{Drafting, black_pen, fill_region, first_line, glyph_run, glyph_texts, stroke_path};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn only_stroke(elements: &[Element]) -> Result<&Path, Failure> {
    match elements {
        [Element::Stroke { path, .. }] => Ok(path),
        _ => Err(Failure::Missing(Location::caller())),
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

const SWATCH_SVG: &[u8] = br##"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect x="0" y="0" width="10" height="10" fill="#112233"/></svg>"##;

fn zero_derivative_path() -> Result<Path, Failure> {
    Ok(Path::try_new(BezPath::from_vec(vec![PathEl::MoveTo(Point::ORIGIN), PathEl::CurveTo(Point::ORIGIN, Point::new(10.0, 0.0), Point::new(20.0, 0.0))]))?)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [LEADERS]

#[test]
fn leader_with_underline_frame_draws_single_landing_underline_without_double_stroke() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let leader = Leader {
        legs: nev![Leg { tip: Point::new(0.0, 0.0), .. }],
        elbow: Point::new(10.0, 10.0),
        content: Content::Label(Label { content: Arc::from("CALLOUT"), frame: Some(Frame::Underline), .. }),
        curve: Curve::Straight,
    };
    let (elements, mask) = drafting.draw_one(Annotation::Leader(leader))?;
    let [stroke] = elements.iter().filter_map(stroke_path).collect_array().ok_or(Location::caller())?;
    let landing = first_line(stroke).ok_or(Location::caller())?;
    let mask = mask.bounding_box();
    assert_eq!(landing.p0, Point::new(10.0, 10.0));
    assert_abs_diff_eq!([landing.p1.x, landing.p1.y], [mask.x1, mask.y1], epsilon = 1.0e-6);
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
    let (elements, _) = drafting.draw_one(Annotation::Leader(spline_leader))?;
    let [dot] = elements.iter().filter_map(fill_region).collect_array().ok_or(Location::caller())?;
    let radius = drafting.style.leader.terminator.size.get() * 0.5;
    assert_abs_diff_eq!(dot.area().abs(), Circle::new(Point::ORIGIN, radius).area(), epsilon = 1.0e-2);
    let Point { x, y } = dot.bounding_box().center();
    assert_abs_diff_eq!([x, y], [20.0, 0.0], epsilon = 1.0e-3);
    let [stroke] = elements.iter().filter_map(stroke_path).collect_array().ok_or(Location::caller())?;
    assert_matches!(stroke.segments().next(), Some(PathSeg::Line(line)) if line == Line::new((5.0, 10.0), (5.0 - drafting.style.leader.landing.get(), 10.0)));
    let approach = match stroke.segments().last() {
        Some(PathSeg::Quad(quad)) => Ok(quad),
        Some(PathSeg::Line(_) | PathSeg::Cubic(_)) | None => Err(Failure::Missing(Location::caller())),
    }?;
    assert_eq!(approach.p2, Point::new(5.0, 10.0));
    assert_abs_diff_eq!(approach.p1.y, approach.p2.y, epsilon = 1.0e-9);
    Ok(())
}

// --- [FEATURE_CONTROL_FRAMES]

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
    let (elements, _) = drafting.draw_one(Annotation::FeatureControl(gdt))?;
    let cells = ["⌖", "⌀0.2Ⓜ", "A", "BⓂ"];
    assert_equal(glyph_texts(&elements), cells);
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
    let height = sizes.map(|size| size.height).into_iter().reduce(f64::max).ok_or(Location::caller())?;
    let [border, columns] = elements.iter().filter_map(stroke_path).collect_array().ok_or(Location::caller())?;
    let frame = border.bounding_box();
    assert_abs_diff_eq!([frame.x0, frame.y0, frame.width(), frame.height()], [0.0, 0.0, width, height], epsilon = 1.0e-3);
    let verticals = columns
        .segments()
        .map(|segment| segment.bounding_box())
        .sorted_by(|left, right| left.x0.total_cmp(&right.x0))
        .map(|divider| [divider.x0, divider.x1, divider.y0, divider.y1])
        .collect::<Vec<_>>();
    let [first, second, third, _] = sizes.map(|size| size.width);
    let boundaries = [first, first + second, first + second + third].map(|x| [x, x, 0.0, height]);
    assert_abs_diff_eq!(verticals.as_slice(), boundaries.as_slice(), epsilon = 1.0e-3);
    Ok(())
}

// --- [MARKS]

#[rstest]
#[case::loop_curve(Point::new(5.0, 5.0), Point::new(5.0, -5.0), [0.0, -1.0])]
#[case::cusp(Point::new(5.0, 0.0), Point::new(5.0, 0.0), [1.0, 0.0])]
fn closed_arrow_first_segment_places_the_label_along_its_midpoint_tangent(#[case] first_control: Point, #[case] second_control: Point, #[case] direction: [f64; 2]) -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let closed_loop = Path::try_new(BezPath::from_vec(vec![PathEl::MoveTo(Point::ORIGIN), PathEl::CurveTo(first_control, second_control, Point::ORIGIN)]))?;
    let mark = Mark::Arrow { path: closed_loop, start: None, label: Some(Label { content: Arc::from("LOOP"), .. }) };
    let (elements, _) = drafting.draw_one(Annotation::Mark(Box::new(mark)))?;
    let [run] = elements.iter().filter_map(glyph_run).collect_array().ok_or(Location::caller())?;
    assert_eq!(run.text.as_ref(), "LOOP");
    let [x, y, ..] = run.placement.as_coeffs();
    assert_abs_diff_eq!([x, y], direction, epsilon = 1.0e-8);
    Ok(())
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
    let (elements, _) = drafting.draw_one(Annotation::Mark(Box::new(mark)))?;
    let verticals = elements.iter().filter_map(stroke_path).filter_map(first_line).filter(|line| (line.p1.x - line.p0.x).abs() < 1.0e-6);
    assert_equal(verticals, [Line::new((0.0, 0.0), (0.0, 3.0)), Line::new((20.0, 0.0), (20.0, 3.0))]);
    Ok(())
}

#[test]
fn insulation_from_zero_derivative_endpoint_alternates_sides_at_half_thickness_stations() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let mark = Mark::Insulation { path: zero_derivative_path()?, thickness: Length::new::<millimeter>(4.0), .. };
    let (elements, _) = drafting.draw_one(Annotation::Mark(Box::new(mark)))?;
    let path = only_stroke(&elements)?;
    assert_matches!(path.elements(), [PathEl::MoveTo(_), ..]);
    let points = path
        .elements()
        .iter()
        .filter_map(|&element| match element {
            PathEl::MoveTo(point) | PathEl::CurveTo(_, _, point) => Some(point),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(path.elements().len(), 11, "20 mm path with stations every 2 mm");
    assert_eq!(points.len(), path.elements().len(), "all station segments are cubic");
    let stations = (0_u32..=10).map(|index| f64::from(index) * 2.0).zip([-2.0, 2.0].into_iter().cycle());
    assert!(
        points.iter().zip_eq(stations).all(|(point, (x, y))| abs_diff_eq!(point.x, x, epsilon = 2.0 * drafting.style.tolerance.get()) && abs_diff_eq!(point.y, y, epsilon = 1.0e-7)),
        "stations must alternate at 2 mm intervals: {points:?}"
    );
    Ok(())
}

#[rstest]
#[case::overlap(nev![0.45, 0.55], Geometry::Gap)]
#[case::opening(nev![0.1], Geometry::Gap)]
#[case::closing(nev![0.9], Geometry::Gap)]
#[case::out_of_range(nev![1.2], Geometry::Station)]
fn break_stations_refuse_overlapping_or_overrunning_zigzags(#[case] stations: NEVec<f64>, #[case] want: Geometry) -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let mark = Mark::Break { line: Line::new((0.0, 0.0), (10.0, 0.0)), size: as_const!(PositiveFinite, 4.0), form: Breakline::Zigzag { stations } };
    let errors = drafting.draw([Annotation::Mark(Box::new(mark))]).err().ok_or(Location::caller())?;
    assert_matches!(
        errors.split_first(),
        (DraftingError::Within { subject: Subject::Item(0), source: DraftingError::Geometry(got) | DraftingError::Within { source: DraftingError::Geometry(got), .. } }, []) if *got == want
    );
    Ok(())
}

#[test]
fn adjacent_zigzags_fit_at_exact_spacing_without_reversing() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let mark = Mark::Break { line: Line::new((0.0, 0.0), (10.0, 0.0)), size: as_const!(PositiveFinite, 2.0), form: Breakline::Zigzag { stations: nev![0.6, 0.4] } };
    let (elements, _) = drafting.draw_one(Annotation::Mark(Box::new(mark)))?;
    let path = only_stroke(&elements)?;
    let stations = [(3.0, 0.0), (3.5, -1.0), (4.5, 1.0), (5.0, 0.0), (5.0, 0.0), (5.5, -1.0), (6.5, 1.0), (7.0, 0.0), (10.0, 0.0)];
    assert_equal(path.elements().iter().copied(), iter::chain([PathEl::MoveTo(Point::ORIGIN)], stations.map(|point| PathEl::LineTo(point.into()))));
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

    let scallops = only_stroke(&cloud.elements)?;
    assert_eq!(scallops.elements().last(), Some(&PathEl::ClosePath));
    let cloud_box = scallops.bounding_box();
    assert!(cloud_box.x0 < 0.0 && cloud_box.y0 < 0.0 && cloud_box.x1 > 20.0 && cloud_box.y1 > 10.0, "outward cloud scallops {cloud_box:?}");

    let undulation = only_stroke(&wave.elements)?;
    assert_eq!(undulation.segments().next().map(|segment| segment.start()), Some(Point::ORIGIN));
    assert_eq!(undulation.segments().last().map(|segment| segment.end()), Some(Point::new(12.0, 0.0)));
    assert_equal(undulation.segments().map(|segment| segment.eval(0.5)), [(1.0, -1.0), (3.0, 1.0), (5.0, -1.0), (7.0, 1.0), (9.0, -1.0), (11.0, 1.0)].map(Point::from));

    assert_equal(glyph_texts(&bar.elements), ["10.0", "0", "10.0", "20.0"]);
    let region = bar.elements.first().and_then(fill_region).ok_or(Location::caller())?;
    assert_abs_diff_eq!(region.area().abs(), 30.0, epsilon = 1.0e-6);
    let scale_outline = bar.elements.get(1).and_then(stroke_path).ok_or(Location::caller())?;
    let bounds = scale_outline.bounding_box();
    assert_abs_diff_eq!([bounds.x0, bounds.x1], [-10.0, 20.0], epsilon = 1.0e-6);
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

// --- [LEGENDS]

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
    assert_equal(glyph_texts(&key_graphics.elements), ["Wall", "Core", "Tree"]);
    let band_areas = ramp_graphics.elements.iter().filter_map(fill_region).map(|region| region.area().abs()).collect::<Vec<_>>();
    assert_abs_diff_eq!(band_areas.as_slice(), [25.0; 8].as_slice(), epsilon = 1.0e-6);
    assert_equal(glyph_texts(&ramp_graphics.elements), ["0", "0.5", "1.0"]);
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
    assert_matches!(
        errors.split_first(),
        (DraftingError::Within { subject: Subject::Item(0), source: DraftingError::Within { source: DraftingError::Geometry(Geometry::Extent), .. } | DraftingError::Geometry(Geometry::Extent) }, [])
    );
    Ok(())
}
