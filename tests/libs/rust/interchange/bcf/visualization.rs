use std::assert_matches;
use std::collections::BTreeSet;
use std::io::Cursor;

use color::{AlphaColor, Srgb};
use itertools::EitherOrBoth;
use nonempty_collections::nev;
use proptest::prelude::*;
use proptest::property_test;
use rasm_bcf::{BcfError, Coloring, Component, Components, IfcGuid, Presentation, Text, Uuid, ViewSetupHint, Visibility, presentation, read, visibility};
use rstest::rstest;

use crate::{Failure, text, topic_uuid, viewpoint_uuid, zip_bytes};

// --- [CONSTANTS] -----------------------------------------------------------------------

const VERSION_3: &str = r#"<?xml version="1.0" encoding="UTF-8"?><Version VersionId="3.0"/>"#;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn guid_ref(raw: u128) -> EitherOrBoth<IfcGuid, Text> { EitherOrBoth::Left(IfcGuid::from(Uuid::from_u128(raw))) }

fn component(raw: u128) -> Component { Component { originating_system: None, reference: guid_ref(raw) } }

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
    let present = presentation(&components);
    assert_eq!(present(Some(&target), hint).is_some(), want_visible, "default={default} exception={is_exception} hint={hint:?}");
}

#[test]
fn presentation_applies_selection_and_first_coloring_precedence() -> Result<(), Failure> {
    let red = AlphaColor::<Srgb>::from_rgb8(255, 0, 0);
    let blue = AlphaColor::<Srgb>::from_rgb8(0, 0, 255);
    let id = IfcGuid::from(Uuid::from_u128(10));
    let tool = text("revit-10")?;
    let both: EitherOrBoth<IfcGuid, Text> = EitherOrBoth::Both(id, tool.clone());
    let components = Components {
        selection: vec![Component { originating_system: None, reference: EitherOrBoth::Right(tool) }],
        visibility: None,
        coloring: vec![
            Coloring { color: red, components: nev![Component { originating_system: None, reference: EitherOrBoth::Left(id) }] },
            Coloring { color: blue, components: nev![Component { originating_system: None, reference: EitherOrBoth::Left(id) }] },
        ],
    };
    let present = presentation(&components);
    assert_eq!(present(Some(&both), None), Some(Presentation { selected: true, color: Some(red) }));
    assert_eq!(present(None, None), Some(Presentation { selected: false, color: None }));
    Ok(())
}

#[property_test]
fn visibility_builder_roundtrips_through_presentation(
    #[strategy = any::<bool>()] default: bool,
    #[strategy = prop::collection::vec(0_u8..=3, 1..=8)] vis_hints: Vec<u8>,
    #[strategy = prop::collection::vec(0_u8..=3, 0..=8)] hid_hints: Vec<u8>,
) {
    let decode_hint = |code: u8| match code {
        1 => Some(ViewSetupHint::Spaces),
        2 => Some(ViewSetupHint::SpaceBoundaries),
        3 => Some(ViewSetupHint::Openings),
        _ => None,
    };
    let visible: Vec<_> = vis_hints.iter().enumerate().map(|(index, &hint)| (component((index + 1).strict_cast::<u128>()), decode_hint(hint))).collect();
    let hidden: Vec<_> = hid_hints.iter().enumerate().map(|(index, &hint)| (component((index + 100).strict_cast::<u128>()), decode_hint(hint))).collect();
    let built = visibility(default, visible.clone(), hidden.clone());
    let components = Components { selection: Vec::new(), visibility: Some(built), coloring: Vec::new() };
    let present = presentation(&components);
    visible.iter().try_for_each(|(comp, hint)| {
        prop_assert!(present(Some(&comp.reference), *hint).is_some(), "visible item missing: default={} hint={:?}", default, hint);
        Ok(())
    })?;
    hidden.iter().try_for_each(|(comp, hint)| {
        prop_assert!(present(Some(&comp.reference), *hint).is_none(), "hidden item shown: default={} hint={:?}", default, hint);
        Ok(())
    })?;
}

#[rstest]
#[case::parallel_up("0", "0", "1", "0", "0", "1")]
#[case::zero_direction("0", "0", "0", "0", "1", "0")]
#[case::near_collinear_underflow("0", "0", "1", "1e-200", "0", "1")]
fn camera_refuses_degenerate_or_near_collinear_vectors(#[case] dx: &str, #[case] dy: &str, #[case] dz: &str, #[case] ux: &str, #[case] uy: &str, #[case] uz: &str) -> Result<(), Failure> {
    let tid = topic_uuid(0x8300);
    let vid = viewpoint_uuid(0x8301);
    let markup = format!(
        r#"<Markup><Topic Guid="{tid}" TopicType="Clash" TopicStatus="Open"><Title>Cam</Title>
  <CreationDate>2026-03-15T10:30:00Z</CreationDate><CreationAuthor>a@b.c</CreationAuthor>
  <Viewpoints><ViewPoint Guid="{vid}"><Viewpoint>{vid}.bcfv</Viewpoint></ViewPoint></Viewpoints>
</Topic></Markup>"#
    );
    let bcfv = format!(
        r#"<VisualizationInfo Guid="{vid}">
  <PerspectiveCamera>
    <CameraViewPoint><X>0</X><Y>0</Y><Z>0</Z></CameraViewPoint>
    <CameraDirection><X>{dx}</X><Y>{dy}</Y><Z>{dz}</Z></CameraDirection>
    <CameraUpVector><X>{ux}</X><Y>{uy}</Y><Z>{uz}</Z></CameraUpVector>
    <FieldOfView>60</FieldOfView>
    <AspectRatio>1</AspectRatio>
  </PerspectiveCamera>
</VisualizationInfo>"#
    );
    let bytes = zip_bytes(&[("bcf.version", VERSION_3.as_bytes()), (&format!("{tid}/markup.bcf"), markup.as_bytes()), (&format!("{tid}/{vid}.bcfv"), bcfv.as_bytes())])?;
    let got = read(Cursor::new(bytes));
    assert_matches!(got, Err(errors) if matches!(errors.first(), BcfError::Element { element, .. } if element.as_ref() == "CameraUpVector"), "dir=({dx},{dy},{dz}) up=({ux},{uy},{uz})");
    Ok(())
}
