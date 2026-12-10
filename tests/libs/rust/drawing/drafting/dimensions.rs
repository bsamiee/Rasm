use core::assert_matches;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use kurbo::{Affine, Arc as KurboArc, Axis, Circle, Line, PathSeg, Point, Shape as _, Vec2};
use nonempty_collections::nev;
use rasm_drafting::dimensions::{Angular, ArcLength, Arrangement, Dimension, Extension, Level, Linear, Measure, Ordinate, Orientation, Radial, Size, Sweep, Tolerancing};
use rasm_drafting::{Annotation, Base, Definition, DraftingError, Geometry, Head, Instance, draw};
use rasm_drawing::{Element, Placement, Side, Width};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::millimeter;

use crate::{Failure, default_style, test_typesetter};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn glyph_texts(elements: &[Element]) -> Vec<String> {
    elements
        .iter()
        .filter_map(|el| match el {
            Element::Glyphs { run, .. } => Some(run.text.to_string()),
            _ => None,
        })
        .collect()
}

#[rstest]
#[case::chain(None)]
#[case::parallel(Some(6.0))]
#[case::running(Some(0.0))]
fn linear_arrangements_draw_every_span_with_formatted_values(#[case] spacing: Option<f64>) -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let arrangement = match spacing {
        None => Arrangement::Chain,
        Some(gap) if gap > 0.0 => Arrangement::Parallel { spacing: Width::try_new(gap)? },
        Some(_) => Arrangement::Running,
    };
    let dim = Dimension { measure: Measure::Linear(Linear { origin: Point::new(0.0, 0.0), ends: nev![Point::new(20.0, 0.0), Point::new(50.0, 0.0)], offset: 10.0, arrangement, .. }), .. };
    let drawn = draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(dim)])?;
    let texts = glyph_texts(&drawn.graphics[0].elements);
    let expected = match arrangement {
        Arrangement::Chain => vec!["20.0", "30.0"],
        Arrangement::Parallel { .. } => vec!["20.0", "50.0"],
        Arrangement::Running => vec!["0", "20.0", "50.0"],
    };
    assert_eq!(texts, expected, "{arrangement:?}");
    Ok(())
}

