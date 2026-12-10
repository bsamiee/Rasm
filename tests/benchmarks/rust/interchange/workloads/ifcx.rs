use core::error::Error as _;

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

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Schedule {
    count: u32,
    depth: u32,
    storeys: u32,
    title: &'static str,
}

impl Schedule {
    fn new(count: u32, regime: Regime) -> Self {
        let (depth, title) = match regime {
            Regime::Compact => (2, TITLE),
            Regime::Complex => (64, ESCAPED),
        };
        Self { count, depth, storeys: count / 100, title }
    }

    fn walls(self) -> u32 { self.count - self.first_wall() }

    fn first_wall(self) -> u32 { self.depth + 1 + self.storeys }

    fn children(self, index: u32) -> impl Iterator<Item = u32> {
        let (range, stride) = match index {
            chain if chain < self.depth => (index + 1..index + 2, 1),
            parent if parent == self.depth => (self.depth + 1..self.first_wall(), 1),
            floor if floor < self.first_wall() => (self.first_wall() + index - (self.depth + 1)..self.count, self.storeys),
            _ => (0..0, 1),
        };
        range.step_by(must(usize::try_from(stride)))
    }

    fn class(self, index: u32) -> &'static str {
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
                        (Class::ID): { "code": self.class(index), "uri": "https://identifier.buildingsmart.org/uri/buildingsmart/ifc/4.3" },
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

    fn expected_guid_digest(self) -> u64 { guid_digest((0..self.count).map(guid)) }

    fn verify_layer(self, layer: &Layer) -> u64 {
        assert_eq!(layer.data.len(), must(usize::try_from(self.count)));
        for node in &layer.data {
            assert_eq!(node.attributes.get(Label::ID).and_then(Option::as_ref).and_then(Value::as_str), Some(self.title));
        }
        let actual = guid_digest(layer.data.iter().map(|node| node.path.to_string()));
        must(assert_digest(self.expected_guid_digest(), actual));
        actual
    }

    fn verify_model(self, label: impl Fn(u32) -> &'static str, model: &Model) -> u64 {
        assert_eq!(model.nodes().count(), must(usize::try_from(self.count)));
        assert_eq!(model.roots().count(), 1);
        for (index, node) in (0..self.count).map(|index| (index, must(model.get(&path(index))))) {
            assert_eq!(must(attribute::<Label>(node)).as_ref().map(|label| label.0.as_ref()), Some(label(index)));
        }
        let actual = guid_digest(model.nodes().map(|node| node.path.to_string()));
        must(assert_digest(self.expected_guid_digest(), actual));
        actual
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn guid(index: u32) -> String { Uuid::from_u128(u128::from(index) + 1).to_string() }

fn path(index: u32) -> Path { must(guid(index).parse()) }

fn guid_digest(paths: impl Iterator<Item = String>) -> u64 {
    let mut paths = paths.collect::<Vec<_>>();
    paths.sort_unstable();
    let mut hash = Xxh3::new();
    for path in paths {
        hash.update(path.as_bytes());
    }
    hash.digest()
}

fn read(bytes: &[u8]) -> Layer { must(rasm_ifc::read(bytes, None).map_err(|error| error.source().map_or_else(|| error.to_string(), ToString::to_string))) }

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
            assert_eq!(*aggregates, must(usize::try_from(schedule.depth + schedule.storeys)));
            assert_eq!(*contains, must(usize::try_from(schedule.walls())));
            assert_eq!(*ancestors, must(usize::try_from(schedule.depth + 2)));
            assert_eq!(*walls, *contains);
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
            let patch = diff(&base, &revised);
            let wire = must(serde_json::to_vec(&patch));
            let patch = read(&wire);
            let changes = patch.data.len();
            (composed(nev![federate(nev![patch, base.clone()])]), changes)
        },
        move |(model, changes)| {
            assert_eq!(*changes, schedule.edits().count());
            schedule.verify_model(|index| if index >= schedule.first_wall() && (index - schedule.first_wall()).is_multiple_of(97) { EDITED } else { schedule.title }, model)
        },
    )
}
