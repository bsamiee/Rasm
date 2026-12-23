use core::assert_matches;
use core::panic::Location;
use std::collections::BTreeMap;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use kurbo::{Axis, Point, Shape as _};
use nonempty_collections::NEVec;
use rasm_drafting::errors::{Feature, Lookup};
use rasm_drafting::symbols::{Base, Instance};
use rasm_drafting::{Annotation, DraftingError};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::Angle;

use crate::errors::Failure;
use crate::fixture::{Drafting, fill_region, glyph_texts};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn symbol_definition_parses_slots_anchors_by_base_and_substitutes_on_instance() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;

    let svg = br##"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20">
        <rect id="box" x="4" y="4" width="32" height="12" fill="#cccccc" stroke="#000000" stroke-width="1"/>
        <text id="code" x="20" y="13" text-anchor="middle" font-family="Libertinus Serif" font-size="8" fill="#000000">D01</text>
    </svg>"##;

    let def = Arc::new(drafting.define(svg, &Base::Id(Arc::from("box")))?);
    assert_eq!(def.slots().find_map(|(name, text)| (name == "code").then_some(text)), Some("D01"));

    let inst = Instance {
        definition: def.clone(),
        at: Point::new(50.0, 25.0),
        angle: Angle::new::<degree>(15.0),
        scale: 1.5,
        mirror: Some(Axis::Horizontal),
        slots: BTreeMap::from([(Arc::from("code"), Arc::from("W04"))]),
        ..
    };
    let drawn = drafting.draw([Annotation::Symbol(inst)])?;
    assert_eq!(glyph_texts(&drawn.graphics[0].elements).collect::<Vec<_>>(), ["W04"]);
    let region = drawn.graphics[0].elements.iter().find_map(fill_region).ok_or(Location::caller())?;
    let center = region.bounding_box().center();
    assert_abs_diff_eq!([center.x, center.y], [50.0, 25.0], epsilon = 1.0e-3);
    assert_abs_diff_eq!(region.area().abs(), 32.0 * 12.0 * (25.4_f64 / 96.0 * 1.5).powi(2), epsilon = 1.0e-3);

    let bad_slot = Instance { definition: def, at: Point::ORIGIN, slots: BTreeMap::from([(Arc::from("absent"), Arc::from("X"))]), .. };
    assert_matches!(
        drafting.draw([Annotation::Symbol(bad_slot)]).as_ref().map_err(NEVec::first),
        Err(DraftingError::Within { source: DraftingError::Unknown { lookup: Lookup::Slot, name }, .. }) if name.as_ref() == "absent"
    );

    assert_matches!(
        drafting.define(svg, &Base::Id(Arc::from("missing_id"))).as_ref().map_err(NEVec::first),
        Err(DraftingError::Unknown { lookup: Lookup::Element, name }) if name.as_ref() == "missing_id"
    );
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
    let mut drafting = Drafting::new()?;
    let errors = drafting.define(svg, &Base::Origin).err().ok_or(Location::caller())?;
    assert_eq!(errors.len().get(), 1, "isolated unsupported SVG feature {want:?}: {errors:?}");
    assert_matches!(errors.first(), DraftingError::Unsupported(feature) if *feature == want);
    Ok(())
}
