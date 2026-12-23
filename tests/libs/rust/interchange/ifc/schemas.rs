use core::panic::Location;
use std::assert_matches;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use indexmap::IndexMap;
use rasm_ifc::schemas::{ArrayRestrictions, DataType, EnumRestrictions, GLOBAL_WARMING_POTENTIAL, IS_EXTERNAL, LENGTH, NAME, NUMBER_OF_STOREYS, ValueDescription};
use rasm_ifc::{Fault, IfcError, Layer, Quantity, QuantityKind, Value};
use rstest::rstest;
use serde_json::json;
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::{Failure, composed, definitions, described, header, layer, node, object, path, schemas};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn read_decodes_valid_ifcx_layer_and_refuses_trailing_bytes_with_path() -> Result<(), Failure> {
    let valid = json!({
        "header": { "id": "l1", "ifcxVersion": "ifcx_alpha", "dataVersion": "1", "author": "a", "timestamp": "2026-01-01T00:00:00Z" },
        "imports": [],
        "schemas": {},
        "data": []
    });
    let bytes = serde_json::to_vec(&valid)?;
    let decoded = Layer::read(&bytes, None)?;
    assert_eq!(&*decoded.header.id, "l1");

    let trailing = [bytes.as_slice(), b" trailing"].concat();
    assert_matches!(Layer::read(&trailing, None), Err(IfcError::Decode { url: None, .. }));

    let bad_field = br#"{"header":{"id":"l1","ifcxVersion":"wrong","dataVersion":"1","author":"a","timestamp":"2026-01-01"},"imports":[],"schemas":{},"data":[]}"#;
    let err = Layer::read(bad_field, None);
    assert_matches!(err, Err(IfcError::Decode { source, .. }) if source.path().to_string() == "header.ifcxVersion");
    Ok(())
}

#[rstest]
#[case::plane_angle("Plane angle", 45.0, QuantityKind::PlaneAngle)]
#[case::plane_angle_alias("Angle", 90.0, QuantityKind::PlaneAngle)]
#[case::temperature("Thermodynamic temperature", 293.15, QuantityKind::ThermodynamicTemperature)]
#[case::temperature_alias("Temperature", 300.0, QuantityKind::ThermodynamicTemperature)]
#[case::electric_current("Electric current", 12.5, QuantityKind::ElectricCurrent)]
#[case::electric_current_alias("ElectricCurrent", 3.0, QuantityKind::ElectricCurrent)]
#[case::time("Time", 60.0, QuantityKind::Time)]
#[case::frequency("Frequency", 50.0, QuantityKind::Frequency)]
#[case::mass("Mass", 120.0, QuantityKind::Mass)]
#[case::length("Length", 3.5, QuantityKind::Length)]
#[case::velocity("Linear velocity", 1.5, QuantityKind::LinearVelocity)]
#[case::velocity_alias("Velocity", 2.0, QuantityKind::LinearVelocity)]
#[case::force("Force", 1000.0, QuantityKind::Force)]
#[case::pressure("Pressure", 101_325.0, QuantityKind::Pressure)]
#[case::area("Area", 25.0, QuantityKind::Area)]
#[case::energy("Energy", 500.0, QuantityKind::Energy)]
#[case::power("Power", 250.0, QuantityKind::Power)]
#[case::volume("Volume", 12.5, QuantityKind::Volume)]
fn all_14_si_quantity_kinds_and_aliases_decode_to_typed_quantities(#[case] kind_name: &str, #[case] numeric: f64, #[case] expected: QuantityKind) -> Result<(), Failure> {
    let raw = json!({
        "header": header("q"),
        "imports": [],
        "schemas": { "test::q": { "value": { "dataType": "Real", "quantityKind": kind_name } } },
        "data": [{ "path": "n", "attributes": { "test::q": numeric } }]
    });
    let model = composed(Layer::read(&serde_json::to_vec(&raw)?, None)?)?;
    let value = model.get(&path("n")?)?.attributes.get("test::q").map(Arc::as_ref);
    let quantity = match value {
        Some(Value::Quantity(quantity)) => Ok(*quantity),
        Some(Value::Boolean(_) | Value::Integer(_) | Value::Real(_) | Value::String(_) | Value::DateTime(_) | Value::Array(_) | Value::Object(_) | Value::Reference(_) | Value::Blob(_)) | None =>
            Err(Failure::Missing(Location::caller())),
    }?;
    assert_eq!(QuantityKind::from(quantity), expected);
    assert_abs_diff_eq!(f64::from(quantity), numeric, epsilon = 1.0e-12);
    assert!(
        expected != QuantityKind::PlaneAngle
            || matches!(quantity, Quantity::PlaneAngle(angle)
        if (angle.get::<uom::si::angle::radian>() - numeric.to_radians()).abs() <= 1.0e-12)
    );
    Ok(())
}

