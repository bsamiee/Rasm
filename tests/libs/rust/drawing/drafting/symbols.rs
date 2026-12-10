use core::assert_matches;
use std::collections::BTreeMap;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use kurbo::{Axis, Point, Shape as _};
use rasm_drafting::{Annotation, Base, Definition, DraftingError, Feature, Instance, Lookup, draw};
use rasm_drawing::{Element, Placement};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::Angle;

use crate::{Failure, default_style, test_typesetter};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn symbol_definition_parses_slots_anchors_by_base_and_substitutes_on_instance() -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let svg = br##"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20">
        <rect id="box" x="4" y="4" width="32" height="12" fill="#cccccc" stroke="#000000" stroke-width="1"/>
        <text id="code" x="20" y="13" text-anchor="middle" font-family="Libertinus Serif" font-size="8" fill="#000000">D01</text>
    </svg>"##;

    let def = Arc::new(Definition::new(&mut typesetter, svg, &Base::Id(Arc::from("box")), style.unit, style.tolerance)?);
    let slots: BTreeMap<_, _> = def.slots().map(|(key, val)| (key.as_ref(), val.as_ref())).collect();
    assert_eq!(slots.get("code"), Some(&"D01"));

    let inst = Instance {
        definition: Arc::clone(&def),
        at: Point::new(50.0, 25.0),
        angle: Angle::new::<degree>(15.0),
        scale: 1.5,
        mirror: Some(Axis::Horizontal),
        slots: BTreeMap::from([(Arc::from("code"), Arc::from("W04"))]),
        ..
    };
    let drawn = draw(&mut typesetter, &style, Placement::default(), [Annotation::Symbol(inst)])?;
    let texts: Vec<_> = drawn.graphics[0]
        .elements
        .iter()
        .filter_map(|el| match el {
            Element::Glyphs { run, .. } => Some(run.text.as_ref()),
            _ => None,
        })
        .collect();
    assert_eq!(texts, vec!["W04"]);
    let region = drawn.graphics[0]
        .elements
        .iter()
        .find_map(|element| match element {
            Element::Fill { region, .. } => Some(region),
            _ => None,
        })
        .ok_or(Failure::Missing("symbol shape"))?;
    let center = region.bounding_box().center();
    assert_abs_diff_eq!(center.x, 50.0, epsilon = 1.0e-3);
    assert_abs_diff_eq!(center.y, 25.0, epsilon = 1.0e-3);
    assert_abs_diff_eq!(region.area().abs(), 32.0 * 12.0 * (25.4_f64 / 96.0 * 1.5).powi(2), epsilon = 1.0e-3);

    let bad_slot = Instance { definition: def, at: Point::ORIGIN, slots: BTreeMap::from([(Arc::from("absent"), Arc::from("X"))]), .. };
    let Err(slot_errs) = draw(&mut typesetter, &style, Placement::default(), [Annotation::Symbol(bad_slot)]) else {
        return Err(Failure::Missing("Unknown slot error"));
    };
    assert_matches!(slot_errs.first(), DraftingError::Within { source, .. } if matches!(source.as_ref(), DraftingError::Unknown { lookup: Lookup::Slot, name } if name.as_ref() == "absent"));

    let Err(id_errs) = Definition::new(&mut typesetter, svg, &Base::Id(Arc::from("missing_id")), style.unit, style.tolerance) else {
        return Err(Failure::Missing("Unknown element error"));
    };
    assert_matches!(id_errs.first(), DraftingError::Unknown { lookup: Lookup::Element, name } if name.as_ref() == "missing_id");
    Ok(())
}

#[rstest]
#[case::gradient(
    br##"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><defs>
        <linearGradient id="g"><stop offset="0" stop-color="#000"/><stop offset="1" stop-color="#fff"/></linearGradient>
        </defs><rect width="10" height="10" fill="url(#g)"/></svg>"##,
    Feature::Gradient
)]
#[case::pattern(
    br##"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><defs>
        <pattern id="p" width="4" height="4" patternUnits="userSpaceOnUse"><rect width="2" height="2" fill="#000"/></pattern>
        </defs><rect width="10" height="10" fill="url(#p)"/></svg>"##,
    Feature::Pattern
)]
#[case::mask(
    br##"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><defs><mask id="m"><rect width="10" height="10" fill="#fff"/></mask></defs>
        <g mask="url(#m)"><rect width="10" height="10" fill="#000"/></g></svg>"##,
    Feature::Mask
)]
#[case::filter(
    br##"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><defs><filter id="f"><feGaussianBlur stdDeviation="1"/></filter></defs>
        <g filter="url(#f)"><rect width="10" height="10" fill="#000"/></g></svg>"##,
    Feature::Filter
)]
#[case::blend(br##"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><g style="mix-blend-mode:multiply"><rect width="10" height="10" fill="#000"/></g></svg>"##, Feature::Blend)]
#[case::group_opacity(br##"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><g opacity="0.5"><rect width="10" height="10" fill="#000"/></g></svg>"##, Feature::Opacity)]
#[case::stroked_slot_text(
    br##"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><text id="s" x="2" y="10" font-family="Libertinus Serif" font-size="8" fill="#000" stroke="#f00">Hi</text></svg>"##,
    Feature::Stroke
)]
#[case::small_caps_slot_text(
    br##"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><text id="s" x="2" y="10" font-family="Libertinus Serif" font-size="8" font-variant="small-caps" fill="#000">Hi</text></svg>"##,
    Feature::Font
)]
#[case::rotated_slot_text(
    br##"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><text id="s" x="2" y="10" rotate="15" font-family="Libertinus Serif" font-size="8" fill="#000">Hi</text></svg>"##,
    Feature::Layout
)]
fn symbol_definition_refuses_every_unsupported_svg_feature(#[case] svg: &[u8], #[case] want: Feature) -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let Err(errors) = Definition::new(&mut typesetter, svg, &Base::Origin, style.unit, style.tolerance) else {
        return Err(Failure::Missing("Unsupported feature error"));
    };
    assert_eq!(errors.len().get(), 1, "isolated unsupported SVG feature {want:?}: {errors:?}");
    assert_matches!(errors.first(), DraftingError::Unsupported(feature) if *feature == want);
    Ok(())
}
