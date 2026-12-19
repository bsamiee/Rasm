use std::assert_matches;
use std::sync::Arc;

use indexmap::IndexMap;
use nonempty_collections::nev;
use proptest::{prop_assert_eq, property_test};
use rasm_ifc::composition::{Subject, federate};
use rasm_ifc::edits::{diff, effective_diff, merge, overlay};
use rasm_ifc::schemas::{ArrayRestrictions, DataType, ValueDescription};
use rasm_ifc::{IfcError, Node, Value};
use serde_json::json;

use crate::{Failure, composed, definitions, described, header, layer, links, name, node, path, schemas};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn overlay_validates_against_model_and_prunes_unreachable_schemas() -> Result<(), Failure> {
    let refined = ValueDescription { inherits: vec!["basis".into()], ..described(DataType::Integer) };
    let value = ValueDescription { inherits: vec!["refined".into()], ..described(DataType::Integer) };
    let base_schemas = definitions([
        ("used", described(DataType::Array { restrictions: Box::new(ArrayRestrictions { min: Some(1), max: Some(1), value }) })),
        ("refined", refined),
        ("basis", described(DataType::Integer)),
        ("unused", described(DataType::String)),
    ]);
    let wall = path("W")?;
    let model = composed(layer("base", base_schemas, vec![Node::new(wall.clone())]))?;
    let extra = schemas([("extra_used", DataType::Boolean), ("extra_unused", DataType::String)]);
    let edit = node(wall, [("used", Value::Array(vec![Value::Integer(42)])), ("extra_used", Value::Boolean(true))]);
    let ov = overlay(&model, header("ov"), &extra, Vec::new(), vec![edit])?;
    assert_eq!(ov.schemas.keys().map(|key| &**key).collect::<Vec<_>>(), ["used", "refined", "basis", "extra_used", "extra_unused"]);
    assert_eq!(ov.data[0].attributes, IndexMap::from([("used".into(), Some(json!([42]))), ("extra_used".into(), Some(json!(true)))]));
    Ok(())
}

#[test]
fn three_way_merge_combines_disjoint_changes_and_reports_conflicts() -> Result<(), Failure> {
    let schemas = schemas([("a", DataType::Integer), ("b", DataType::Integer)]);
    let subject = path("N")?;
    let revision = |id, first, second| layer(id, schemas.clone(), vec![node(subject.clone(), [("a", json!(first)), ("b", json!(second))])]);
    let (base, left, right) = (revision("base", 1, 10), revision("left", 2, 10), revision("right", 1, 20));

    let merged = merge(header("m"), &base, &left, &right)?;
    let model = composed(merged)?;
    let attrs = &model.get(&subject)?.attributes;
    assert_eq!(attrs.get("a").map(Arc::as_ref), Some(&Value::Integer(2)));
    assert_eq!(attrs.get("b").map(Arc::as_ref), Some(&Value::Integer(20)));

    let got = merge(header("c"), &base, &left, &revision("cr", 3, 10));
    assert_matches!(got, Err(errors) if matches!(errors.first(), IfcError::Conflict { path, opinion: Subject::Attribute(id) } if *path == subject && &**id == "a"));
    Ok(())
}

#[test]
fn effective_diff_computes_changed_root_attribute_between_models() -> Result<(), Failure> {
    let schemas = schemas([("v", DataType::Integer)]);
    let root = path("Root")?;
    let revision = |id, value| composed(layer(id, schemas.clone(), vec![node(root.clone(), [("v", json!(value))])]));
    let (m_before, m_after) = (revision("before", 1)?, revision("after", 2)?);
    let edits = effective_diff(&m_before, &m_after);
    assert_eq!(edits, [node(root, [("v", Value::Integer(2))])]);
    Ok(())
}

#[test]
fn effective_diff_retains_local_occurrence_changes_without_rewriting_reference_identity() -> Result<(), Failure> {
    let schemas = schemas([("v", DataType::Integer)]);
    let root = Node { children: links([("instance", "Prototype")])?, ..Node::new(path("Root")?) };
    let prototype = node(path("Prototype")?, [("v", json!(1))]);
    let occurrence = path("Root/instance")?;
    let revision = |id, value| composed(layer(id, schemas.clone(), vec![root.clone(), prototype.clone(), node(occurrence.clone(), [("v", json!(value))])]));
    let (m_before, m_after) = (revision("before", 2)?, revision("after", 3)?);
    assert_eq!(effective_diff(&m_before, &m_after), [node(occurrence.clone(), [("v", Value::Integer(3))])]);
    assert_eq!(m_after.get(&occurrence)?.path, prototype.path);
    Ok(())
}

#[property_test]
fn federating_diff_onto_before_reconstructs_after_including_reordered_inherits(flip_order: bool, #[strategy = -50_i64..50] v1: i64, #[strategy = -50_i64..50] v2: i64, drop_b: bool) {
    let schemas = schemas([("x", DataType::Integer)]);
    let p1 = node(path("P1")?, [("x", json!(v1))]);
    let p2 = node(path("P2")?, [("x", json!(v2))]);
    let subject = path("Node")?;
    let inherited = [(name("a")?, Some(p1.path.clone())), (name("b")?, Some(p2.path.clone()))];
    let n_before = Node { inherits: IndexMap::from(inherited.clone()), ..Node::new(subject.clone()) };
    let inherits = match (drop_b, flip_order) {
        (true, _) => inherited.into_iter().take(1).collect(),
        (false, true) => inherited.into_iter().rev().collect(),
        (false, false) => IndexMap::from(inherited),
    };
    let n_after = Node { inherits, ..Node::new(subject) };
    let before = layer("before", schemas.clone(), vec![p1.clone(), p2.clone(), n_before]);
    let after = layer("after", schemas, vec![p1, p2, n_after]);
    let patch = diff(&before, &after);
    let reconstructed = composed(federate(nev![patch, before]))?;
    let want = composed(after)?;
    prop_assert_eq!(reconstructed.head("Node"), want.head("Node"));
}
