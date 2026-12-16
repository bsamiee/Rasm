use std::assert_matches;
use std::collections::BTreeSet;

use indexmap::IndexMap;
use nonempty_collections::nev;
use rasm_ifc::composition::{Subject, compose, compose_partial, conflicts, federate, opinions};
use rasm_ifc::{DataType, IfcError, Node, Value};
use serde_json::json;

use crate::{Failure, Missing, composed, layer, name, path, schema};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn federate_opinions_conflicts_and_tombstones_follow_layer_strength() -> Result<(), Failure> {
    let schemas = IndexMap::from([("k".into(), schema(DataType::String)), ("drop".into(), schema(DataType::Integer))]);
    let mut weak_node = Node::new(path("root")?);
    weak_node.attributes.insert("k".into(), Some(json!("weak")));
    weak_node.attributes.insert("drop".into(), Some(json!(1)));
    let mut strong_node = Node::new(path("root")?);
    strong_node.attributes.insert("k".into(), Some(json!("strong")));
    strong_node.attributes.insert("drop".into(), None);
    let layers = nev![layer("strong", schemas.clone(), vec![strong_node]), layer("weak", schemas, vec![weak_node])];
    let op = opinions(&layers);
    let root_path = path("root")?;
    let opinions = op.get(&(&root_path, Subject::Attribute("k"))).ok_or(Failure::Missing(Missing::AttributeOpinions))?;
    let actual = opinions.iter().map(|(header, value)| (&*header.id, value.and_then(itertools::Either::right))).collect::<Vec<_>>();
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
    let fed = federate(layers);
    let model = composed(fed)?;
    let root = model.get(&path("root")?)?;
    assert_eq!(root.attributes.get("k").map(|value| &**value), Some(&Value::String("strong".into())));
    assert!(!root.attributes.contains_key("drop"), "tombstone None must remove inherited attribute");
    Ok(())
}

#[test]
fn genuine_cross_head_and_self_cycles_return_cycle_error() -> Result<(), Failure> {
    let mut left = Node::new(path("A")?);
    left.inherits.insert(name("b")?, Some(path("B")?));
    let mut right = Node::new(path("B")?);
    right.inherits.insert(name("a")?, Some(path("A")?));
    let got = compose(nev![layer("cyc", IndexMap::new(), vec![left, right])]);
    let cross_errors = got.err().ok_or(Failure::Missing(Missing::CrossHeadCycleRefusal))?;
    assert_eq!(
        cross_errors
            .iter()
            .filter_map(|error| match error {
                IfcError::Cycle { head } => Some(&***head),
                IfcError::Decode { .. }
                | IfcError::Request { .. }
                | IfcError::Read { .. }
                | IfcError::Url { .. }
                | IfcError::Refused { .. }
                | IfcError::Missing { .. }
                | IfcError::Attribute { .. }
                | IfcError::Invalid { .. }
                | IfcError::Name { .. }
                | IfcError::Epsg { .. }
                | IfcError::Vertices { .. }
                | IfcError::Conflict { .. }
                | IfcError::Mesh { .. }
                | IfcError::Cloud { .. } => None,
            })
            .collect::<BTreeSet<_>>(),
        BTreeSet::from(["A", "B"]),
    );

    let mut self_loop = Node::new(path("S")?);
    self_loop.children.insert(name("self")?, Some(path("S")?));
    let got_self = compose(nev![layer("self", IndexMap::new(), vec![self_loop])]);
    assert_matches!(got_self, Err(errors) if matches!(errors.first(), IfcError::Cycle { .. }));
    Ok(())
}

