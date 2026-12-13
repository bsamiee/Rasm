use std::assert_matches;

use indexmap::IndexMap;
use nonempty_collections::nev;
use proptest::prelude::*;
use proptest::property_test;
use rasm_ifc::composition::{compose, federate};
use rasm_ifc::edits::{diff, effective_diff, merge, overlay};
use rasm_ifc::{ArrayRestrictions, DataType, IfcError, Node, Value, ValueDescription};
use serde_json::json;

use crate::{Failure, composed, header, layer, name, path, schema};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn overlay_validates_against_model_and_prunes_unreachable_schemas() -> Result<(), Failure> {
    let refined = ValueDescription { inherits: vec!["basis".into()], ..schema(DataType::Integer).value };
    let value = ValueDescription { inherits: vec!["refined".into()], ..schema(DataType::Integer).value };
    let used = schema(DataType::Array { restrictions: Box::new(ArrayRestrictions { min: Some(1), max: Some(1), value }) });
    let base_schemas = IndexMap::from([
        ("used".into(), used),
        ("refined".into(), rasm_ifc::Schema { uri: None, value: refined }),
        ("basis".into(), schema(DataType::Integer)),
        ("unused".into(), schema(DataType::String)),
    ]);
    let model = composed(layer("base", base_schemas, vec![Node::new(path("W")?)]))?;
    let extra = IndexMap::from([("extra_used".into(), schema(DataType::Boolean)), ("extra_unused".into(), schema(DataType::String))]);
    let mut edit = Node::new(path("W")?);
    edit.attributes.insert("used".into(), Some(Value::Array(vec![Value::Integer(42)])));
    edit.attributes.insert("extra_used".into(), Some(Value::Boolean(true)));
    let ov = overlay(&model, header("ov"), &extra, Vec::new(), vec![edit])?;
    assert_eq!(ov.schemas.keys().map(|key| &**key).collect::<Vec<_>>(), ["used", "refined", "basis", "extra_used", "extra_unused"]);
    assert_eq!(ov.data[0].attributes, IndexMap::from([("used".into(), Some(json!([42]))), ("extra_used".into(), Some(json!(true)))]));
    Ok(())
}

#[test]
fn three_way_merge_combines_disjoint_changes_and_reports_conflicts() -> Result<(), Failure> {
    let schemas = IndexMap::from([("a".into(), schema(DataType::Integer)), ("b".into(), schema(DataType::Integer))]);
    let mut base_n = Node::new(path("N")?);
    base_n.attributes.insert("a".into(), Some(json!(1)));
    base_n.attributes.insert("b".into(), Some(json!(10)));
    let base = layer("base", schemas.clone(), vec![base_n.clone()]);

    let mut left_n = base_n.clone();
    left_n.attributes.insert("a".into(), Some(json!(2)));
    let left = layer("left", schemas.clone(), vec![left_n]);

    let mut right_n = base_n.clone();
    right_n.attributes.insert("b".into(), Some(json!(20)));
    let right = layer("right", schemas.clone(), vec![right_n]);

    let merged = merge(header("m"), &base, &left, &right)?;
    let model = composed(merged)?;
    let node = model.get(&path("N")?)?;
    assert_eq!(node.attributes.get("a").map(|value| &**value), Some(&Value::Integer(2)));
    assert_eq!(node.attributes.get("b").map(|value| &**value), Some(&Value::Integer(20)));

    let mut conflict_right = base_n;
    conflict_right.attributes.insert("a".into(), Some(json!(3)));
    let got = merge(header("c"), &base, &left, &layer("cr", schemas, vec![conflict_right]));
    let subject = path("N")?;
    assert_matches!(got, Err(errors) if matches!(errors.first(), IfcError::Conflict { path, opinion: rasm_ifc::composition::Subject::Attribute(id) } if *path == subject && &**id == "a"));
    Ok(())
}

