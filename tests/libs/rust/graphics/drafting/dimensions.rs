use core::panic::Location;
use core::{assert_matches, iter};
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use kurbo::{Affine, Axis, Circle, Line, Point, Shape as _, Vec2};
use nonempty_collections::nev;
use rasm_drafting::dimensions::{Arrangement, Dimension, Extension, Measure, Orientation, Size, Sweep, Tolerancing};
use rasm_drafting::symbols::{Base, Instance};
use rasm_drafting::terminators::Head;
use rasm_drafting::{Annotation, DraftingError, Geometry, draw};
use rasm_drawing::{Element, Placement, Side};
use rstest::rstest;
use typed_floats::as_const;
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::millimeter;

use crate::errors::Failure;
use crate::{Drafting, fill_region, first_line, glyph_run, glyph_texts, stroke_path};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn extension_lines(elements: &[Element]) -> Result<[Line; 2], Failure> {
    let location = Location::caller();
    elements.first_chunk().ok_or(location)?.each_ref().try_map(|element| stroke_path(element).and_then(first_line).ok_or(Failure::Missing(location)))
}

#[rstest]
#[case::chain(Arrangement::Chain, &["20.0", "30.0"])]
#[case::parallel(Arrangement::Parallel { spacing: as_const!(PositiveFinite, 6.0) }, &["20.0", "50.0"])]
#[case::running(Arrangement::Running, &["0", "20.0", "50.0"])]
fn linear_arrangements_draw_every_span_with_formatted_values(#[case] arrangement: Arrangement, #[case] expected: &[&str]) -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let dim = Dimension { measure: Measure::Linear { origin: Point::ORIGIN, ends: nev![Point::new(20.0, 0.0), Point::new(50.0, 0.0)], offset: 10.0, arrangement, .. }, .. };
    let drawn = drafting.draw([Annotation::Dimension(dim)])?;
    assert_eq!(glyph_texts(&drawn.graphics[0].elements).collect::<Vec<_>>(), expected, "{arrangement:?}");
    Ok(())
}

#[test]
fn linear_dimension_supports_tolerancing_unidirectional_break_and_substitute_head() -> Result<(), Failure> {
    let drafting = Drafting::new()?;
    let dimension = rasm_drafting::dimensions::Style { orientation: Orientation::Unidirectional, substitute: Some(Head::Dot), ..drafting.style.dimension };
    let mut drafting = Drafting { style: rasm_drafting::Style { dimension, ..drafting.style }, ..drafting };
    let sym = Dimension {
        measure: Measure::Linear {
            origin: Point::ORIGIN,
            ends: nev![Point::new(30.0, 0.0)],
            offset: 8.0,
            tolerancing: Some(Tolerancing::Deviations([Length::new::<millimeter>(-0.2), Length::new::<millimeter>(0.2)])),
            ..
        },
        extensions: [Extension::Fixed(as_const!(PositiveFinite, 4.0)), Extension::Suppressed],
        ..
    };
    let drawn = drafting.draw([Annotation::Dimension(sym)])?;
    assert_eq!(glyph_texts(&drawn.graphics[0].elements).join(""), "30.0 ±0.2");
    let interruption = drawn.graphics[0]
        .elements
        .iter()
        .find_map(|element| match element {
            Element::Clip { region, keep: Side::Outside, .. } => Some(region),
            Element::Clip { keep: Side::Inside, .. }
            | Element::Stroke { .. }
            | Element::Fill { .. }
            | Element::Hatch { .. }
            | Element::Text { .. }
            | Element::Glyphs { .. }
            | Element::Placed { .. } => None,
        })
        .ok_or(Location::caller())?;
    assert_ne!(interruption.winding(Point::new(15.0, 8.0)), 0, "line is interrupted at its central label");

    let tight = Dimension { measure: Measure::Linear { origin: Point::ORIGIN, ends: nev![Point::new(3.0, 0.0)], offset: 8.0, .. }, .. };
    let tight_drawn = drafting.draw([Annotation::Dimension(tight)])?;
    let heads = tight_drawn.graphics[0].elements.iter().filter_map(fill_region).collect::<Vec<_>>();
    assert_eq!(heads.len(), 2, "substitutes at both dimension endpoints");
    iter::zip(heads, [0.0, 3.0]).for_each(|(head, x)| {
        assert_abs_diff_eq!(head.area().abs(), core::f64::consts::PI * 1.25_f64.powi(2), epsilon = 1.0e-2);
        assert_abs_diff_eq!(head.bounding_box().center().x, x, epsilon = 1.0e-3);
        assert_abs_diff_eq!(head.bounding_box().center().y, 8.0, epsilon = 1.0e-3);
    });
    Ok(())
}