#[test]
fn linear_dimension_supports_tolerancing_unidirectional_break_and_substitute_head() -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let mut style = default_style()?;
    style.dimension.orientation = Orientation::Unidirectional;
    style.dimension.substitute = Some(Head::Dot);
    let sym = Dimension {
        measure: Measure::Linear(Linear {
            origin: Point::ORIGIN,
            ends: nev![Point::new(30.0, 0.0)],
            offset: 8.0,
            tolerancing: Some(Tolerancing::Deviations([Length::new::<millimeter>(-0.2), Length::new::<millimeter>(0.2)])),
            ..
        }),
        extensions: [Extension::Fixed(Width::try_new(4.0)?), Extension::Suppressed],
        ..
    };
    let drawn = draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(sym)])?;
    let texts = glyph_texts(&drawn.graphics[0].elements);
    assert_eq!(texts.concat(), "30.0 ±0.2");
    let interruption = drawn.graphics[0]
        .elements
        .iter()
        .find_map(|element| match element {
            Element::Clip { region, keep: Side::Outside, .. } => Some(region),
            _ => None,
        })
        .ok_or(Failure::Missing("unidirectional line break"))?;
    assert_ne!(interruption.winding(Point::new(15.0, 8.0)), 0, "line is interrupted at its central label");

    let tight = Dimension { measure: Measure::Linear(Linear { origin: Point::ORIGIN, ends: nev![Point::new(3.0, 0.0)], offset: 8.0, .. }), .. };
    let tight_drawn = draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(tight)])?;
    let heads = tight_drawn.graphics[0]
        .elements
        .iter()
        .filter_map(|element| match element {
            Element::Fill { region, .. } => Some(region),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(heads.len(), 2, "substitutes at both dimension endpoints");
    for (head, x) in heads.into_iter().zip([0.0, 3.0]) {
        assert_abs_diff_eq!(head.area().abs(), core::f64::consts::PI * 1.25_f64.powi(2), epsilon = 1.0e-2);
        assert_abs_diff_eq!(head.bounding_box().center().x, x, epsilon = 1.0e-3);
        assert_abs_diff_eq!(head.bounding_box().center().y, 8.0, epsilon = 1.0e-3);
    }
    Ok(())
}

#[rstest]
#[case::fits_inside(40.0, [(0.0, 2.5), (37.5, 40.0)])]
#[case::flips_outside(3.0, [(-2.5, 0.0), (3.0, 5.5)])]
fn dimension_heads_flip_when_their_label_has_no_room(#[case] length: f64, #[case] expected: [(f64, f64); 2]) -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let dimension = Dimension { measure: Measure::Linear(Linear { origin: Point::ORIGIN, ends: nev![Point::new(length, 0.0)], offset: 8.0, .. }), .. };
    let drawing = draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(dimension)])?;
    let mut heads = drawing.graphics[0]
        .elements
        .iter()
        .filter_map(|element| match element {
            Element::Fill { region, .. } => Some((region.bounding_box(), region.area().abs())),
            _ => None,
        })
        .collect::<Vec<_>>();
    heads.sort_by(|left, right| left.0.x0.total_cmp(&right.0.x0));
    assert_eq!(heads.len(), 2);
    for ((head, area), (low, high)) in heads.into_iter().zip(expected) {
        assert_abs_diff_eq!(head.x0, low, epsilon = 1.0e-3);
        assert_abs_diff_eq!(head.x1, high, epsilon = 1.0e-3);
        assert_abs_diff_eq!(head.center().y, 8.0, epsilon = 1.0e-3);
        assert_abs_diff_eq!(area, 2.5_f64.powi(2) * 10.0_f64.to_radians().tan(), epsilon = 1.0e-3);
    }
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
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let dimension = Dimension { measure: Measure::Linear(Linear { origin: Point::ORIGIN, ends: nev![Point::new(30.0, 0.0)], offset: 8.0, tolerancing: Some(tolerancing), .. }), .. };
    let drawing = draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(dimension)])?;
    let runs = drawing.graphics[0]
        .elements
        .iter()
        .filter_map(|element| match element {
            Element::Glyphs { run, .. } => Some(run),
            _ => None,
        })
        .collect::<Vec<_>>();
    let actual = runs
        .iter()
        .map(|run| {
            let start = run.glyphs.iter().map(|glyph| glyph.cluster.start).min().ok_or(Failure::Missing("first glyph cluster"))?;
            let end = run.glyphs.iter().map(|glyph| glyph.cluster.end).max().ok_or(Failure::Missing("last glyph cluster"))?;
            run.text.get(start..end).map(|text| text.trim_matches('\n')).ok_or(Failure::Missing("valid glyph text cluster"))
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(actual, want);
    let [.., upper, lower] = runs.as_slice() else {
        return Err(Failure::Missing("two stacked tolerance lines"));
    };
    assert!(upper.placement.as_coeffs()[5] < lower.placement.as_coeffs()[5], "upper tolerance must appear above lower");
    Ok(())
}

#[test]
fn linear_dimension_applies_independent_alternate_unit_precision() -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let alternate = rasm_drafting::notation::Linear::Decimal {
        unit: rasm_drafting::notation::Unit::<Length>::new::<uom::si::length::meter>(),
        decimal: rasm_drafting::notation::Decimal { increment: rasm_drafting::notation::Increment::try_new(rust_decimal::Decimal::new(1, 3))?, .. },
        ..
    };
    let style = rasm_drafting::Style { dimension: rasm_drafting::dimensions::Style { alternate: Some(alternate), ..style.dimension }, ..style };
    let dimension = Dimension { measure: Measure::Linear(Linear { origin: Point::ORIGIN, ends: nev![Point::new(30.0, 0.0)], offset: 8.0, .. }), .. };
    let drawing = draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(dimension)])?;
    assert_eq!(glyph_texts(&drawing.graphics[0].elements).concat(), "30.0 [0.030]");
    Ok(())
}

