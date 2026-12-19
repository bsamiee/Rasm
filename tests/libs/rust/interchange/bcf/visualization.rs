use core::assert_matches;
use core::ops::RangeInclusive;
use std::collections::BTreeSet;
use std::io::Cursor;

use color::{AlphaColor, Srgb};
use itertools::EitherOrBoth;
use newtype_uuid::TypedUuid;
use nonempty_collections::nev;
use proptest::strategy::Strategy;
use proptest::{collection, prop_assert_eq, property_test, sample};
use rasm_bcf::markup::{Topic, Viewpoint};
use rasm_bcf::visualization::{Coloring, Component, Components, Presentation, ViewSetupHint, Visibility};
use rasm_bcf::{BcfError, Constraint, IfcGuid, Issues, Text};
use rstest::rstest;
use typed_floats::InvalidNumber;
use uuid::Uuid;

use crate::errors::Failure;
use crate::fixtures::viewpoint_fixture;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn guid_ref(raw: u128) -> EitherOrBoth<IfcGuid, Text> { EitherOrBoth::Left(IfcGuid::from(Uuid::from_u128(raw))) }

fn component(raw: u128) -> Component { Component { originating_system: None, reference: guid_ref(raw) } }

fn hints(size: RangeInclusive<usize>) -> impl Strategy<Value = Vec<Option<ViewSetupHint>>> {
    let values: &[_] = &[None, Some(ViewSetupHint::Spaces), Some(ViewSetupHint::SpaceBoundaries), Some(ViewSetupHint::Openings)];
    collection::vec(sample::select(values), size)
}

#[rstest]
#[case::default_true_unlisted(true, false, None, true)]
#[case::default_true_exception(true, true, None, false)]
#[case::default_false_unlisted(false, false, None, false)]
#[case::default_false_exception(false, true, None, true)]
#[case::hint_in_set_unlisted(false, false, Some(ViewSetupHint::Spaces), true)]
#[case::hint_in_set_exception(false, true, Some(ViewSetupHint::Spaces), false)]
#[case::hint_not_in_set_unlisted(true, false, Some(ViewSetupHint::Openings), false)]
#[case::hint_not_in_set_exception(true, true, Some(ViewSetupHint::Openings), true)]
fn presentation_follows_visibility_and_hint_xor_truth_table(#[case] default: bool, #[case] is_exception: bool, #[case] hint: Option<ViewSetupHint>, #[case] want_visible: bool) {
    let target = guid_ref(42);
    let components = Components {
        selection: Vec::new(),
        visibility: Some(Visibility { default, view_setup_hints: BTreeSet::from([ViewSetupHint::Spaces]), exceptions: is_exception.then(|| component(42)).into_iter().collect() }),
        coloring: Vec::new(),
    };
    let present = components.presentation();
    assert_eq!(present(Some(&target), hint).is_some(), want_visible, "default={default} exception={is_exception} hint={hint:?}");
}

#[test]
fn presentation_applies_selection_and_first_coloring_precedence() -> Result<(), Failure> {
    let red = AlphaColor::<Srgb>::from_rgb8(255, 0, 0);
    let blue = AlphaColor::<Srgb>::from_rgb8(0, 0, 255);
    let id = IfcGuid::from(Uuid::from_u128(10));
    let tool = Text::try_new("revit-10")?;
    let both = EitherOrBoth::Both(id, tool.clone());
    let components = Components {
        selection: vec![Component { originating_system: None, reference: EitherOrBoth::Right(tool) }],
        visibility: None,
        coloring: [red, blue].map(|color| Coloring { color, components: nev![component(10)] }).into(),
    };
    let present = components.presentation();
    assert_eq!(present(Some(&both), None), Some(Presentation { selected: true, color: Some(red) }));
    assert_eq!(present(None, None), Some(Presentation { selected: false, color: None }));
    Ok(())
}