#[rstest]
#[case::fits_inside(40.0, [(0.0, 2.5), (37.5, 40.0)])]
#[case::flips_outside(3.0, [(-2.5, 0.0), (3.0, 5.5)])]
fn dimension_heads_flip_when_their_label_has_no_room(#[case] length: f64, #[case] expected: [(f64, f64); 2]) -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let dimension = Dimension { measure: Measure::Linear { origin: Point::ORIGIN, ends: nev![Point::new(length, 0.0)], offset: 8.0, .. }, .. };
    let drawing = drafting.draw([Annotation::Dimension(dimension)])?;
    let heads = drawing.graphics[0].elements.iter().filter_map(fill_region).map(|region| (region.bounding_box(), region.area().abs())).sorted_by(|left, right| left.0.x0.total_cmp(&right.0.x0));
    assert_eq!(heads.len(), 2);
    iter::zip(heads, expected).for_each(|((head, area), (low, high))| {
        assert_abs_diff_eq!(head.x0, low, epsilon = 1.0e-3);
        assert_abs_diff_eq!(head.x1, high, epsilon = 1.0e-3);
        assert_abs_diff_eq!(head.center().y, 8.0, epsilon = 1.0e-3);
        assert_abs_diff_eq!(area, 2.5_f64.powi(2) * 10.0_f64.to_radians().tan(), epsilon = 1.0e-3);
    });
    Ok(())
}

