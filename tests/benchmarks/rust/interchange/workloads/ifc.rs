use core::iter;
use std::collections::BTreeMap;

use criterion::Throughput;
use itertools::{Itertools as _, iproduct};
use nalgebra::Point3;
use nonempty_collections::{NEVec, nev};
use parry3d_f64::shape::TriMeshFlags;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bcf::Uuid;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_drawing::PositiveLength;
use rasm_ifc::alignment::{Alignment, Evaluation, LinearReference};
use rasm_ifc::composition::compose;
use rasm_ifc::edits::{diff, merge};
use rasm_ifc::geometry::{Shape, instances};
use rasm_ifc::schemas::{Attribute as _, Name, attribute};
use rasm_ifc::spatial::{Class, Relation, relations};
use rasm_ifc::{Layer, Model, Path, read};
use serde_json::{Map, Value, json};
use strum::VariantArray as _;
use uom::si::f64::Length;
use uom::si::length::meter;

// --- [TYPES] ---------------------------------------------------------------------------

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
            Self::Deep => Schedule::new(count, 64, "Façade \\ \"north\"\n施工"),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const NODES: [u32; 2] = [1_000, 100_000];
const EVERY_PART: [Part; 3] = [Part::Children, Part::Class, Part::Name];
const CLASSIFICATION: &str = "https://identifier.buildingsmart.org/uri/buildingsmart/ifc/4.3";
const TITLE: &str = "North facade";
const EDITED: &str = "Façade revised – fire-rated";
const LEFT_STRIDE: u32 = 97;
const RIGHT_STRIDE: u32 = 89;
const PITCH: f64 = 3.0;
const ALIGNMENT: &str = "Align";
const TANGENT: f64 = 100.0;
const SPIRAL: f64 = 80.0;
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
                let children = parts
                    .iter()
                    .find_map(|part| match part {
                        Part::Children => Some(self.children(index).map(|child| (guid(child), json!(guid(child)))).collect::<Map<_, _>>()),
                        Part::Class | Part::Name => None,
                    })
                    .unwrap_or_default();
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

    fn layer(self, label: impl Fn(u32) -> &'static str) -> Layer { must(read(&encoded("schedule", &schemas(), &self.data(&EVERY_PART, label)), None)) }

    // --- [ORACLES]

    fn matched(self, label: impl Fn(u32) -> &'static str, rows: impl Iterator<Item = Result<Row, Refused>>) -> Result<u64, Refused> {
        let rows = rows.collect::<Result<Vec<_>, _>>()?;
        Refused::equal(rows.len(), must(usize::try_from(self.count)), "node count")?;
        iter::zip(0..self.count, &rows).try_for_each(|(index, row)| {
            let expected =
                Row { path: guid(index), class: self.class(index).to_owned(), label: label(index).to_owned(), children: self.children(index).map(|child| (guid(child), guid(child))).collect() };
            Refused::unless(*row == expected, "identity, classification, label and child mapping")
        })?;
        Ok(digest(
            rows.iter()
                .flat_map(|row| iter::chain([row.path.as_str(), row.class.as_str(), row.label.as_str()], row.children.iter().flat_map(|(name, child)| [name.as_str(), child.as_str()])))
                .map(str::as_bytes),
        ))
    }
}

struct Encoded {
    bytes: Vec<u8>,
    schedule: Schedule,
}

struct Federated {
    layers: NEVec<Layer>,
    schedule: Schedule,
}

struct Spatial {
    model: Model,
    schedule: Schedule,
}

struct Edited {
    base: Layer,
    left: Layer,
    right: Layer,
    schedule: Schedule,
}

impl Edited {
    fn new(count: u32) -> Self {
        let schedule = Schedule::new(count, 2, TITLE);
        Self { base: schedule.layer(|_| TITLE), left: schedule.layer(schedule.edited(LEFT_STRIDE, 0)), right: schedule.layer(schedule.edited(RIGHT_STRIDE, 1)), schedule }
    }

    fn patched(&self, patch: &Layer, sides: &[(u32, u32)]) -> Result<u64, Refused> {
        let paths = patch.data.iter().map(|node| node.path.to_string()).sorted().collect_vec();
        let expected = (self.schedule.first_wall()..self.schedule.count).filter(|&index| sides.iter().any(|&(stride, skip)| self.schedule.edited(stride, skip)(index) == EDITED)).map(guid).sorted();
        Refused::unless(paths.as_slice() == expected.as_slice(), "patch size equals edited nodes")?;
        patch.data.iter().try_for_each(|node| {
            let label = node.attributes.get(Name::ID).and_then(Option::as_ref).or_refuse("edited label")?;
            Refused::unless(*label == json!(EDITED), "edited label restated")
        })?;
        Ok(digest(paths.iter().map(String::as_bytes)))
    }
}