#[property_test]
fn visibility_builder_roundtrips_through_presentation(default: bool, #[strategy = hints(1..=8)] visible: Vec<Option<ViewSetupHint>>, #[strategy = hints(0..=8)] hidden: Vec<Option<ViewSetupHint>>) {
    let visible = (1..).zip(visible.iter().copied());
    let hidden = (100..).zip(hidden.iter().copied());
    let to_component = |(id, hint)| (component(id), hint);
    let built = Visibility::from_components(default, visible.clone().map(to_component), hidden.clone().map(to_component));
    let components = Components { visibility: Some(built), ..Components::default() };
    let present = components.presentation();
    [visible.zip(core::iter::repeat(true)), hidden.zip(core::iter::repeat(false))].into_iter().flatten().try_for_each(|((id, hint), expected)| {
        prop_assert_eq!(present(Some(&guid_ref(id)), hint).is_some(), expected, "component {} with default={} hint={:?}", id, default, hint);
        Ok(())
    })?;
}

fn perspective_viewpoint([dx, dy, dz]: [&str; 3], [ux, uy, uz]: [&str; 3], aspect_ratio: f64) -> Result<Cursor<Vec<u8>>, Failure> {
    let tid = TypedUuid::<Topic>::from_u128(0x8300);
    let vid = TypedUuid::<Viewpoint>::from_u128(0x8301);
    let bcfv = format!(
        r#"<VisualizationInfo Guid="{vid}">
  <PerspectiveCamera>
    <CameraViewPoint><X>0</X><Y>0</Y><Z>0</Z></CameraViewPoint>
    <CameraDirection><X>{dx}</X><Y>{dy}</Y><Z>{dz}</Z></CameraDirection>
    <CameraUpVector><X>{ux}</X><Y>{uy}</Y><Z>{uz}</Z></CameraUpVector>
    <FieldOfView>60</FieldOfView>
    <AspectRatio>{aspect_ratio}</AspectRatio>
  </PerspectiveCamera>
</VisualizationInfo>"#
    );
    viewpoint_fixture(tid, vid, "Cam", &bcfv)
}

#[rstest]
#[case::parallel_up(["0", "0", "1"], ["0", "0", "1"])]
#[case::zero_direction(["0", "0", "0"], ["0", "1", "0"])]
#[case::near_collinear_underflow(["0", "0", "1"], ["1e-200", "0", "1"])]
fn camera_refuses_degenerate_or_near_collinear_vectors(#[case] direction: [&str; 3], #[case] up: [&str; 3]) -> Result<(), Failure> {
    let got = Issues::read(perspective_viewpoint(direction, up, 1.0)?);
    assert_matches!(got, Err(errors) if matches!(errors.first(), BcfError::Element { element, .. } if element.as_ref() == "CameraUpVector"), "direction={direction:?} up={up:?}");
    Ok(())
}

#[rstest]
#[case::zero(0.0, Some(InvalidNumber::Zero))]
#[case::negative(-1.5, Some(InvalidNumber::Negative))]
#[case::nan(f64::NAN, None)]
#[case::inf(f64::INFINITY, None)]
fn aspect_ratio_refuses_non_positive_or_non_finite(#[case] ratio: f64, #[case] expected: Option<InvalidNumber>) -> Result<(), Failure> {
    let got = Issues::read(perspective_viewpoint(["0", "0", "1"], ["0", "1", "0"], ratio)?);
    assert_matches!(
        got, Err(errors) if matches!(
            &errors[..], [BcfError::Content { element, source, .. }] if element.as_ref() == "AspectRatio" && (
                matches!(source.as_ref(), BcfError::AspectRatio { ratio: found, source } if found.total_cmp(&ratio).is_eq() && Some(source) == expected.as_ref()) ||
                matches!(source.as_ref(), BcfError::Constrained(Constraint::Finite(found))
                    if expected.is_none() && (found.total_cmp(&ratio).is_eq() || found.is_nan() && ratio.is_nan()))
            )
        ), "aspect ratio {ratio}"
    );
    Ok(())
}