#[rstest]
#[case::deviations(
    Tolerancing::Deviations([Length::new::<millimeter>(0.3), Length::new::<millimeter>(-0.2)]),
    &["30.0", "+0.3", "-0.2"]
)]
#[case::limits(
    Tolerancing::Limits([Length::new::<millimeter>(-0.2), Length::new::<millimeter>(0.3)]),
    &["30.3", "29.8"]
)]
fn dimension_tolerance_stacks_order_upper_before_lower(#[case] tolerancing: Tolerancing<Length>, #[case] want: &[&str]) -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let dimension = Dimension { measure: Measure::Linear { origin: Point::ORIGIN, ends: nev![Point::new(30.0, 0.0)], offset: 8.0, tolerancing: Some(tolerancing), .. }, .. };
    let drawing = drafting.draw([Annotation::Dimension(dimension)])?;
    let runs = drawing.graphics[0].elements.iter().filter_map(glyph_run).collect::<Vec<_>>();
    let actual = runs
        .iter()
        .map(|run| {
            run.glyphs
                .iter()
                .map(|glyph| (glyph.cluster.start, glyph.cluster.end))
                .reduce(|(start, end), (next_start, next_end)| (start.min(next_start), end.max(next_end)))
                .and_then(|(start, end)| run.text.get(start..end))
                .map(|text| text.trim_matches('\n'))
                .ok_or(Location::caller())
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(actual, want);
    let (upper, lower) = match &runs {
        [.., upper, lower] => Ok((upper, lower)),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
    assert!(upper.placement.as_coeffs()[5] < lower.placement.as_coeffs()[5], "upper tolerance must appear above lower");
    Ok(())
}

#[test]
fn linear_dimension_applies_independent_alternate_unit_precision() -> Result<(), Failure> {
    let drafting = Drafting::new()?;
    let alternate = rasm_drafting::notation::Linear::Decimal {
        unit: rasm_drafting::notation::Unit::<Length>::new::<uom::si::length::meter>(),
        decimal: rasm_drafting::notation::Decimal { increment: rasm_drafting::notation::Increment::try_new(rust_decimal::Decimal::new(1, 3))?, .. },
        ..
    };
    let dimension_style = rasm_drafting::dimensions::Style { alternate: Some(alternate), ..drafting.style.dimension };
    let mut drafting = Drafting { style: rasm_drafting::Style { dimension: dimension_style, ..drafting.style }, ..drafting };
    let dimension = Dimension { measure: Measure::Linear { origin: Point::ORIGIN, ends: nev![Point::new(30.0, 0.0)], offset: 8.0, .. }, .. };
    let drawing = drafting.draw([Annotation::Dimension(dimension)])?;
    assert_eq!(glyph_texts(&drawing.graphics[0].elements).join(""), "30.0 [0.030]");
    Ok(())
}

#[test]
fn angular_dimension_distinguishes_interior_from_reflex_and_refuses_parallel_lines() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let first = Line::new((0.0, 0.0), (10.0, 0.0));
    let second = Line::new((0.0, 0.0), (0.0, 10.0));
    let angular = |sweep| Annotation::Dimension(Dimension { measure: Measure::Angular { first, second, radius: as_const!(PositiveFinite, 8.0), sweep, tolerancing: None }, .. });
    let interior = drafting.draw([angular(Sweep::Interior)])?;
    let reflex = drafting.draw([angular(Sweep::Reflex)])?;
    assert_eq!(glyph_texts(&interior.graphics[0].elements).join(""), "90°0′");
    assert_eq!(glyph_texts(&reflex.graphics[0].elements).join(""), "270°0′");

    let parallel = Dimension { measure: Measure::Angular { first: Line::new((0.0, 0.0), (10.0, 0.0)), second: Line::new((0.0, 5.0), (10.0, 5.0)), radius: as_const!(PositiveFinite, 5.0), .. }, .. };
    let errors = drafting.draw([Annotation::Dimension(parallel)]).err().ok_or(Location::caller())?;
    assert_matches!(errors.first(), DraftingError::Within { source: DraftingError::Geometry(Geometry::Parallel), .. });
    Ok(())
}

#[rstest]
#[case::radius(Size::Radius, "R10.0")]
#[case::controlled(Size::ControlledRadius, "CR10.0")]
#[case::spherical_radius(Size::SphericalRadius, "SR10.0")]
#[case::diameter(Size::Diameter, "⌀20.0")]
#[case::spherical_diameter(Size::SphericalDiameter, "S⌀20.0")]
fn radial_dimension_emits_iso_prefix_and_measured_size(#[case] size: Size, #[case] want: &str) -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let dim = Dimension { measure: Measure::Radial { circle: Circle::new(Point::ORIGIN, 10.0), at: Angle::new::<degree>(30.0), size, jog: Some(Point::new(3.0, 2.0)), tolerancing: None }, .. };
    let drawn = drafting.draw([Annotation::Dimension(dim)])?;
    assert_eq!(glyph_texts(&drawn.graphics[0].elements).join(""), want);
    Ok(())
}

#[rstest]
#[case::below_quarter(89.0, 4.0, true, "⌒15.5")]
#[case::quarter(90.0, 4.0, true, "⌒15.7")]
#[case::above_quarter(91.0, 4.0, false, "⌒15.9")]
#[case::inward_intersections_exist(90.0, -1.0, true, "⌒15.7")]
#[case::inward_inside_chord(90.0, -4.0, false, "⌒15.7")]
fn arc_length_extension_lines_obey_iso_geometry(#[case] degrees: f64, #[case] offset: f64, #[case] parallel: bool, #[case] want: &str) -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let arc = kurbo::Arc::new(Point::ORIGIN, Vec2::splat(10.0), 0.0, degrees.to_radians(), 0.0);
    let dimension = Dimension { measure: Measure::ArcLength { arc, offset, tolerancing: None }, .. };
    let drawn = drafting.draw([Annotation::Dimension(dimension)])?;
    let extensions = extension_lines(&drawn.graphics[0].elements)?;
    let bisector = Vec2::from_angle(degrees.to_radians() * 0.5);
    iter::zip(&extensions, [Vec2::new(1.0, 0.0), Vec2::from_angle(degrees.to_radians())]).for_each(|(line, radial)| {
        let axis = if parallel { bisector } else { radial };
        let direction = (line.p1 - line.p0).normalize();
        assert_abs_diff_eq!(direction.dot(axis), offset.signum(), epsilon = 1.0e-8);
        let foot = line.p1 - direction * drafting.style.dimension.overshoot.get();
        assert_abs_diff_eq!(foot.to_vec2().length(), 10.0 + offset, epsilon = 1.0e-7);
    });
    assert_eq!(glyph_texts(&drawn.graphics[0].elements).join(""), want, "{degrees} degrees, offset {offset}");
    Ok(())
}

#[rstest]
#[case::zero(-10.0)]
#[case::negative(-12.0)]
fn arc_length_refuses_non_positive_dimension_radius(#[case] offset: f64) -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let arc = kurbo::Arc::new(Point::ORIGIN, Vec2::splat(10.0), 0.0, 1.0, 0.0);
    let dimension = Dimension { measure: Measure::ArcLength { arc, offset, tolerancing: None }, .. };
    let errors = drafting.draw([Annotation::Dimension(dimension)]).err().ok_or(Location::caller())?;
    assert_matches!(errors.first(), DraftingError::Within { source: DraftingError::Geometry(Geometry::Extent), .. });
    Ok(())
}

#[rstest]
#[case::half_scale(0.5)]
#[case::double_scale(2.0)]
fn model_dimension_measurement_is_scale_invariant_but_paper_offset_is_fixed(#[case] scale: f64) -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let dimension = Dimension { measure: Measure::Linear { origin: Point::ORIGIN, ends: nev![Point::new(40.0, 0.0)], offset: 10.0, .. }, .. };
    let drawing = draw(&mut drafting.typesetter, &drafting.style, Placement::try_new(Affine::scale(scale))?, [Annotation::Dimension(dimension)])?;
    let elements = &drawing.graphics[0].elements;
    iter::zip(extension_lines(elements)?, [0.0, 40.0 * scale]).for_each(|(extension, x)| {
        assert_abs_diff_eq!(extension.p0.x, x, epsilon = 1.0e-9);
        assert_abs_diff_eq!(extension.p1.x, x, epsilon = 1.0e-9);
        assert_abs_diff_eq!(extension.p0.y, 0.75, epsilon = 1.0e-9);
        assert_abs_diff_eq!(extension.p1.y, 11.5, epsilon = 1.0e-9);
    });
    let (path, pen) = match elements {
        [_, _, Element::Stroke { path, pen, .. }, ..] => Ok((path, pen)),
        _ => Err(Location::caller()),
    }?;
    let line = first_line(path).ok_or(Location::caller())?;
    assert_abs_diff_eq!(line.p0.x, 0.0);
    assert_abs_diff_eq!(line.p1.x, 40.0 * scale);
    assert_abs_diff_eq!(line.p0.y, 10.0);
    assert_abs_diff_eq!(line.p1.y, 10.0);
    assert_abs_diff_eq!(pen.width.get(), 0.25);
    assert_eq!(glyph_texts(elements).collect::<Vec<_>>(), ["40.0"]);
    Ok(())
}

#[test]
fn ordinate_and_level_dimensions_format_signed_coordinates_and_refuse_too_short_gap() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let ord = Dimension { measure: Measure::Ordinate { origin: Point::ORIGIN, feature: Point::new(15.0, 0.0), axis: Axis::Horizontal, end: Point::new(18.0, 10.0), tolerancing: None }, .. };
    let drawn = drafting.draw([Annotation::Dimension(ord)])?;
    assert_eq!(glyph_texts(&drawn.graphics[0].elements).join(""), "15.0");

    let too_close = Dimension { measure: Measure::Ordinate { origin: Point::ORIGIN, feature: Point::new(15.0, 0.0), axis: Axis::Horizontal, end: Point::new(15.0, 0.2), tolerancing: None }, .. };
    let errors = drafting.draw([Annotation::Dimension(too_close)]).err().ok_or(Location::caller())?;
    assert_matches!(errors.first(), DraftingError::Within { source: DraftingError::Geometry(Geometry::Gap), .. });

    let svg = br##"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="10"><text id="elev" x="2" y="8" font-family="Libertinus Serif" font-size="6" fill="#000000">0.0</text></svg>"##;
    let def = Arc::new(drafting.define(svg, &Base::Origin)?);
    let level = Dimension { measure: Measure::Level { datum: 10.0, instance: Instance { definition: def, at: Point::new(0.0, 22.5), .. }, slot: Arc::from("elev") }, .. };
    let level_drawn = drafting.draw([Annotation::Dimension(level)])?;
    assert_eq!(glyph_texts(&level_drawn.graphics[0].elements).join(""), "+12.5");
    Ok(())
}
