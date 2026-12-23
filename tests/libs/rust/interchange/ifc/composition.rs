use core::panic::Location;
use std::assert_matches;
use std::collections::BTreeSet;
use std::sync::Arc;

use indexmap::IndexMap;
use nonempty_collections::nev;
use rasm_ifc::composition::{Subject, compose, compose_partial, conflicts, federate, opinions};
use rasm_ifc::schemas::DataType;
use rasm_ifc::{IfcError, Node, Path, Value};
use serde_json::json;

use crate::{Failure, composed, layer, links, name, node, path, schemas};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn federate_opinions_conflicts_and_tombstones_follow_layer_strength() -> Result<(), Failure> {
    let schemas = schemas([("k", DataType::String), ("drop", DataType::Integer)]);
    let root_path = path("root")?;
    let weak_node = node(root_path.clone(), [("k", json!("weak")), ("drop", json!(1))]);
    let strong_node = Node { attributes: IndexMap::from([("k".into(), Some(json!("strong"))), ("drop".into(), None)]), ..Node::new(root_path.clone()) };
    let layers = nev![layer("strong", schemas.clone(), vec![strong_node]), layer("weak", schemas, vec![weak_node])];
    let opinions = opinions(&layers);
    let actual = opinions.get(&(&root_path, Subject::Attribute("k"))).ok_or(Location::caller())?;
    let actual = actual.iter().map(|(header, value)| (&*header.id, value.and_then(itertools::Either::right))).collect::<Vec<_>>();
    let strong = json!("strong");
    let weak = json!("weak");
    assert_eq!(actual, vec![("strong", Some(&strong)), ("weak", Some(&weak))]);
    assert_eq!(
        conflicts(&layers)
            .map(|((_, subject), _)| match subject {
                Subject::Attribute(id) => id,
                Subject::Child(_) | Subject::Inherit(_) => "unexpected relation",
            })
            .collect::<BTreeSet<_>>(),
        BTreeSet::from(["drop", "k"]),
    );
    let model = composed(federate(layers))?;
    let root = model.get(&root_path)?;
    assert_eq!(root.attributes.get("k").map(Arc::as_ref), Some(&Value::String("strong".into())));
    assert!(!root.attributes.contains_key("drop"), "tombstone None must remove inherited attribute");
    Ok(())
}

#[test]
fn acyclic_intra_head_reference_composes_without_false_cycle() -> Result<(), Failure> {
    let target = path("A/x")?;
    let root = Node { children: links([("y", "Y"), ("x", "X")])?, ..Node::new(path("A")?) };
    let source = node(path("A/y")?, [("tag", json!("from-y"))]);
    let inheritor = Node { inherits: links([("base", "A/y")])?, ..Node::new(target.clone()) };
    let model = composed(layer("intra", schemas([("tag", DataType::String)]), vec![root, source, inheritor]))?;
    assert_eq!(model.get(&target)?.attributes.get("tag").map(Arc::as_ref), Some(&Value::String("from-y".into())));
    Ok(())
}

#[test]
fn genuine_cross_head_and_self_cycles_return_cycle_error() -> Result<(), Failure> {
    let left = Node { inherits: links([("b", "B")])?, ..Node::new(path("A")?) };
    let right = Node { inherits: links([("a", "A")])?, ..Node::new(path("B")?) };
    let got = compose(nev![layer("cyc", IndexMap::new(), vec![left, right])]);
    let cross_errors = got.err().ok_or(Location::caller())?;
    assert_matches!(&cross_errors[..], [IfcError::Cycle { head: first }, IfcError::Cycle { head: second }] if BTreeSet::from([&***first, &***second]) == BTreeSet::from(["A", "B"]));

    let self_loop = Node { children: links([("self", "S")])?, ..Node::new(path("S")?) };
    let got_self = compose(nev![layer("self", IndexMap::new(), vec![self_loop])]);
    assert_matches!(got_self, Err(errors) if matches!(errors.first(), IfcError::Cycle { .. }));
    Ok(())
}

#[test]
fn intra_head_sibling_cycle_is_refused_even_though_head_graph_is_acyclic() -> Result<(), Failure> {
    let left = Node { children: links([("x", "X"), ("y", "Y")])?, ..Node::new(path("A")?) };
    let first = Node { inherits: links([("source", "A/y")])?, ..Node::new(path("A/x")?) };
    let second = Node { inherits: links([("source", "A/x")])?, ..Node::new(path("A/y")?) };
    let got = compose(nev![layer("cycle", IndexMap::new(), vec![left, first, second])]);
    assert_matches!(got, Err(errors) if matches!(errors.first(), IfcError::Cycle { head } if &***head == "A") && errors.len().get() == 1);
    Ok(())
}

#[test]
fn occurrences_returns_empty_for_nonexistent_path_and_all_paths_for_shared_node() -> Result<(), Failure> {
    let root_path = path("Root")?;
    let shared_path = path("Shared")?;
    let root = Node { children: links([("left", "Shared"), ("right", "Shared")])?, ..Node::new(root_path.clone()) };
    let shared = Node::new(shared_path.clone());
    let model = composed(layer("occ", IndexMap::new(), vec![root, shared]))?;
    assert_eq!(model.occurrences(&shared_path).into_iter().collect::<BTreeSet<_>>(), BTreeSet::from([path("Root/left")?, path("Root/right")?]));
    assert_eq!(model.occurrences(&root_path), [root_path]);
    assert_eq!(model.occurrences(&path("DoesNotExist")?), Vec::<Path>::new());
    Ok(())
}

#[test]
fn compose_partial_collects_missing_targets_and_deep_chain_eq_and_drop_are_iterative() -> Result<(), Failure> {
    let broken = Node { children: links([("bad", "Missing/sub")])?, ..Node::new(path("P")?) };
    let (_, failures) = compose_partial(nev![layer("part", IndexMap::new(), vec![broken])]);
    assert_matches!(failures.first(), Some(IfcError::Missing { .. }));

    let depth = 10_000_usize;
    let paths = (0..depth).map(|index| path(&format!("N{index}"))).collect::<Result<Vec<_>, _>>()?;
    let next = name("next")?;
    let nodes = paths
        .iter()
        .cloned()
        .zip(paths.iter().skip(1).map(Some).chain([None]))
        .map(|(path, child)| Node { children: child.map(|target| (next.clone(), Some(target.clone()))).into_iter().collect(), ..Node::new(path) })
        .collect::<Vec<_>>();
    let m1 = composed(layer("deep1", IndexMap::new(), nodes.clone()))?;
    let m2 = composed(layer("deep2", IndexMap::new(), nodes))?;
    let root = m1.head("N0").ok_or(Location::caller())?;
    let other = m2.head("N0").ok_or(Location::caller())?;
    assert!(root == other, "independent composed chains differ");
    let tail = paths.last().ok_or(Location::caller())?;
    assert_eq!(m1.ancestors(tail).count(), depth - 1);
    drop(m1);
    drop(m2);
    Ok(())
}
