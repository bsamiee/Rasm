use core::iter;
use std::collections::BTreeMap;
use std::rc::Rc;

use itertools::{Itertools as _, iproduct};
use nalgebra::Point3;
use nonempty_collections::{NEVec, nev};
use parry3d_f64::shape::TriMeshFlags;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bcf::Uuid;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_drawing::PositiveLength;
use rasm_ifc::alignment::{Alignment, Evaluation, LinearReference};
use rasm_ifc::composition::compose;
use rasm_ifc::edits::{diff, merge};
use rasm_ifc::geometry::{Instance, Shape, instances};
use rasm_ifc::schemas::{Attribute as _, Name, attribute};
use rasm_ifc::spatial::{Class, Relation, relations};
use rasm_ifc::{Header, IfcError, Layer, Model, Path, read};
use serde::Deserialize as _;
use serde_json::{Map, Value, json};
use strum::VariantArray as _;
use uom::si::f64::Length;
use uom::si::length::meter;

use super::joined;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, PartialEq, Eq)]
enum Part {
    Children,
    Class,
    Name,
}

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Depth {
    Flat,
    Deep,
}

impl Depth {
    const fn schedule(self, count: u32) -> Schedule {
        match self {
            Self::Flat => Schedule::new(count, 2, TITLE),
            Self::Deep => Schedule::new(count, 64, ESCAPED),
        }
    }
}

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Stack {
    Flat,
    Layered,
}

