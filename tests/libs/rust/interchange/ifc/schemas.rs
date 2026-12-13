use std::assert_matches;

use approx::assert_abs_diff_eq;
use indexmap::IndexMap;
use rasm_ifc::schemas::{self, GlobalWarmingPotential, IsExternal, Name, NumberOfStoreys};
use rasm_ifc::{ArrayRestrictions, DataType, EnumRestrictions, Fault, IfcError, Node, Quantity, QuantityKind, Schema, Value, ValueDescription, read};
use rstest::rstest;
use serde_json::json;
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::{Failure, Missing, composed, layer, obj_schema, path, schema, vd};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn read_decodes_valid_ifcx_layer_and_refuses_trailing_bytes_with_path() -> Result<(), Failure> {
    let valid = json!({
        "header": { "id": "l1", "ifcxVersion": "ifcx_alpha", "dataVersion": "1", "author": "a", "timestamp": "2026-01-01T00:00:00Z" },
        "imports": [],
        "schemas": {},
        "data": []
    });
    let bytes = serde_json::to_vec(&valid)?;
    let decoded = read(&bytes, None)?;
    assert_eq!(&*decoded.header.id, "l1");

    let mut trailing = bytes;
    trailing.extend_from_slice(b" trailing");
    assert_matches!(read(&trailing, None), Err(IfcError::Decode { url: None, .. }));

    let bad_field = br#"{"header":{"id":"l1","ifcxVersion":"wrong","dataVersion":"1","author":"a","timestamp":"2026-01-01"},"imports":[],"schemas":{},"data":[]}"#;
    let err = read(bad_field, None);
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
        "header": { "id": "q", "ifcxVersion": "ifcx_alpha", "dataVersion": "1", "author": "a", "timestamp": "2026-01-01T00:00:00Z" },
        "imports": [],
        "schemas": { "test::q": { "value": { "dataType": "Real", "quantityKind": kind_name } } },
        "data": [{ "path": "n", "attributes": { "test::q": numeric } }]
    });
    let model = composed(read(&serde_json::to_vec(&raw)?, None)?)?;
    let val = model.get(&path("n")?)?.attributes.get("test::q").ok_or(Failure::Missing(Missing::Quantity))?;
    let quantity = match **val {
        Value::Quantity(value) => Ok(value),
        Value::Boolean(_) | Value::Integer(_) | Value::Real(_) | Value::String(_) | Value::DateTime(_) | Value::Array(_) | Value::Object(_) | Value::Reference(_) | Value::Blob(_) =>
            Err(Failure::Missing(Missing::ValueQuantity)),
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
    let mut definitions = IndexMap::new();
    definitions.insert("base".into(), obj_schema(vec![("a", vd(false, DataType::Integer))]));
    definitions.insert(
        "left".into(),
        Schema {
            uri: None,
            value: ValueDescription {
                data_type: DataType::Object { restrictions: Some(rasm_ifc::ObjectRestrictions { values: IndexMap::from([("b".into(), vd(true, DataType::Boolean))]) }) },
                optional: false,
                inherits: vec!["base".into()],
            },
        },
    );
    definitions.insert(
        "right".into(),
        Schema {
            uri: None,
            value: ValueDescription {
                data_type: DataType::Object { restrictions: Some(rasm_ifc::ObjectRestrictions { values: IndexMap::from([("c".into(), vd(false, DataType::String))]) }) },
                optional: false,
                inherits: vec!["base".into()],
            },
        },
    );
    definitions
        .insert("diamond".into(), Schema { uri: None, value: ValueDescription { data_type: DataType::Object { restrictions: None }, optional: false, inherits: vec!["left".into(), "right".into()] } });
    definitions.insert("enum_t".into(), schema(DataType::Enum { restrictions: EnumRestrictions { options: vec!["A".into(), "B".into()] } }));
    definitions.insert(
        "arr_t".into(),
        schema(DataType::Array { restrictions: Box::new(ArrayRestrictions { min: Some(2), max: Some(3), value: vd(false, DataType::Real { quantity_kind: Some(QuantityKind::Length) }) }) }),
    );
    let mut node = Node::new(path("item")?);
    node.attributes.insert("diamond".into(), Some(json!({ "a": 1, "c": "ok" })));
    node.attributes.insert("enum_t".into(), Some(json!("A")));
    node.attributes.insert("arr_t".into(), Some(json!([1.0, 2.5])));
    let model = composed(layer("ok", definitions.clone(), vec![node]))?;
    let item = model.get(&path("item")?)?;
    assert_eq!(item.attributes.get("diamond").map(|value| &**value), Some(&Value::Object(Box::new(IndexMap::from([("a".into(), Value::Integer(1)), ("c".into(), Value::String("ok".into()))])))));
    assert_eq!(item.attributes.get("enum_t").map(|value| &**value), Some(&Value::String("A".into())));
    assert_eq!(
        item.attributes.get("arr_t").map(|value| &**value),
        Some(&Value::Array(vec![Value::Quantity(Quantity::Length(Length::new::<meter>(1.0))), Value::Quantity(Quantity::Length(Length::new::<meter>(2.5)))]))
    );

    let mut bad_enum = Node::new(path("bad_enum")?);
    bad_enum.attributes.insert("enum_t".into(), Some(json!("Z")));
    assert_matches!(rasm_ifc::composition::compose(nonempty_collections::nev![layer("bad1", definitions.clone(), vec![bad_enum])]), Err(errors) if matches!(errors.first(), IfcError::Invalid { .. }));

    let mut bad_arr = Node::new(path("bad_arr")?);
    bad_arr.attributes.insert("arr_t".into(), Some(json!([1.0])));
    assert_matches!(rasm_ifc::composition::compose(nonempty_collections::nev![layer("bad2", definitions.clone(), vec![bad_arr])]), Err(errors) if matches!(errors.first(), IfcError::Invalid { .. }));

    definitions.insert("incompatible".into(), Schema { uri: None, value: ValueDescription { data_type: DataType::Boolean, optional: false, inherits: vec!["base".into()] } });
    let mut incompatible = Node::new(path("bad_inheritance")?);
    incompatible.attributes.insert("incompatible".into(), Some(json!(true)));
    let result = rasm_ifc::composition::compose(nonempty_collections::nev![layer("incompatible", definitions.clone(), vec![incompatible])]);
    assert_matches!(result, Err(errors) if matches!(errors.first(), IfcError::Invalid { node: at, attribute, .. } if at.to_string() == "bad_inheritance" && &**attribute == "incompatible"));

    let mut undeclared = Node::new(path("u")?);
    undeclared.attributes.insert("missing::attr".into(), Some(json!(1)));
    assert_matches!(
        rasm_ifc::composition::compose(nonempty_collections::nev![layer("bad3", definitions, vec![undeclared])]),
        Err(errors) if matches!(errors.first(), IfcError::Attribute { reason: Fault::Undeclared, .. })
    );
    Ok(())
}