#[test]
fn effective_diff_computes_changed_root_attribute_between_models() -> Result<(), Failure> {
    let schemas = IndexMap::from([("v".into(), schema(DataType::Integer))]);
    let mut before_node = Node::new(path("Root")?);
    before_node.attributes.insert("v".into(), Some(json!(1)));
    let mut after_node = Node::new(path("Root")?);
    after_node.attributes.insert("v".into(), Some(json!(2)));
    let m_before = composed(layer("before", schemas.clone(), vec![before_node]))?;
    let m_after = composed(layer("after", schemas, vec![after_node]))?;
    let edits = effective_diff(&m_before, &m_after);
    let mut want = Node::new(path("Root")?);
    want.attributes.insert("v".into(), Some(Value::Integer(2)));
    assert_eq!(edits, [want]);
    Ok(())
}

#[test]
fn effective_diff_retains_local_occurrence_changes_without_rewriting_reference_identity() -> Result<(), Failure> {
    let schemas = IndexMap::from([("v".into(), schema(DataType::Integer))]);
    let mut root = Node::new(path("Root")?);
    root.children.insert(name("instance")?, Some(path("Prototype")?));
    let mut prototype = Node::new(path("Prototype")?);
    prototype.attributes.insert("v".into(), Some(json!(1)));
    let occurrence = path("Root/instance")?;
    let mut before = Node::new(occurrence.clone());
    before.attributes.insert("v".into(), Some(json!(2)));
    let mut after = Node::new(occurrence.clone());
    after.attributes.insert("v".into(), Some(json!(3)));
    let m_before = composed(layer("before", schemas.clone(), vec![root.clone(), prototype.clone(), before]))?;
    let m_after = composed(layer("after", schemas, vec![root, prototype, after]))?;
    let mut want = Node::new(occurrence.clone());
    want.attributes.insert("v".into(), Some(Value::Integer(3)));
    assert_eq!(effective_diff(&m_before, &m_after), [want]);
    assert_eq!(m_after.get(&occurrence)?.path, path("Prototype")?);
    Ok(())
}

#[property_test]
fn federating_diff_onto_before_reconstructs_after_including_reordered_inherits(
    #[strategy = any::<bool>()] flip_order: bool,
    #[strategy = -50_i64..50] v1: i64,
    #[strategy = -50_i64..50] v2: i64,
    #[strategy = any::<bool>()] drop_b: bool,
) {
    let schemas = IndexMap::from([("x".into(), schema(DataType::Integer))]);
    let mut p1 = Node::new(path("P1").map_err(|error| TestCaseError::fail(error.to_string()))?);
    p1.attributes.insert("x".into(), Some(json!(v1)));
    let mut p2 = Node::new(path("P2").map_err(|error| TestCaseError::fail(error.to_string()))?);
    p2.attributes.insert("x".into(), Some(json!(v2)));
    let node = path("Node").map_err(|error| TestCaseError::fail(error.to_string()))?;
    let inherited =
        [(name("a").map_err(|error| TestCaseError::fail(error.to_string()))?, Some(p1.path.clone())), (name("b").map_err(|error| TestCaseError::fail(error.to_string()))?, Some(p2.path.clone()))];
    let mut n_before = Node::new(node.clone());
    n_before.inherits = inherited.clone().into_iter().collect();
    let mut n_after = Node::new(node);
    n_after.inherits = match (drop_b, flip_order) {
        (true, _) => inherited.into_iter().take(1).collect(),
        (false, true) => inherited.into_iter().rev().collect(),
        (false, false) => inherited.into_iter().collect(),
    };
    let before = layer("before", schemas.clone(), vec![p1.clone(), p2.clone(), n_before]);
    let after = layer("after", schemas, vec![p1, p2, n_after]);
    let patch = diff(&before, &after);
    let reconstructed = compose(nev![federate(nev![patch, before])]).map_err(|error| TestCaseError::fail(Failure::from(error).to_string()))?;
    let want = compose(nev![after]).map_err(|error| TestCaseError::fail(Failure::from(error).to_string()))?;
    prop_assert_eq!(reconstructed.head("Node"), want.head("Node"));
}