impl Stack {
    const fn layers(self) -> &'static [&'static [Part]] {
        match self {
            Self::Flat => &[&[Part::Children, Part::Class, Part::Name]],
            Self::Layered => &[&[Part::Children], &[Part::Class], &[Part::Name]],
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const NODES: [u32; 2] = [1_000, 100_000];
const MESHES: [u32; 2] = [100, 10_000];
const QUERIES: [u32; 2] = [1_000, 100_000];
const EVERY_PART: &[Part] = &[Part::Children, Part::Class, Part::Name];
const CLASSIFICATION: &str = "https://identifier.buildingsmart.org/uri/buildingsmart/ifc/4.3";
const TITLE: &str = "North facade";
const ESCAPED: &str = "Façade \\ \"north\"\n施工";
const EDITED: &str = "Façade revised – fire-rated";
const LEFT_STRIDE: u32 = 97;
const RIGHT_STRIDE: u32 = 89;
const PITCH: f64 = 3.0;
const ALIGNMENT: &str = "Align";
const TANGENT: f64 = 100.0;
const SPIRAL: f64 = 80.0;
const RADIUS: f64 = 200.0;
const OFFSET: f64 = 2.0;
const NEAR: f64 = 1.0e-6;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Schedule {
    count: u32,
    depth: u32,
    storeys: u32,
    title: &'static str,
}

#[derive(PartialEq)]
struct Row {
    path: String,
    class: String,
    label: String,
    children: BTreeMap<String, String>,
}

impl Schedule {
    // --- [STRUCTURE]

    const fn new(count: u32, depth: u32, title: &'static str) -> Self { Self { count, depth, storeys: count / 100, title } }

    const fn first_wall(self) -> u32 { self.depth + 1 + self.storeys }

    const fn walls(self) -> u32 { self.count - self.first_wall() }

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

    const fn parent(self, index: u32) -> u32 {
        match index {
            chain if chain <= self.depth => chain - 1,
            floor if floor < self.first_wall() => self.depth,
            wall => self.depth + 1 + (wall - self.first_wall()) % self.storeys,
        }
    }

    fn edited(self, stride: u32, skip: u32) -> impl Fn(u32) -> &'static str {
        move |index| match index.checked_sub(self.first_wall() + skip) {
            Some(step) if step.is_multiple_of(stride) => EDITED,
            Some(_) | None => self.title,
        }
    }

    // --- [ENCODING]

    fn data(self, parts: &[Part], label: impl Fn(u32) -> &'static str) -> Vec<Value> {
        (0..self.count)
            .map(|index| {
                let children = parts.contains(&Part::Children).then(|| self.children(index).map(|child| (guid(child), json!(guid(child)))).collect::<Map<_, _>>()).unwrap_or_default();
                let attributes = parts
                    .iter()
                    .filter_map(|part| match part {
                        Part::Children => None,
                        Part::Class => Some((Class::ID.to_owned(), json!({ "code": self.class(index), "uri": CLASSIFICATION }))),
                        Part::Name => Some((Name::ID.to_owned(), json!(label(index)))),
                    })
                    .collect::<Map<_, _>>();
                json!({ "path": guid(index), "children": children, "attributes": attributes })
            })
            .collect()
    }

    fn layer(self, label: impl Fn(u32) -> &'static str) -> Layer {
        must(read(&encoded("schedule", schemas(), self.data(EVERY_PART, label)), None))
    }

    // --- [ORACLES]

    fn row(self, index: u32, label: &str) -> Row { Row { path: guid(index), class: self.class(index).to_owned(), label: label.to_owned(), children: self.children(index).map(|child| (guid(child), guid(child))).collect() } }

    fn matched(self, label: impl Fn(u32) -> &'static str, rows: impl Iterator<Item = Result<Row, Refused>>) -> Result<u64, Refused> {
        let rows = rows.try_collect::<Vec<_>>()?;
        Refused::equal(rows.len(), must(usize::try_from(self.count)), "node count")?;
        iter::zip(0..self.count, &rows).try_for_each(|(index, row)| Refused::unless(*row == self.row(index, label(index)), "identity, classification, label and child mapping"))?;
        Ok(digest(
            rows.iter()
                .flat_map(|row| [row.path.as_str(), row.class.as_str(), row.label.as_str()].into_iter().chain(row.children.iter().flat_map(|(name, child)| [name.as_str(), child.as_str()])))
                .map(str::as_bytes),
        ))
    }

    fn parsed(self, layer: &Layer) -> Result<u64, Refused> {
        self.matched(
            |_| self.title,
            layer.data.iter().map(|node| {
                let class = Class::deserialize(node.attributes.get(Class::ID).and_then(Option::as_ref).or_refuse("parsed classification")?).or_refuse("classification record")?;
                let Name(label) = Name::deserialize(node.attributes.get(Name::ID).and_then(Option::as_ref).or_refuse("parsed label")?).or_refuse("label record")?;
                Refused::unless(class.uri.as_str() == CLASSIFICATION, "classification URI")?;
                let children = node.children.iter().map(|(name, child)| Ok::<_, Refused>((name.to_string(), child.as_ref().or_refuse("parsed child path")?.to_string()))).try_collect::<BTreeMap<_, _>>()?;
                Ok::<_, Refused>(Row { path: node.path.to_string(), class: class.code.into(), label: label.into(), children })
            }),
        )
    }

    fn composed(self, label: impl Fn(u32) -> &'static str, model: &Model) -> Result<u64, Refused> {
        Refused::equal(model.nodes().count(), must(usize::try_from(self.count)), "composed node count")?;
        Refused::unless(model.roots().map(|root| root.path.clone()).eq([path(0)]), "one project root")?;
        Refused::unless(model.ancestors(&path(self.first_wall())).map(|node| node.path.clone()).eq((0..=self.depth + 1).rev().map(path)), "wall ancestors up to the project")?;
        self.matched(
            label,
            (0..self.count).map(|index| {
                let node = model.get(&path(index)).or_refuse("composed node")?;
                let class = attribute::<Class>(node).or_refuse("classification record")?.or_refuse("composed classification")?;
                let Name(label) = attribute::<Name>(node).or_refuse("label record")?.or_refuse("composed label")?;
                Refused::unless(class.uri.as_str() == CLASSIFICATION, "classification URI")?;
                Ok::<_, Refused>(Row {
                    path: node.path.to_string(),
                    class: class.code.into(),
                    label: label.into(),
                    children: node.children.iter().map(|(name, child)| (name.to_string(), child.path.to_string())).collect(),
                })
            }),
        )
    }
}

struct Encoded {
    bytes: Vec<u8>,
    schedule: Schedule,
}

impl Encoded {
    fn new(depth: Depth, count: u32) -> Self {
        let schedule = depth.schedule(count);
        Self { bytes: encoded("schedule", schemas(), schedule.data(EVERY_PART, |_| schedule.title)), schedule }
    }

    fn read(&self) -> Result<Layer, IfcError> { read(&self.bytes, None) }

    fn check(&self, found: &Result<Layer, IfcError>) -> Result<u64, Refused> { self.schedule.parsed(found.as_ref().or_refuse("IFCX read")?) }
}

#[derive(Clone)]
struct Federated {
    layers: Option<NEVec<Layer>>,
    schedule: Schedule,
}

impl Federated {
    fn new(stack: Stack, count: u32) -> Self {
        let schedule = Schedule::new(count, 2, TITLE);
        let layers = stack.layers().iter().zip(0_u8..).map(|(parts, index)| must(read(&encoded(&format!("layer-{index}"), schemas(), schedule.data(parts, |_| TITLE)), None))).collect_vec();
        Self { layers: Some(must(NEVec::try_from_vec(layers).ok_or("one layer at least"))), schedule }
    }

    fn compose(&mut self) -> Option<Result<Model, NEVec<IfcError>>> { self.layers.take().map(compose) }

    fn check(&self, found: &Option<Result<Model, NEVec<IfcError>>>) -> Result<u64, Refused> {
        self.schedule.composed(|_| TITLE, found.as_ref().or_refuse("staged layers")?.as_ref().map_err(joined).or_refuse("IFCX composition")?)
    }
}

struct Spatial {
    model: Model,
    schedule: Schedule,
}

impl Spatial {
    fn new(count: u32) -> Self {
        let schedule = Schedule::new(count, 2, TITLE);
        Self { model: must(compose(nev![schedule.layer(|_| TITLE)]).map_err(joined)), schedule }
    }

    fn relations(&self) -> Result<[usize; 3], NEVec<IfcError>> {
        relations(&self.model).map(|graph| {
            graph.all_edges().fold([0; 3], |[aggregates, contains, edges], (_, _, kinds)| {
                [aggregates + usize::from(kinds.contains(&Relation::Aggregates)), contains + usize::from(kinds.contains(&Relation::Contains)), edges + 1]
            })
        })
    }

    fn check(&self, found: &Result<[usize; 3], NEVec<IfcError>>) -> Result<u64, Refused> {
        let counts = *found.as_ref().map_err(joined).or_refuse("spatial relations")?;
        let schedule = self.schedule;
        Refused::unless(
            counts == [schedule.depth + schedule.storeys, schedule.walls(), schedule.count - 1].map(|count| must(usize::try_from(count))),
            "aggregation edges, wall containment edges and one relation per non-root node",
        )?;
        let graph = relations(&self.model).map_err(joined).or_refuse("spatial relations")?;
        (1..schedule.count).try_for_each(|index| {
            let parent = &self.model.get(&path(schedule.parent(index))).or_refuse("parent node")?.path;
            let child = &self.model.get(&path(index)).or_refuse("child node")?.path;
            let expected = if index < schedule.first_wall() { Relation::Aggregates } else { Relation::Contains };
            let kinds = graph.edge_weight(parent, child).or_refuse("relation from parent to child")?;
            Refused::unless(kinds.len().get() == 1 && kinds.contains(&expected), "containment tree of the fixture")
        })?;
        Ok(digest(counts.map(usize::to_le_bytes)))
    }
}

#[derive(Clone)]
struct Edited {
    header: Option<Header>,
    base: Rc<Layer>,
    left: Rc<Layer>,
    right: Rc<Layer>,
    schedule: Schedule,
}

impl Edited {
    fn new(count: u32) -> Self {
        let schedule = Schedule::new(count, 2, TITLE);
        let base = schedule.layer(|_| TITLE);
        Self {
            header: Some(base.header.clone()),
            left: Rc::new(schedule.layer(schedule.edited(LEFT_STRIDE, 0))),
            right: Rc::new(schedule.layer(schedule.edited(RIGHT_STRIDE, 1))),
            base: Rc::new(base),
            schedule,
        }
    }

    fn diff(&self) -> Layer { diff(&self.base, &self.left) }

    fn merge(&mut self) -> Option<Result<Layer, NEVec<IfcError>>> { self.header.take().map(|header| merge(header, &self.base, &self.left, &self.right)) }

    fn edits(&self, sides: &[(u32, u32)]) -> Vec<String> {
        (self.schedule.first_wall()..self.schedule.count).filter(|&index| sides.iter().any(|&(stride, skip)| self.schedule.edited(stride, skip)(index) == EDITED)).map(guid).collect()
    }

    fn patched(&self, patch: &Layer, sides: &[(u32, u32)]) -> Result<u64, Refused> {
        let paths = patch.data.iter().map(|node| node.path.to_string()).sorted().collect_vec();
        Refused::unless(paths == self.edits(sides).into_iter().sorted().collect_vec(), "patch size equals edited nodes")?;
        patch.data.iter().try_for_each(|node| {
            let label = node.attributes.get(Name::ID).and_then(Option::as_ref).or_refuse("edited label")?;
            Refused::unless(*label == json!(EDITED), "edited label restated")
        })?;
        Ok(digest(paths.iter().map(String::as_bytes)))
    }

    fn diffed(&self, found: &Layer) -> Result<u64, Refused> { self.patched(found, &[(LEFT_STRIDE, 0)]) }

    fn merged(&self, found: &Option<Result<Layer, NEVec<IfcError>>>) -> Result<u64, Refused> {
        let merged = found.as_ref().or_refuse("staged header")?.as_ref().map_err(joined).or_refuse("three-way merge")?;
        Refused::equal(merged.data.len(), must(usize::try_from(self.schedule.count)), "merged node count")?;
        self.patched(&diff(&self.base, merged), &[(LEFT_STRIDE, 0), (RIGHT_STRIDE, 1)])
    }
}

struct Placed {
    model: Model,
    meshes: u32,
}

impl Placed {
    fn new(meshes: u32) -> Self {
        const MESH: &str = "usd::usdgeom::mesh";
        const XFORM: &str = "usd::xformop";
        let corners = (0..8_u8).map(|corner| [corner & 1, (corner >> 1) & 1, (corner >> 2) & 1].map(f64::from)).collect_vec();
        let faces = [[0, 1, 3, 0, 3, 2], [4, 6, 7, 4, 7, 5], [0, 4, 5, 0, 5, 1], [2, 3, 7, 2, 7, 6], [0, 2, 6, 0, 6, 4], [1, 5, 7, 1, 7, 3]].concat();
        let data = iter::once(json!({ "path": guid(0), "children": (1..=meshes).map(|index| (guid(index), json!(guid(index)))).collect::<Map<_, _>>() }))
            .chain((1..=meshes).map(|index| {
                json!({
                    "path": guid(index),
                    "attributes": {
                        (MESH): { "points": corners, "faceVertexIndices": faces },
                        (XFORM): { "transform": [[1.0, 0.0, 0.0, 0.0], [0.0, 1.0, 0.0, 0.0], [0.0, 0.0, 1.0, 0.0], [PITCH * f64::from(index - 1), 0.0, 0.0, 1.0]] },
                    }
                })
            }))
            .collect();
        let schemas = json!({ (MESH): { "value": { "dataType": "Object" } }, (XFORM): { "value": { "dataType": "Object" } } });
        Self { model: must(compose(nev![must(read(&encoded("meshes", schemas, data), None))]).map_err(joined)), meshes }
    }

    fn instances(&self) -> Result<Vec<Instance>, NEVec<IfcError>> { instances(&self.model, None, TriMeshFlags::empty()) }

    fn check(&self, found: &Result<Vec<Instance>, NEVec<IfcError>>) -> Result<u64, Refused> {
        let found = found.as_ref().map_err(joined).or_refuse("mesh instances")?;
        let placed = found
            .iter()
            .map(|instance| {
                let mesh = match &instance.shape {
                    Shape::Mesh(mesh) => Some(mesh),
                    _ => None,
                }
                .or_refuse("mesh shape")?;
                let points = mesh.vertices().iter().map(|vertex| instance.placement.world * Point3::from(vertex.to_array())).collect_vec();
                let bound = |pick: fn(f64, f64) -> f64| [0, 1, 2].map(|axis| points.iter().map(|point| point[axis]).reduce(pick).unwrap_or(f64::NAN));
                Ok::<_, Refused>((bound(f64::min), bound(f64::max)))
            })
            .try_collect::<Vec<_>>()?
            .into_iter()
            .sorted_by(|(left, _), (right, _)| left[0].total_cmp(&right[0]))
            .collect_vec();
        Refused::equal(placed.len(), must(usize::try_from(self.meshes)), "one instance per mesh node")?;
        iter::zip(0..self.meshes, &placed).try_for_each(|(index, (low, high))| {
            let start = PITCH * f64::from(index);
            Refused::unless(iter::zip(low, [start, 0.0, 0.0]).chain(iter::zip(high, [start + 1.0, 1.0, 1.0])).all(|(found, expected)| (found - expected).abs() < NEAR), "placed unit box bounds")
        })?;
        Ok(digest(placed.iter().flat_map(|(low, high)| low.iter().chain(high)).map(|value| (value * 1.0e6).round().to_le_bytes())))
    }
}

struct Aligned {
    alignment: Alignment,
    queries: Vec<Point3<f64>>,
    references: Vec<[f64; 2]>,
    chord: PositiveLength,
}

impl Aligned {
    fn new(queries: u32) -> Self {
        const HORIZONTAL: &str = "bsi::ifc::alignmenthorizontalsegment";
        const LAYOUT: &str = "bsi::ifc::alignment";
        let segment = |start: f64, end_radius: f64, length: f64, kind: &str| {
            json!({ "StartPoint": [start, 0.0], "StartDirection": 0.0, "StartRadiusOfCurvature": 0.0, "EndRadiusOfCurvature": end_radius, "SegmentLength": length, "GeometryType": kind })
        };
        let data = vec![
            json!({ "path": ALIGNMENT, "children": { "H": "H" } }),
            json!({ "path": "H", "attributes": { (LAYOUT): { "segments": [{ "ref": "H_0" }, { "ref": "H_1" }] } } }),
            json!({ "path": "H_0", "attributes": { (HORIZONTAL): segment(0.0, 0.0, TANGENT, "LINE") } }),
            json!({ "path": "H_1", "attributes": { (HORIZONTAL): segment(TANGENT, RADIUS, SPIRAL, "CLOTHOID") } }),
        ];
        let schemas = json!({ (LAYOUT): { "value": { "dataType": "Object" } }, (HORIZONTAL): { "value": { "dataType": "Object" } } });
        let model = must(compose(nev![must(read(&encoded("alignment", schemas, data), None))]).map_err(joined));
        let (alignment, refused) = must(Alignment::new(&model, &must(ALIGNMENT.parse::<Path>()), &Evaluation { .. }).map_err(joined));
        let alignment = must(refused.is_empty().then_some(alignment).ok_or("alignment without refused segments"));
        let mut rng = ChaCha8Rng::seed_from_u64(u64::from(queries));
        let span = TANGENT + SPIRAL;
        let references = (0..queries).map(|_| [rng.random_range(0.05 * span..0.95 * span), rng.random_range(-OFFSET..OFFSET)]).collect_vec();
        let points = references
            .iter()
            .map(|&[station, lateral]| {
                let reference = LinearReference {
                    station: Length::new::<meter>(station),
                    offset_lateral: Length::new::<meter>(lateral),
                    offset_vertical: Length::new::<meter>(0.0),
                    cartesian_point: [0.0; 3],
                };
                Point3::from(must(alignment.placement(&reference).ok_or("placement on the alignment")).translation.vector)
            })
            .collect();
        Self { alignment, queries: points, references, chord: must(PositiveLength::try_new(Length::new::<meter>(0.01))) }
    }

    fn project(&self) -> Option<Vec<LinearReference>> { self.queries.iter().map(|&point| self.alignment.projection(point, self.chord)).collect() }

    fn check(&self, found: &Option<Vec<LinearReference>>) -> Result<u64, Refused> {
        let found = found.as_ref().or_refuse("projection of every query onto the alignment")?;
        Refused::equal(found.len(), self.references.len(), "one reference per query")?;
        let stations = iter::zip(found, &self.references)
            .map(|(reference, &[station, lateral])| {
                let projected = reference.station.get::<meter>();
                Refused::near(projected, station, NEAR, "projected station returns itself")?;
                Refused::near(reference.offset_lateral.get::<meter>(), lateral, NEAR, "projected lateral offset")?;
                Refused::near(reference.offset_vertical.get::<meter>(), 0.0, NEAR, "projected vertical offset").map(|()| projected)
            })
            .try_collect::<Vec<_>>()?;
        Ok(digest(stations.into_iter().map(|station| (station * 1.0e6).round().to_le_bytes())))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let reads = iproduct!(Depth::VARIANTS, NODES).map(|(&depth, nodes)| {
        Case::new(Id::new("ifcx-read", depth.into(), Size::new(u64::from(nodes), "nodes")), Throughput::Elements(u64::from(nodes)), move || Encoded::new(depth, nodes), Encoded::read, Encoded::check)
    });
    let compositions = iproduct!(Stack::VARIANTS, NODES).map(|(&stack, nodes)| {
        Case::mutating(
            Id::new("ifcx-compose", stack.into(), Size::new(u64::from(nodes), "nodes")),
            Throughput::Elements(u64::from(nodes)),
            move || Federated::new(stack, nodes),
            Federated::compose,
            Federated::check,
        )
    });
    let relations = NODES.into_iter().map(|nodes| {
        Case::new(Id::new("ifcx-relations", "building", Size::new(u64::from(nodes), "nodes")), Throughput::Elements(u64::from(nodes)), move || Spatial::new(nodes), Spatial::relations, Spatial::check)
    });
    let diffs = NODES.into_iter().map(|nodes| {
        Case::new(Id::new("ifcx-diff", "edited-subset", Size::new(u64::from(nodes), "nodes")), Throughput::Elements(u64::from(nodes)), move || Edited::new(nodes), Edited::diff, Edited::diffed)
    });
    let merges = NODES.into_iter().map(|nodes| {
        Case::mutating(Id::new("ifcx-merge", "edited-subset", Size::new(u64::from(nodes), "nodes")), Throughput::Elements(u64::from(nodes)), move || Edited::new(nodes), Edited::merge, Edited::merged)
    });
    let placements = MESHES.into_iter().map(|meshes| {
        Case::new(Id::new("ifcx-instances", "meshes", Size::new(u64::from(meshes), "meshes")), Throughput::Elements(u64::from(meshes)), move || Placed::new(meshes), Placed::instances, Placed::check)
    });
    let projections = QUERIES.into_iter().map(|queries| {
        Case::new(
            Id::new("alignment-project", "clothoid", Size::new(u64::from(queries), "queries")),
            Throughput::Elements(u64::from(queries)),
            move || Aligned::new(queries),
            Aligned::project,
            Aligned::check,
        )
    });
    reads.chain(compositions).chain(relations).chain(diffs).chain(merges).chain(placements).chain(projections)
}

fn guid(index: u32) -> String { Uuid::from_u128(u128::from(index) + 1).to_string() }

fn path(index: u32) -> Path { must(guid(index).parse()) }

fn schemas() -> Value { json!({ (Class::ID): { "value": { "dataType": "Object" } }, (Name::ID): { "value": { "dataType": "String" } } }) }

fn encoded(id: &str, schemas: Value, data: Vec<Value>) -> Vec<u8> {
    must(serde_json::to_string(&json!({
        "header": { "id": id, "ifcxVersion": "ifcx_alpha", "dataVersion": "1", "author": "Rasm", "timestamp": "2026-01-01T00:00:00Z" },
        "imports": [],
        "schemas": schemas,
        "data": data,
    })))
    .replace("施工", "\\u65bd\\u5de5")
    .into_bytes()
}