#[test]
fn typed_properties_roundtrip_via_encoded_and_attribute() -> Result<(), Failure> {
    let mut definitions = IndexMap::new();
    definitions.insert("bsi::ifc::prop::Name".into(), schema(DataType::String));
    definitions.insert("bsi::ifc::prop::IsExternal".into(), schema(DataType::Boolean));
    definitions.insert("bsi::ifc::prop::NumberOfStoreys".into(), schema(DataType::Integer));
    definitions.insert("bsi::ifc::prop::Length".into(), schema(DataType::Real { quantity_kind: Some(QuantityKind::Length) }));
    definitions.insert("bsi::ifc-mat::prop::GWP".into(), schema(DataType::Object { restrictions: None }));
    let mut node = Node::new(path("wall")?);
    node.attributes.insert("bsi::ifc::prop::Name".into(), Some(json!("Exterior Wall")));
    node.attributes.insert("bsi::ifc::prop::IsExternal".into(), Some(json!(true)));
    node.attributes.insert("bsi::ifc::prop::NumberOfStoreys".into(), Some(json!(4)));
    node.attributes.insert("bsi::ifc::prop::Length".into(), Some(json!(6.25)));
    node.attributes.insert("bsi::ifc-mat::prop::GWP".into(), Some(json!({ "A1-A3": 120.5 })));
    let model = composed(layer("props", definitions, vec![node]))?;
    let wall = model.get(&path("wall")?)?;
    assert_eq!(schemas::attribute::<Name>(wall)?, Some(Name("Exterior Wall".into())));
    assert_eq!(schemas::attribute::<IsExternal>(wall)?, Some(IsExternal(true)));
    assert_eq!(schemas::attribute::<NumberOfStoreys>(wall)?, Some(NumberOfStoreys(4)));
    assert_eq!(schemas::attribute::<schemas::Length>(wall)?, Some(schemas::Length(Length::new::<meter>(6.25))));
    let gwp = schemas::attribute::<GlobalWarmingPotential>(wall)?.ok_or(Failure::Missing(Missing::Gwp))?;
    assert_abs_diff_eq!(gwp.0["A1-A3"], 120.5, epsilon = 1.0e-12);
    let (id, encoded_val) = schemas::encoded(&path("wall")?, &Name("Encoded".into()))?;
    assert_eq!(&*id, "bsi::ifc::prop::Name");
    assert_eq!(encoded_val, Some(Value::String("Encoded".into())));
    Ok(())
}
