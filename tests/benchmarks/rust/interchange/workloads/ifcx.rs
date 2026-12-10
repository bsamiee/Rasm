use core::error::Error as _;
use core::hint::black_box;
use std::collections::BTreeMap;

use nonempty_collections::nev;
use rasm_bcf::Uuid;
use rasm_bench::{Xxh3, assert_digest, must};
use rasm_ifc::composition::{compose, federate};
use rasm_ifc::edits::diff;
use rasm_ifc::schemas::{Attribute as _, Name as Label, attribute};
use rasm_ifc::spatial::{Class, Relation, classified, relations};
use rasm_ifc::{Layer, Model, Path};
use serde_json::{Value, json};

use super::{Prepared, Regime, must_many, prepared};

// --- [CONSTANTS] -----------------------------------------------------------------------

const TITLE: &str = "North facade";
const ESCAPED: &str = "Façade \\ \"north\"\n施工";
const EDITED: &str = "Façade revised – fire-rated";
const CLASSIFICATION: &str = "https://identifier.buildingsmart.org/uri/buildingsmart/ifc/4.3";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Schedule {
    count: u32,
    depth: u32,
    storeys: u32,
    title: &'static str,
}

impl Schedule {
    const fn new(count: u32, regime: Regime) -> Self {
        let (depth, title) = match regime {
            Regime::Compact => (2, TITLE),
            Regime::Complex => (64, ESCAPED),
        };
        Self { count, depth, storeys: count / 100, title }
    }

    const fn walls(self) -> u32 { self.count - self.first_wall() }

    const fn first_wall(self) -> u32 { self.depth + 1 + self.storeys }

    fn children(self, index: u32) -> impl Iterator<Item = u32> {
        let (range, stride) = match index {
            chain if chain < self.depth => (index + 1..index + 2, 1),
            parent if parent == self.depth => (self.depth + 1..self.first_wall(), 1),
            floor if floor < self.first_wall() => (self.first_wall() + index - (self.depth + 1)..self.count, self.storeys),
            _ => (0..0, 1),
        };
        range.step_by(must(usize::try_from(stride)))
    }