#[test]
fn angular_dimension_distinguishes_interior_from_reflex_and_refuses_parallel_lines() -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let first = Line::new((0.0, 0.0), (10.0, 0.0));
    let second = Line::new((0.0, 0.0), (0.0, 10.0));
    let interior = Dimension { measure: Measure::Angular(Angular { first, second, radius: Width::try_new(8.0)?, sweep: Sweep::Interior, tolerancing: None }), .. };
    let reflex = Dimension { measure: Measure::Angular(Angular { first, second, radius: Width::try_new(8.0)?, sweep: Sweep::Reflex, tolerancing: None }), .. };
    let int_texts = glyph_texts(&draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(interior)])?.graphics[0].elements);
    let ref_texts = glyph_texts(&draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(reflex)])?.graphics[0].elements);
    assert_eq!(int_texts.concat(), "90°0′");
    assert_eq!(ref_texts.concat(), "270°0′");

    let parallel = Dimension { measure: Measure::Angular(Angular { first: Line::new((0.0, 0.0), (10.0, 0.0)), second: Line::new((0.0, 5.0), (10.0, 5.0)), radius: Width::try_new(5.0)?, .. }), .. };
    let Err(errors) = draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(parallel)]) else {
        return Err(Failure::Missing("Parallel error"));
    };
    assert_matches!(errors.first(), DraftingError::Within { source, .. } if matches!(source.as_ref(), DraftingError::Geometry(Geometry::Parallel)));
    Ok(())
}

#[rstest]
#[case::radius(Size::Radius, "R10.0")]
#[case::controlled(Size::ControlledRadius, "CR10.0")]
#[case::spherical_radius(Size::SphericalRadius, "SR10.0")]
#[case::diameter(Size::Diameter, "⌀20.0")]
#[case::spherical_diameter(Size::SphericalDiameter, "S⌀20.0")]
fn radial_dimension_emits_iso_prefix_and_measured_size(#[case] size: Size, #[case] want: &str) -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let dim = Dimension { measure: Measure::Radial(Radial { circle: Circle::new(Point::ORIGIN, 10.0), at: Angle::new::<degree>(30.0), size, jog: Some(Point::new(3.0, 2.0)), tolerancing: None }), .. };
    let drawn = draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(dim)])?;
    let texts = glyph_texts(&drawn.graphics[0].elements);
    assert_eq!(texts.concat(), want);
    Ok(())
}

#[rstest]
#[case::below_quarter(89.0, 4.0, true, "⌒15.5")]
#[case::quarter(90.0, 4.0, true, "⌒15.7")]
#[case::above_quarter(91.0, 4.0, false, "⌒15.9")]
#[case::inward_intersections_exist(90.0, -1.0, true, "⌒15.7")]
#[case::inward_inside_chord(90.0, -4.0, false, "⌒15.7")]
fn arc_length_extension_lines_obey_iso_geometry(#[case] degrees: f64, #[case] offset: f64, #[case] parallel: bool, #[case] want: &str) -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let arc = KurboArc::new(Point::ORIGIN, Vec2::splat(10.0), 0.0, degrees.to_radians(), 0.0);
    let dimension = Dimension { measure: Measure::ArcLength(ArcLength { arc, offset, tolerancing: None }), .. };
    let drawn = draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(dimension)])?;
    let extensions = drawn.graphics[0]
        .elements
        .iter()
        .take(2)
        .map(|element| match element {
            Element::Stroke { path, .. } => match path.segments().next() {
                Some(PathSeg::Line(line)) => Ok(line),
                _ => Err(Failure::Missing("straight extension")),
            },
            _ => Err(Failure::Missing("arc extension")),
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(extensions.len(), 2, "two arc extensions at {degrees} degrees, offset {offset}");
    let bisector = Vec2::from_angle(degrees.to_radians() * 0.5);
    for (line, radial) in extensions.iter().zip([Vec2::new(1.0, 0.0), Vec2::from_angle(degrees.to_radians())]) {
        let axis = if parallel { bisector } else { radial };
        let direction = (line.p1 - line.p0).normalize();
        assert_abs_diff_eq!(direction.dot(axis), offset.signum(), epsilon = 1.0e-8);
        let foot = line.p1 - direction * style.dimension.overshoot.into_inner();
        assert_abs_diff_eq!(foot.to_vec2().length(), 10.0 + offset, epsilon = 1.0e-7);
    }
    assert_eq!(glyph_texts(&drawn.graphics[0].elements).concat(), want, "{degrees} degrees, offset {offset}");
    Ok(())
}

#[rstest]
#[case::zero(-10.0)]
#[case::negative(-12.0)]
fn arc_length_refuses_non_positive_dimension_radius(#[case] offset: f64) -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let arc = KurboArc::new(Point::ORIGIN, Vec2::splat(10.0), 0.0, 1.0, 0.0);
    let dimension = Dimension { measure: Measure::ArcLength(ArcLength { arc, offset, tolerancing: None }), .. };
    let Err(errors) = draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(dimension)]) else {
        return Err(Failure::Missing("Extent error for non-positive arc radius"));
    };
    assert_matches!(errors.first(), DraftingError::Within { source, .. } if matches!(source.as_ref(), DraftingError::Geometry(Geometry::Extent)));
    Ok(())
}

