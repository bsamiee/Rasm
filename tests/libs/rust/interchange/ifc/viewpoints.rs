use indexmap::IndexMap;
use itertools::EitherOrBoth;
use rasm_bcf::{Component, Components, IfcGuid, Presentation, ViewSetupHint, Visibility};
use rasm_ifc::schemas::Attribute as _;
use rasm_ifc::spatial::{Class, SpaceBoundary};
use rasm_ifc::viewpoints::{hint, node_presentation, reference, referent};
use rasm_ifc::{DataType, Node};
use rstest::rstest;
use serde_json::json;
use uuid::Uuid;

use crate::{Failure, composed, layer, path, schema};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::ifc_guid_22("0000000000000000000001", Some(1))]
#[case::hyphenated_uuid_36("9808fd7f-dc48-478e-9217-628e833d5611", Some(0x9808_fd7f_dc48_478e_9217_628e_833d_5611))]
#[case::short_name("Wall1", None)]
#[case::non_guid_22_chars("MainEntranceDoorFrame1", None)]
#[case::non_guid_36_chars("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz", None)]
fn reference_recognizes_guids_and_treats_non_guid_names_as_none(#[case] head_name: &str, #[case] expected: Option<u128>) -> Result<(), Failure> {
    let got = reference(&path(head_name)?);
    assert_eq!(got, expected.map(|value| EitherOrBoth::Left(IfcGuid::from(Uuid::from_u128(value)))), "head `{head_name}`");
    Ok(())
}

#[test]
fn referent_hint_and_node_presentation_integrate_with_bcf_components() -> Result<(), Failure> {
    let uuid = Uuid::from_u128(0x9808_fd7f_dc48_478e_9217_628e_833d_5611);
    let guid = IfcGuid::from(uuid);
    let definitions = IndexMap::from([
        (Class::ID.into(), schema(DataType::Object { restrictions: None })),
        (SpaceBoundary::ID.into(), schema(DataType::Object { restrictions: None })),
    ]);
    let mut space = Node::new(path(&uuid.hyphenated().to_string())?);
    space.attributes.insert(Class::ID.into(), Some(json!({ "code": "IfcSpace", "uri": "https://example.com/ifc" })));
    let mut opening = Node::new(path(&guid.to_string())?);
    opening.attributes.insert(Class::ID.into(), Some(json!({ "code": "IfcOpeningElement", "uri": "https://example.com/ifc" })));
    let mut plain = Node::new(path("MainEntranceDoorFrame1")?);
    plain.attributes.insert(Class::ID.into(), Some(json!({ "code": "IfcDoor", "uri": "https://example.com/ifc" })));
    let model = composed(layer("vp", definitions, vec![space, opening, plain]))?;

    let space_ref = EitherOrBoth::Left(guid);
    assert_eq!(referent(&model, &space_ref).map(|node| &node.path), Some(&path(&uuid.hyphenated().to_string())?));
    let space_node = model.get(&path(&uuid.hyphenated().to_string())?)?;
    let opening_node = model.get(&path(&guid.to_string())?)?;
    let plain_node = model.get(&path("MainEntranceDoorFrame1")?)?;
    assert_eq!(hint(space_node)?, Some(ViewSetupHint::Spaces));
    assert_eq!(hint(opening_node)?, Some(ViewSetupHint::Openings));
    assert_eq!(hint(plain_node)?, None);

    let components = Components {
        selection: vec![Component { originating_system: None, reference: space_ref }],
        visibility: Some(Visibility { default: true, view_setup_hints: std::collections::BTreeSet::from([ViewSetupHint::Spaces]), exceptions: Vec::new() }),
        coloring: Vec::new(),
    };
    let present = node_presentation(&components);
    assert_eq!(present(space_node)?, Some(Presentation { selected: true, color: None }));
    assert_eq!(present(opening_node)?, None, "Openings not in view_setup_hints");
    assert_eq!(present(plain_node)?, Some(Presentation { selected: false, color: None }), "22-char non-GUID door must inherit default visibility");
    Ok(())
}