    const fn class(self, index: u32) -> &'static str {
        match index {
            0 => "IfcProject",
            1 => "IfcSite",
            group if group < self.depth => "IfcFacilityPartCommon",
            building if building == self.depth => "IfcBuilding",
            floor if floor < self.first_wall() => "IfcBuildingStorey",
            _ => "IfcWall",
        }
    }

    fn edits(self) -> impl Iterator<Item = u32> { (self.first_wall()..self.count).step_by(97) }

    fn fixture(self) -> Vec<u8> {
        let nodes = (0..self.count)
            .map(|index| {
                json!({
                    "path": guid(index),
                    "children": self.children(index).map(|child| (guid(child), json!(guid(child)))).collect::<serde_json::Map<_, _>>(),
                    "attributes": {
                        (Class::ID): { "code": self.class(index), "uri": CLASSIFICATION },
                        (Label::ID): self.title,
                    }
                })
            })
            .collect::<Vec<_>>();
        must(serde_json::to_string(&json!({
            "header": { "id": "benchmark", "ifcxVersion": "ifcx_alpha", "dataVersion": "1", "author": "Rasm", "timestamp": "2026-01-01T00:00:00Z" },
            "imports": [],
            "schemas": {
                (Class::ID): { "value": { "dataType": "Object" } },
                (Label::ID): { "value": { "dataType": "String" } },
            },
            "data": nodes,
        })))
        .replace("施工", "\\u65bd\\u5de5")
        .into_bytes()
    }

    fn verify(self, label: impl Fn(u32) -> &'static str, rows: impl Iterator<Item = (String, String, String, BTreeMap<String, String>)>) -> u64 {
        let (mut expected, mut actual) = (Xxh3::new(), Xxh3::new());
        for (index, row) in (0..self.count).zip(rows) {
            let want = (guid(index), self.class(index).to_owned(), label(index).to_owned(), self.children(index).map(|child| (guid(child), guid(child))).collect::<BTreeMap<_, _>>());
            assert_eq!(row, want, "IFCX node {index}: identity, classification, label, and child mapping");
            expected.update(&must(serde_json::to_vec(&want)));
            actual.update(&must(serde_json::to_vec(&row)));
        }
        let digest = actual.digest();
        must(assert_digest(expected.digest(), digest));
        digest
    }

    fn verify_layer(self, layer: &Layer) -> u64 {
        assert_eq!(layer.data.len(), must(usize::try_from(self.count)), "IFCX parsed node count");
        self.verify(
            |_| self.title,
            layer.data.iter().map(|node| {
                let classification = must(node.attributes.get(Class::ID).and_then(Option::as_ref).ok_or("parsed IFC classification"));
                assert_eq!(classification.get("uri").and_then(Value::as_str), Some(CLASSIFICATION), "parsed classification URI");
                let class = must(classification.get("code").and_then(Value::as_str).ok_or("parsed IFC class"));
                let label = must(node.attributes.get(Label::ID).and_then(Option::as_ref).and_then(Value::as_str).ok_or("parsed IFC label"));
                (
                    node.path.to_string(),
                    class.to_owned(),
                    label.to_owned(),
                    node.children.iter().map(|(name, child)| (name.to_string(), must(child.as_ref().ok_or("parsed child path")).to_string())).collect(),
                )
            }),
        )
    }

    fn verify_model(self, label: impl Fn(u32) -> &'static str, model: &Model) -> u64 {
        assert_eq!(model.nodes().count(), must(usize::try_from(self.count)), "composed node count");
        assert_eq!(model.roots().map(|root| root.path.to_string()).collect::<Vec<_>>(), [guid(0)], "one composed project root");
        self.verify(
            label,
            (0..self.count).map(|index| {
                let node = must(model.get(&path(index)));
                let class = must(must(attribute::<Class>(node)).ok_or("composed IFC class"));
                assert_eq!(class.uri.as_str(), CLASSIFICATION, "composed classification URI");
                let label_value = must(must(attribute::<Label>(node)).ok_or("composed IFC label"));
                (node.path.to_string(), class.code.to_string(), label_value.0.to_string(), node.children.iter().map(|(name, child)| (name.to_string(), child.path.to_string())).collect())
            }),
        )
    }

    const fn parent(self, index: u32) -> u32 {
        match index {
            chain if chain <= self.depth => chain - 1,
            floor if floor < self.first_wall() => self.depth,
            wall => self.depth + 1 + (wall - self.first_wall()) % self.storeys,
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn guid(index: u32) -> String { Uuid::from_u128(u128::from(index) + 1).to_string() }

fn path(index: u32) -> Path { must(guid(index).parse()) }

fn read(bytes: &[u8]) -> Layer { must(rasm_ifc::read(black_box(bytes), None).map_err(|error| error.source().map_or_else(|| error.to_string(), ToString::to_string))) }

fn composed(layers: nonempty_collections::NEVec<Layer>) -> Model { must_many(compose(layers)) }

pub(super) fn parse(count: u32, regime: Regime) -> Prepared {
    let schedule = Schedule::new(count, regime);
    let bytes = schedule.fixture();
    prepared(move || read(&bytes), move |layer| schedule.verify_layer(layer))
}

pub(super) fn spatial(count: u32, regime: Regime) -> Prepared {
    let schedule = Schedule::new(count, regime);
    let bytes = schedule.fixture();
    let leaf = path(schedule.first_wall());
    prepared(
        move || {
            let model = composed(nev![read(&bytes)]);
            let graph = must_many(relations(&model));
            let aggregates = graph.all_edges().filter(|(_, _, relation)| relation.contains(&Relation::Aggregates)).count();
            let contains = graph.all_edges().filter(|(_, _, relation)| relation.contains(&Relation::Contains)).count();
            let ancestors = model.ancestors(&leaf).count();
            let walls = must_many(classified(&model, "IfcWall")).len();
            (model, aggregates, contains, ancestors, walls)
        },
        move |(model, aggregates, contains, ancestors, walls)| {
            assert_eq!(*aggregates, must(usize::try_from(schedule.depth + schedule.storeys)), "spatial aggregation edge count");
            assert_eq!(*contains, must(usize::try_from(schedule.walls())), "wall containment edge count");
            let expected_ancestors = (1..=schedule.depth + 2).map(|step| path(schedule.depth + 2 - step)).collect::<Vec<_>>();
            assert_eq!(*ancestors, expected_ancestors.len(), "wall inverse ancestry depth");
            assert_eq!(
                model.ancestors(&path(schedule.first_wall())).map(|node| &node.path).collect::<Vec<_>>(),
                expected_ancestors.iter().collect::<Vec<_>>(),
                "wall inverse ancestry path from first wall to project"
            );
            assert_eq!(*walls, *contains, "all wall nodes are contained");
            let mut observed_walls = must_many(classified(model, "IfcWall")).into_iter().map(|node| &node.path).collect::<Vec<_>>();
            observed_walls.sort_unstable();
            let expected_walls = (schedule.first_wall()..schedule.count).map(path).collect::<Vec<_>>();
            assert_eq!(observed_walls, expected_walls.iter().collect::<Vec<_>>(), "exact classified wall identities");
            let graph = must_many(relations(model));
            assert_eq!(graph.edge_count(), must(usize::try_from(schedule.count - 1)), "one relation per non-root node");
            for index in 1..schedule.count {
                let (parent, child) = (&must(model.get(&path(schedule.parent(index)))).path, &must(model.get(&path(index))).path);
                let expected = if index < schedule.first_wall() { Relation::Aggregates } else { Relation::Contains };
                let edge = must(graph.edge_weight(parent, child).ok_or("parent to child relation"));
                assert_eq!(edge.len().get(), 1, "one relation from {parent} to {child}");
                assert!(edge.contains(&expected), "wrong relation from {parent} to {child}");
            }
            schedule.verify_model(|_| schedule.title, model)
        },
    )
}

pub(super) fn edit(count: u32, regime: Regime) -> Prepared {
    let schedule = Schedule::new(count, regime);
    let base = read(&schedule.fixture());
    let mut revised = base.clone();
    for index in schedule.edits() {
        revised.data[must(usize::try_from(index))].attributes.insert(Label::ID.into(), Some(json!(EDITED)));
    }
    prepared(
        move || {
            let patch = diff(black_box(&base), black_box(&revised));
            let wire = must(serde_json::to_vec(&patch));
            let decoded = read(&wire);
            let changes = decoded.data.len();
            (composed(nev![federate(nev![decoded, base.clone()])]), changes)
        },
        move |(model, changes)| {
            assert_eq!(*changes, schedule.edits().count(), "patch changes only edited wall nodes");
            schedule.verify_model(|index| if index >= schedule.first_wall() && (index - schedule.first_wall()).is_multiple_of(97) { EDITED } else { schedule.title }, model)
        },
    )
}