#[test]
fn schema_diamond_inheritance_and_constraints_validate_and_refuse_conflicts() -> Result<(), Failure> {
    let left = object([("b", ValueDescription { optional: true, ..described(DataType::Boolean) })]);
    let length = described(DataType::Real { quantity_kind: Some(QuantityKind::Length) });
    let descriptions = [
        ("base", described(object([("a", described(DataType::Integer))]))),
        ("left", ValueDescription { inherits: vec!["base".into()], ..described(left) }),
        ("right", ValueDescription { inherits: vec!["base".into()], ..described(object([("c", described(DataType::String))])) }),
        ("diamond", ValueDescription { inherits: vec!["left".into(), "right".into()], ..described(DataType::Object { restrictions: None }) }),
        ("enum_t", described(DataType::Enum { restrictions: EnumRestrictions { options: vec!["A".into(), "B".into()] } })),
        ("arr_t", described(DataType::Array { restrictions: Box::new(ArrayRestrictions { min: Some(2), max: Some(3), value: length }) })),
    ];
    let item = path("item")?;
    let valid = node(item.clone(), [("diamond", json!({ "a": 1, "c": "ok" })), ("enum_t", json!("A")), ("arr_t", json!([1.0, 2.5]))]);
    let declared = definitions(descriptions.clone());
    let model = composed(layer("ok", declared.clone(), vec![valid]))?;
    let attrs = &model.get(&item)?.attributes;
    assert_eq!(attrs.get("diamond").map(Arc::as_ref), Some(&Value::Object(Box::new(IndexMap::from([("a".into(), Value::Integer(1)), ("c".into(), Value::String("ok".into()))])))));
    assert_eq!(attrs.get("enum_t").map(Arc::as_ref), Some(&Value::String("A".into())));
    assert_eq!(attrs.get("arr_t").map(Arc::as_ref), Some(&Value::Array([1.0, 2.5].into_iter().map(Length::new::<meter>).map(Quantity::Length).map(Value::Quantity).collect())));

    [node(path("bad_enum")?, [("enum_t", json!("Z"))]), node(path("bad_arr")?, [("arr_t", json!([1.0]))])].into_iter().for_each(|invalid| {
        assert_matches!(composed(layer("invalid", declared.clone(), vec![invalid])), Err(Failure::IfcMany(errors)) if matches!(errors.first(), IfcError::Invalid { .. }));
    });
    let incompatible = ValueDescription { inherits: vec!["base".into()], ..described(DataType::Boolean) };
    let with_incompatible = definitions(descriptions.into_iter().chain([("incompatible", incompatible)]));
    let subject = path("bad_inheritance")?;
    let invalid = node(subject.clone(), [("incompatible", json!(true))]);
    let result = composed(layer("incompatible", with_incompatible, vec![invalid]));
    assert_matches!(result, Err(Failure::IfcMany(errors)) if matches!(errors.first(), IfcError::Invalid { node, attribute, .. } if *node == subject && &**attribute == "incompatible"));

    let undeclared = node(path("u")?, [("missing::attr", json!(1))]);
    assert_matches!(
        composed(layer("bad3", declared, vec![undeclared])),
        Err(Failure::IfcMany(errors)) if matches!(errors.first(), IfcError::Attribute { reason: Fault::Undeclared, .. })
    );
    Ok(())
}

#[test]
fn typed_properties_roundtrip_via_encoded_and_attribute() -> Result<(), Failure> {
    let definitions = schemas([
        (NAME.id, DataType::String),
        (IS_EXTERNAL.id, DataType::Boolean),
        (NUMBER_OF_STOREYS.id, DataType::Integer),
        (LENGTH.id, DataType::Real { quantity_kind: Some(QuantityKind::Length) }),
        (GLOBAL_WARMING_POTENTIAL.id, DataType::Object { restrictions: None }),
    ]);
    let subject = path("wall")?;
    let properties = node(subject.clone(), [
        (NAME.id, json!("Exterior Wall")),
        (IS_EXTERNAL.id, json!(true)),
        (NUMBER_OF_STOREYS.id, json!(4)),
        (LENGTH.id, json!(6.25)),
        (GLOBAL_WARMING_POTENTIAL.id, json!({ "A1-A3": 120.5 })),
    ]);
    let model = composed(layer("props", definitions, vec![properties]))?;
    let wall = model.get(&subject)?;
    assert_eq!(NAME.read(wall)?, Some("Exterior Wall".into()));
    assert_eq!(IS_EXTERNAL.read(wall)?, Some(true));
    assert_eq!(NUMBER_OF_STOREYS.read(wall)?, Some(4));
    assert_eq!(LENGTH.read(wall)?, Some(Length::new::<meter>(6.25)));
    let gwp = GLOBAL_WARMING_POTENTIAL.read(wall)?.ok_or(Location::caller())?;
    assert_abs_diff_eq!(gwp["A1-A3"], 120.5, epsilon = 1.0e-12);
    let (id, encoded_val) = NAME.encode(&subject, &"Encoded".into())?;
    assert_eq!(&*id, "bsi::ifc::prop::Name");
    assert_eq!(encoded_val, Some(Value::String("Encoded".into())));
    Ok(())
}