#[rstest]
#[case::half_scale(0.5)]
#[case::double_scale(2.0)]
fn model_dimension_measurement_is_scale_invariant_but_paper_offset_is_fixed(#[case] scale: f64) -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let dimension = Dimension { measure: Measure::Linear(Linear { origin: Point::ORIGIN, ends: nev![Point::new(40.0, 0.0)], offset: 10.0, .. }), .. };
    let drawing = draw(&mut typesetter, &style, Placement::try_new(Affine::scale(scale))?, [Annotation::Dimension(dimension)])?;
    let elements = &drawing.graphics[0].elements;
    let extensions = elements
        .iter()
        .take(2)
        .map(|element| match element {
            Element::Stroke { path, .. } => match path.segments().next() {
                Some(PathSeg::Line(line)) => Ok(line),
                _ => Err(Failure::Missing("straight extension")),
            },
            _ => Err(Failure::Missing("linear extension")),
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(extensions.len(), 2);
    for (extension, x) in extensions.into_iter().zip([0.0, 40.0 * scale]) {
        assert_abs_diff_eq!(extension.p0.x, x, epsilon = 1.0e-9);
        assert_abs_diff_eq!(extension.p1.x, x, epsilon = 1.0e-9);
        assert_abs_diff_eq!(extension.p0.y, 0.75, epsilon = 1.0e-9);
        assert_abs_diff_eq!(extension.p1.y, 11.5, epsilon = 1.0e-9);
    }
    let span = elements.get(2).ok_or(Failure::Missing("dimension span"))?;
    let Element::Stroke { path, pen, .. } = span else {
        return Err(Failure::Missing("dimension stroke"));
    };
    let Some(PathSeg::Line(line)) = path.segments().next() else {
        return Err(Failure::Missing("linear span"));
    };
    assert_abs_diff_eq!(line.p0.x, 0.0);
    assert_abs_diff_eq!(line.p1.x, 40.0 * scale);
    assert_abs_diff_eq!(line.p0.y, 10.0);
    assert_abs_diff_eq!(line.p1.y, 10.0);
    assert_abs_diff_eq!(pen.width.into_inner(), 0.25);
    assert_eq!(glyph_texts(elements), ["40.0"]);
    Ok(())
}

#[test]
fn ordinate_and_level_dimensions_format_signed_coordinates_and_refuse_too_short_gap() -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let ord = Dimension { measure: Measure::Ordinate(Ordinate { origin: Point::ORIGIN, feature: Point::new(15.0, 0.0), axis: Axis::Horizontal, end: Point::new(18.0, 10.0), tolerancing: None }), .. };
    let drawn = draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(ord)])?;
    assert_eq!(glyph_texts(&drawn.graphics[0].elements).concat(), "15.0");

    let too_close =
        Dimension { measure: Measure::Ordinate(Ordinate { origin: Point::ORIGIN, feature: Point::new(15.0, 0.0), axis: Axis::Horizontal, end: Point::new(15.0, 0.2), tolerancing: None }), .. };
    let Err(errors) = draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(too_close)]) else {
        return Err(Failure::Missing("Gap error"));
    };
    assert_matches!(errors.first(), DraftingError::Within { source, .. } if matches!(source.as_ref(), DraftingError::Geometry(Geometry::Gap)));

    let svg = br##"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="10"><text id="elev" x="2" y="8" font-family="Libertinus Serif" font-size="6" fill="#000000">0.0</text></svg>"##;
    let def = Arc::new(Definition::new(&mut typesetter, svg, &Base::Origin, style.unit, style.tolerance)?);
    let level = Dimension { measure: Measure::Level(Level { datum: 10.0, instance: Instance { definition: def, at: Point::new(0.0, 22.5), .. }, slot: Arc::from("elev") }), .. };
    let level_drawn = draw(&mut typesetter, &style, Placement::default(), [Annotation::Dimension(level)])?;
    assert_eq!(glyph_texts(&level_drawn.graphics[0].elements).concat(), "+12.5");
    Ok(())
}