#[test]
fn acyclic_intra_head_reference_composes_without_false_cycle() -> Result<(), Failure> {
    let schemas = IndexMap::from([("tag".into(), schema(DataType::String))]);
    let mut left = Node::new(path("A")?);
    left.children.insert(name("y")?, Some(path("Y")?));
    left.children.insert(name("x")?, Some(path("X")?));
    let mut ay = Node::new(path("A/y")?);
    ay.attributes.insert("tag".into(), Some(json!("from-y")));
    let mut ax = Node::new(path("A/x")?);
    ax.inherits.insert(name("base")?, Some(path("A/y")?));
    let model = compose(nev![layer("intra", schemas, vec![left, ay, ax])])?;
    let got_ax = model.get(&path("A/x")?)?;
    assert_eq!(got_ax.attributes.get("tag").map(|value| &**value), Some(&Value::String("from-y".into())));
    Ok(())
}

#[test]
fn intra_head_sibling_cycle_is_refused_even_though_head_graph_is_acyclic() -> Result<(), Failure> {
    let mut left = Node::new(path("A")?);
    left.children.extend([(name("x")?, Some(path("X")?)), (name("y")?, Some(path("Y")?))]);
    let mut first = Node::new(path("A/x")?);
    first.inherits.insert(name("source")?, Some(path("A/y")?));
    let mut second = Node::new(path("A/y")?);
    second.inherits.insert(name("source")?, Some(path("A/x")?));
    let got = compose(nev![layer("cycle", IndexMap::new(), vec![left, first, second])]);
    assert_matches!(got, Err(errors) if matches!(errors.first(), IfcError::Cycle { head } if &***head == "A") && errors.len().get() == 1);
    Ok(())
}

#[test]
fn occurrences_returns_empty_for_nonexistent_path_and_all_paths_for_shared_node() -> Result<(), Failure> {
    let mut root = Node::new(path("Root")?);
    root.children.insert(name("left")?, Some(path("Shared")?));
    root.children.insert(name("right")?, Some(path("Shared")?));
    let shared = Node::new(path("Shared")?);
    let model = composed(layer("occ", IndexMap::new(), vec![root, shared]))?;
    assert_eq!(model.occurrences(&path("Shared")?).into_iter().collect::<BTreeSet<_>>(), BTreeSet::from([path("Root/left")?, path("Root/right")?]));
    assert_eq!(model.occurrences(&path("Root")?), vec![path("Root")?]);
    assert_eq!(model.occurrences(&path("DoesNotExist")?), Vec::<rasm_ifc::Path>::new());
    Ok(())
}

/// Compares deep chains through `assert!`, as `assert_eq!` formats a deep graph recursively on failure
#[test]
fn compose_partial_collects_missing_targets_and_deep_chain_eq_and_drop_are_iterative() -> Result<(), Failure> {
    let mut broken = Node::new(path("P")?);
    broken.children.insert(name("bad")?, Some(path("Missing/sub")?));
    let (_, failures) = compose_partial(nev![layer("part", IndexMap::new(), vec![broken])]);
    assert_matches!(failures.first(), Some(IfcError::Missing { .. }));

    let depth = 10_000_usize;
    let nodes = (0..depth)
        .map(|index| {
            let mut node = Node::new(path(&format!("N{index}"))?);
            node.children.extend((index + 1 < depth).then_some(index + 1).map(|next| Ok::<_, Failure>((name("next")?, Some(path(&format!("N{next}"))?)))).transpose()?);
            Ok::<_, Failure>(node)
        })
        .collect::<Result<Vec<_>, _>>()?;
    let m1 = composed(layer("deep1", IndexMap::new(), nodes.clone()))?;
    let m2 = composed(layer("deep2", IndexMap::new(), nodes))?;
    let root = m1.head("N0").ok_or(Failure::Missing(Missing::ChainRoot))?;
    let other = m2.head("N0").ok_or(Failure::Missing(Missing::IndependentlyComposedChainRoot))?;
    assert!(root == other, "independent composed chains differ");
    let tail = path(&format!("N{}", depth - 1))?;
    assert_eq!(m1.ancestors(&tail).count(), depth - 1);
    drop(m1);
    drop(m2);
    Ok(())
}