struct Placed {
    model: Model,
    meshes: u32,
}

struct Aligned {
    alignment: Alignment,
    queries: Vec<Point3<f64>>,
    references: Vec<[f64; 2]>,
    chord: PositiveLength,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let reads = iproduct!(Depth::VARIANTS, NODES).map(|(&depth, nodes)| {
        Case::new(
            Id::new("ifcx-read", depth.into(), Size::new(u64::from(nodes), "nodes")),
            Throughput::Elements(u64::from(nodes)),
            move || {
                let schedule = depth.schedule(nodes);
                Encoded { bytes: encoded("schedule", &schemas(), &schedule.data(&EVERY_PART, |_| schedule.title)), schedule }
            },
            |input| read(&input.bytes, None),
            |input, found| {
                let layer = found.as_ref().or_refuse("IFCX read")?;
                input.schedule.matched(
                    |_| input.schedule.title,
                    layer.data.iter().map(|node| {
                        let class = node.attributes.get(Class::ID).and_then(Option::as_ref).or_refuse("parsed classification")?;
                        let class: Class = serde_path_to_error::deserialize(class).or_refuse("classification record")?;
                        let label = node.attributes.get(Name::ID).and_then(Option::as_ref).or_refuse("parsed label")?;
                        let Name(named) = serde_path_to_error::deserialize(label).or_refuse("label record")?;
                        Refused::unless(class.uri.as_str() == CLASSIFICATION, "classification URI")?;
                        let children =
                            node.children.iter().map(|(name, child)| Ok::<_, Refused>((name.to_string(), child.as_ref().or_refuse("parsed child path")?.to_string()))).collect::<Result<_, _>>()?;
                        Ok(Row { path: node.path.to_string(), class: class.code.into(), label: named.into(), children })
                    }),
                )
            },
        )
        .concurrent()
    });
    let compositions = iproduct!(Depth::VARIANTS, NODES).map(|(&depth, nodes)| {
        Case::per_call(
            Id::new("ifcx-compose", depth.into(), Size::new(u64::from(nodes), "nodes")),
            Throughput::Elements(u64::from(nodes)),
            move || {
                let schedule = depth.schedule(nodes);
                let [children, class, name] = EVERY_PART.map(|part| must(read(&encoded("schedule", &schemas(), &schedule.data(&[part], |_| schedule.title)), None)));
                Federated { layers: nev![children, class, name], schedule }
            },
            |federated| federated.layers.clone(),
            |_, layers| compose(layers),
            |federated, found| {
                let model = found.as_ref().map_err(|errors| Refused::joined("IFCX composition", errors))?;
                Refused::equal(model.nodes().count(), must(usize::try_from(federated.schedule.count)), "composed node count")?;
                Refused::unless(model.roots().map(|root| root.path.clone()).eq([path(0)]), "one project root")?;
                Refused::unless(
                    model.ancestors(&path(federated.schedule.first_wall())).map(|node| node.path.clone()).eq((0..=federated.schedule.depth + 1).rev().map(path)),
                    "wall ancestors up to the project",
                )?;
                federated.schedule.matched(
                    |_| federated.schedule.title,
                    (0..federated.schedule.count).map(|index| {
                        let node = model.get(&path(index)).or_refuse("composed node")?;
                        let class = attribute::<Class>(node).or_refuse("classification record")?.or_refuse("composed classification")?;
                        let Name(named) = attribute::<Name>(node).or_refuse("label record")?.or_refuse("composed label")?;
                        Refused::unless(class.uri.as_str() == CLASSIFICATION, "classification URI")?;
                        Ok::<_, Refused>(Row {
                            path: node.path.to_string(),
                            class: class.code.into(),
                            label: named.into(),
                            children: node.children.iter().map(|(name, child)| (name.to_string(), child.path.to_string())).collect(),
                        })
                    }),
                )
            },
        )
    });
    let relations = NODES.into_iter().map(|nodes| {
        Case::new(
            Id::new("ifcx-relations", "building", Size::new(u64::from(nodes), "nodes")),
            Throughput::Elements(u64::from(nodes)),
            move || {
                let schedule = Schedule::new(nodes, 2, TITLE);
                Spatial { model: must(compose(nev![schedule.layer(|_| TITLE)]).map_err(|errors| Refused::joined("IFCX composition", errors))), schedule }
            },
            |spatial| {
                relations(&spatial.model).map(|graph| {
                    graph.all_edges().fold([0; 3], |[aggregates, contains, edges], (_, _, kinds)| {
                        [aggregates + usize::from(kinds.contains(&Relation::Aggregates)), contains + usize::from(kinds.contains(&Relation::Contains)), edges + 1]
                    })
                })
            },
            |spatial, found| {
                let counts = *found.as_ref().map_err(|errors| Refused::joined("spatial relations", errors))?;
                let schedule = spatial.schedule;
                Refused::unless(
                    counts == [schedule.depth + schedule.storeys, schedule.count - schedule.first_wall(), schedule.count - 1].map(|count| must(usize::try_from(count))),
                    "aggregation edges, wall containment edges and one relation per non-root node",
                )?;
                let graph = relations(&spatial.model).map_err(|errors| Refused::joined("spatial relations", errors))?;
                (1..schedule.count).try_for_each(|index| {
                    let parent_index = match index {
                        chain if chain <= schedule.depth => chain - 1,
                        floor if floor < schedule.first_wall() => schedule.depth,
                        wall => schedule.depth + 1 + (wall - schedule.first_wall()) % schedule.storeys,
                    };
                    let parent = &spatial.model.get(&path(parent_index)).or_refuse("parent node")?.path;
                    let child = &spatial.model.get(&path(index)).or_refuse("child node")?.path;
                    let expected = if index < schedule.first_wall() { Relation::Aggregates } else { Relation::Contains };
                    let kinds = graph.edge_weight(parent, child).or_refuse("relation from parent to child")?;
                    Refused::unless(kinds.len().get() == 1 && kinds.contains(&expected), "containment tree of the fixture")
                })?;
                Ok(digest(counts.map(usize::to_le_bytes)))
            },
        )
    });
    let diffs = NODES.into_iter().map(|nodes| {
        Case::new(
            Id::new("ifcx-diff", "edited-subset", Size::new(u64::from(nodes), "nodes")),
            Throughput::Elements(u64::from(nodes)),
            move || Edited::new(nodes),
            |edited| diff(&edited.base, &edited.left),
            |edited, found| edited.patched(found, &[(LEFT_STRIDE, 0)]),
        )
    });
    let merges = NODES.into_iter().map(|nodes| {
        Case::per_call(
            Id::new("ifcx-merge", "edited-subset", Size::new(u64::from(nodes), "nodes")),
            Throughput::Elements(u64::from(nodes)),
            move || Edited::new(nodes),
            |edited| edited.base.header.clone(),
            |edited, header| merge(header, &edited.base, &edited.left, &edited.right),
            |edited, found| {
                let merged = found.as_ref().map_err(|errors| Refused::joined("three-way merge", errors))?;
                Refused::equal(merged.data.len(), must(usize::try_from(edited.schedule.count)), "merged node count")?;
                edited.patched(&diff(&edited.base, merged), &[(LEFT_STRIDE, 0), (RIGHT_STRIDE, 1)])
            },
        )
    });
    let placements = [100_u32, 10_000].into_iter().map(|meshes| {
        Case::new(
            Id::new("ifcx-instances", "meshes", Size::new(u64::from(meshes), "meshes")),
            Throughput::Elements(u64::from(meshes)),
            move || {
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
                    .collect::<Vec<_>>();
                let schemas = json!({ (MESH): { "value": { "dataType": "Object" } }, (XFORM): { "value": { "dataType": "Object" } } });
                Placed { model: must(compose(nev![must(read(&encoded("meshes", &schemas, &data), None))]).map_err(|errors| Refused::joined("mesh composition", errors))), meshes }
            },
            |input| instances(&input.model, None, TriMeshFlags::empty()),
            |input, found| {
                let found = found.as_ref().map_err(|errors| Refused::joined("mesh instances", errors))?;
                let placed = Iterator::try_collect::<Vec<_>>(&mut found.iter().map(|instance| {
                    let mesh = match &instance.shape {
                        Shape::Mesh(mesh) => Some(mesh),
                        Shape::Curve(_) | Shape::Points(_) => None,
                    }
                    .or_refuse("mesh shape")?;
                    let points = mesh.vertices().iter().map(|vertex| instance.placement.world * Point3::from(vertex.to_array())).collect_vec();
                    let bound = |pick: fn(f64, f64) -> f64| [0, 1, 2].map(|axis| points.iter().map(|point| point[axis]).reduce(pick).unwrap_or(f64::NAN));
                    Ok::<_, Refused>((bound(f64::min), bound(f64::max)))
                }))?
                .into_iter()
                .sorted_by(|(left, _), (right, _)| left[0].total_cmp(&right[0]))
                .collect_vec();
                Refused::equal(placed.len(), must(usize::try_from(input.meshes)), "one instance per mesh node")?;
                iter::zip(0..input.meshes, &placed).try_for_each(|(index, (low, high))| {
                    let start = PITCH * f64::from(index);
                    Refused::unless(
                        iter::zip(low, [start, 0.0, 0.0]).chain(iter::zip(high, [start + 1.0, 1.0, 1.0])).all(|(bound, expected)| (bound - expected).abs() < NEAR),
                        "placed unit box bounds",
                    )
                })?;
                Ok(digest(placed.iter().flat_map(|(low, high)| iter::chain(low, high)).map(|value| (value * 1.0e6).round().to_le_bytes())))
            },
        )
        .concurrent()
    });
    let projections = [1_000_u32, 100_000].into_iter().map(|queries| {
        Case::new(
            Id::new("alignment-project", "clothoid", Size::new(u64::from(queries), "queries")),
            Throughput::Elements(u64::from(queries)),
            move || {
                const HORIZONTAL: &str = "bsi::ifc::alignmenthorizontalsegment";
                const LAYOUT: &str = "bsi::ifc::alignment";
                let segment = |start: f64, end_radius: f64, length: f64, kind: &str| {
                    json!({
                        "StartPoint": [start, 0.0],
                        "StartDirection": 0.0,
                        "StartRadiusOfCurvature": 0.0,
                        "EndRadiusOfCurvature": end_radius,
                        "SegmentLength": length,
                        "GeometryType": kind,
                    })
                };
                let data = vec![
                    json!({ "path": ALIGNMENT, "children": { "H": "H" } }),
                    json!({ "path": "H", "attributes": { (LAYOUT): { "segments": [{ "ref": "H_0" }, { "ref": "H_1" }] } } }),
                    json!({ "path": "H_0", "attributes": { (HORIZONTAL): segment(0.0, 0.0, TANGENT, "LINE") } }),
                    json!({ "path": "H_1", "attributes": { (HORIZONTAL): segment(TANGENT, 200.0, SPIRAL, "CLOTHOID") } }),
                ];
                let schemas = json!({ (LAYOUT): { "value": { "dataType": "Object" } }, (HORIZONTAL): { "value": { "dataType": "Object" } } });
                let model = must(compose(nev![must(read(&encoded("alignment", &schemas, &data), None))]).map_err(|errors| Refused::joined("alignment composition", errors)));
                let (alignment, refused) = must(Alignment::new(&model, &must(ALIGNMENT.parse::<Path>()), &Evaluation { .. }).map_err(|errors| Refused::joined("alignment layout", errors)));
                let alignment = must(refused.is_empty().then_some(alignment).ok_or("alignment without refused segments"));
                let mut rng = ChaCha8Rng::seed_from_u64(u64::from(queries));
                let span = TANGENT + SPIRAL;
                let references = iter::repeat_with(|| [rng.random_range(0.05 * span..0.95 * span), rng.random_range(-OFFSET..OFFSET)]).take(must(usize::try_from(queries))).collect_vec();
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
                Aligned { alignment, queries: points, references, chord: must(PositiveLength::try_new(Length::new::<meter>(0.01))) }
            },
            |aligned| aligned.queries.iter().map(|&point| aligned.alignment.projection(point, aligned.chord)).collect::<Option<Vec<_>>>(),
            |aligned, found| {
                let found = found.as_deref().or_refuse("projection of every query onto the alignment")?;
                Refused::equal(found.len(), aligned.references.len(), "one reference per query")?;
                let stations = Iterator::try_collect::<Vec<_>>(&mut iter::zip(found, &aligned.references).map(|(reference, &[station, lateral])| {
                    let projected = reference.station.get::<meter>();
                    Refused::near(projected, station, NEAR, "projected station returns itself")?;
                    Refused::near(reference.offset_lateral.get::<meter>(), lateral, NEAR, "projected lateral offset")?;
                    Refused::near(reference.offset_vertical.get::<meter>(), 0.0, NEAR, "projected vertical offset").map(|()| projected)
                }))?;
                Ok(digest(stations.into_iter().map(|station| (station * 1.0e6).round().to_le_bytes())))
            },
        )
        .concurrent()
    });
    reads.chain(compositions).chain(relations).chain(diffs).chain(merges).chain(placements).chain(projections)
}

fn guid(index: u32) -> String { Uuid::from_u128(u128::from(index) + 1).to_string() }

fn path(index: u32) -> Path { must(guid(index).parse()) }

fn schemas() -> Value { json!({ (Class::ID): { "value": { "dataType": "Object" } }, (Name::ID): { "value": { "dataType": "String" } } }) }

fn encoded(id: &str, schemas: &Value, data: &[Value]) -> Vec<u8> {
    must(serde_json::to_string(&json!({
        "header": { "id": id, "ifcxVersion": "ifcx_alpha", "dataVersion": "1", "author": "Rasm", "timestamp": "2026-01-01T00:00:00Z" },
        "imports": [],
        "schemas": schemas,
        "data": data,
    })))
    .replace("施工", "\\u65bd\\u5de5")
    .into_bytes()
}
