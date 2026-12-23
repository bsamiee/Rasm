use core::borrow::Borrow;
use core::iter;

use itertools::{Itertools as _, iproduct};
use nalgebra::Point3;
use nonempty_collections::nev;
use parry3d_f64::bounding_volume::Aabb;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMeshFlags;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_drawing::PositiveLength;
use rasm_ifc::alignment::{Alignment, Evaluation, LinearReference};
use rasm_ifc::composition::compose;
use rasm_ifc::edits::{diff, merge};
use rasm_ifc::geometry::{Shape, instances};
use rasm_ifc::schemas::{Attribute as _, NAME, Property};
use rasm_ifc::spatial::{Class, Relation, relations};
use rasm_ifc::{Layer, Name, Path};
use serde_json::{Map, Value, json};
use strum::VariantArray as _;
use uom::si::f64::Length;
use uom::si::length::meter;
use uuid::Uuid;
use uuid::fmt::Hyphenated;

// --- [VALUES] --------------------------------------------------------------------------

const CLASSIFICATION: &str = "https://identifier.buildingsmart.org/uri/buildingsmart/ifc/4.3";
const NODES: [u32; 2] = [1_000, 100_000];

const EDITED: &str = "Façade revised – fire-rated";
const LEFT_STRIDE: u32 = 97;
const RIGHT_STRIDE: u32 = 89;

const ALIGNMENT: &str = "Align";
const NEAR: f64 = 1.0e-6;
const OFFSET: f64 = 2.0;
const PITCH: f64 = 3.0;
const TANGENT: f64 = 100.0;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(strum::VariantArray)]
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
            Self::Flat => Schedule::new(count, 2, "North facade"),
            Self::Deep => Schedule::new(count, 64, "Façade \\ \"north\"\n施工"),
        }
    }
}

struct Row<'node, Find> {
    path: &'node Path,
    class: Class,
    label: &'node str,
    child_count: usize,
    find: Find,
}

#[derive(Clone, Copy)]
struct Schedule {
    count: u32,
    depth: u32,
    storeys: u32,
    title: &'static str,
}

impl Schedule {
    const fn new(count: u32, depth: u32, title: &'static str) -> Self { Self { count, depth, storeys: count / 100, title } }

    // --- [HIERARCHY]

    const fn first_wall(self) -> u32 { self.depth + 1 + self.storeys }

    fn children(self, index: u32) -> impl ExactSizeIterator<Item = u32> {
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

    // --- [LAYER_DATA]

    fn edited(self, stride: u32, skip: u32) -> impl Fn(u32) -> &'static str {
        move |index| match index.checked_sub(self.first_wall() + skip) {
            Some(step) if step.is_multiple_of(stride) => EDITED,
            Some(_) | None => self.title,
        }
    }

    fn layer(self, parts: &[Part], label: impl Fn(u32) -> &'static str) -> Layer { layer("schedule", schemas(), self.data(parts, label)) }

    fn data(self, parts: &[Part], label: impl Fn(u32) -> &'static str) -> Vec<Value> {
        (0..self.count)
            .map(|index| {
                let children = links(parts.iter().filter(|part| matches!(part, Part::Children)).flat_map(|_| self.children(index)));
                let attributes = parts
                    .iter()
                    .filter_map(|part| match part {
                        Part::Children => None,
                        Part::Class => Some((Class::ID.to_owned(), json!({ "code": self.class(index), "uri": CLASSIFICATION }))),
                        Part::Name => Some((NAME.id.to_owned(), json!(label(index)))),
                    })
                    .collect::<Map<_, _>>();
                Value::Object(Map::from_iter([("path".into(), Value::String(guid(index).to_string())), ("children".into(), Value::Object(children)), ("attributes".into(), Value::Object(attributes))]))
            })
            .collect()
    }

    // --- [COMPARISONS]

    fn matched<'node, Find>(self, rows: impl ExactSizeIterator<Item = Result<Row<'node, Find>, Refused>>) -> Result<u64, Refused>
    where Find: Fn(&str) -> Option<(&'node Name, &'node Path)> {
        Refused::equal(rows.len(), must(usize::try_from(self.count)), "node count")?;
        iter::zip(0..self.count, rows)
            .map(|(index, row)| {
                let Row { path, class, label, child_count, find } = row?;
                Refused::unless(class.uri.as_str() == CLASSIFICATION, "classification URI")?;
                let child_indices = self.children(index);
                Refused::unless(
                    named(path, guid(index).encode_lower(&mut Uuid::encode_buffer())) && class.code.as_ref() == self.class(index) && label == self.title && child_count == child_indices.len(),
                    "identity, classification, label and child mapping",
                )?;
                let children = child_indices.map(move |child| {
                    let mut buffer = Uuid::encode_buffer();
                    let expected: &str = guid(child).encode_lower(&mut buffer);
                    let (name, child_path) = find(expected).or_refuse("parsed child path")?;
                    Refused::unless(named(child_path, expected), "identity, classification, label and child mapping")?;
                    Ok::<_, Refused>([name.as_bytes(), child_path.head().as_bytes()])
                });
                Ok::<_, Refused>(iter::chain([path.head().as_bytes(), self.class(index).as_bytes(), label.as_bytes()].map(Ok), children.flatten_ok()))
            })
            .flatten_ok()
            .flatten_ok()
            .process_results(|chunks| digest(chunks))
    }
}

struct Scheduled<T> {
    source: T,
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
        let schedule = Depth::Flat.schedule(count);
        Self {
            base: schedule.layer(Part::VARIANTS, |_| schedule.title),
            left: schedule.layer(Part::VARIANTS, schedule.edited(LEFT_STRIDE, 0)),
            right: schedule.layer(Part::VARIANTS, schedule.edited(RIGHT_STRIDE, 1)),
            schedule,
        }
    }

    fn patched(&self, patch: &Layer, sides: &[(u32, u32)]) -> Result<u64, Refused> {
        let nodes = patch.data.iter().sorted_by(|left, right| left.path.cmp(&right.path));
        let expected = sides.iter().map(|&(stride, skip)| (self.schedule.first_wall() + skip..self.schedule.count).step_by(must(usize::try_from(stride)))).kmerge().dedup();
        nodes
            .zip_longest(expected)
            .map(|row| {
                let (node, index) = row.both().or_refuse("patch contains exactly the edited nodes")?;
                Refused::unless(named(&node.path, guid(index).encode_lower(&mut Uuid::encode_buffer())), "patch contains only edited nodes")?;
                let label = node.attributes.get(NAME.id).and_then(Option::as_ref).or_refuse("edited label")?;
                let label: &str = serde_path_to_error::deserialize(label).or_refuse("edited label")?;
                Refused::unless(node.children.is_empty() && node.inherits.is_empty() && node.attributes.len() == 1 && label == EDITED, "patch restates only the edited label")?;
                Ok(node.path.head().as_bytes())
            })
            .process_results(|paths| digest(paths))
    }
}

struct Aligned {
    alignment: Alignment,
    queries: Vec<Point3<f64>>,
    references: Vec<[f64; 2]>,
    chord: PositiveLength,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn named(path: &Path, name: &str) -> bool {
    let names: &[Name] = path.borrow();
    matches!(names, [only] if Borrow::<str>::borrow(only) == name)
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn guid(index: u32) -> Hyphenated { Uuid::from_u128(u128::from(index) + 1).hyphenated() }

fn layer(id: &str, schemas: Value, data: Vec<Value>) -> Layer { must(serde_path_to_error::deserialize(document(id, schemas, data))) }

fn document(id: &str, schemas: Value, data: Vec<Value>) -> Value {
    Value::Object(Map::from_iter([
        ("header".into(), json!({ "id": id, "ifcxVersion": "ifcx_alpha", "dataVersion": "1", "author": "Rasm", "timestamp": "2026-01-01T00:00:00Z" })),
        ("imports".into(), Value::Array(Vec::new())),
        ("schemas".into(), schemas),
        ("data".into(), Value::Array(data)),
    ]))
}

fn schemas() -> Value { json!({ (Class::ID): { "value": { "dataType": "Object" } }, (NAME.id): { "value": { "dataType": "String" } } }) }

fn links(children: impl Iterator<Item = u32>) -> Map<String, Value> {
    children
        .map(|child| {
            let name = guid(child).to_string();
            (name.clone(), Value::String(name))
        })
        .collect()
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Depth::VARIANTS, NODES),
        |(&depth, nodes)| Id::new("ifcx-read", depth.into(), Size::new(u64::from(nodes), "nodes")),
        |(&depth, nodes)| {
            let schedule = depth.schedule(nodes);
            let source = must(serde_json::to_string(&document("schedule", schemas(), schedule.data(Part::VARIANTS, |_| schedule.title)))).replace("施工", "\\u65bd\\u5de5").into_bytes();
            Scheduled { source, schedule }
        },
        |input| Layer::read(&input.source, None),
        |input, found| {
            let layer = found.as_ref().or_refuse("IFCX read")?;
            input.schedule.matched(layer.data.iter().map(|node| {
                let class = node.attributes.get(Class::ID).and_then(Option::as_ref).or_refuse("parsed classification")?;
                let class: Class = serde_path_to_error::deserialize(class).or_refuse("classification record")?;
                let label = node.attributes.get(NAME.id).and_then(Option::as_ref).or_refuse("parsed label")?;
                let label = serde_path_to_error::deserialize(label).or_refuse("label record")?;
                let find = move |key: &str| {
                    let (name, child) = node.children.get_key_value(key)?;
                    Some((name, child.as_ref()?))
                };
                Ok(Row { path: &node.path, class, label, child_count: node.children.len(), find })
            }))
        },
    )
    .chain(Case::per_call(
        iproduct!(Depth::VARIANTS, NODES),
        |(&depth, nodes)| Id::new("ifcx-compose", depth.into(), Size::new(u64::from(nodes), "nodes")),
        |(&depth, nodes)| {
            let schedule = depth.schedule(nodes);
            let children = schedule.layer(&[Part::Children], |_| schedule.title);
            let class = schedule.layer(&[Part::Class], |_| schedule.title);
            let name = schedule.layer(&[Part::Name], |_| schedule.title);
            Scheduled { source: nev![children, class, name], schedule }
        },
        |federated| federated.source.clone(),
        |_, layers| compose(layers),
        |federated, found| {
            let model = found.as_ref().map_err(Refused::joining("IFCX composition"))?;
            Refused::equal(model.nodes().count(), must(usize::try_from(federated.schedule.count)), "composed node count")?;
            Refused::unless(model.roots().exactly_one().is_ok_and(|root| named(&root.path, guid(0).encode_lower(&mut Uuid::encode_buffer()))), "one project root")?;
            let first_wall = must(guid(federated.schedule.first_wall()).encode_lower(&mut Uuid::encode_buffer()).parse());
            Refused::unless(
                model
                    .ancestors(&first_wall)
                    .zip_longest((0..=federated.schedule.depth + 1).rev())
                    .all(|pair| pair.both().is_some_and(|(node, index)| named(&node.path, guid(index).encode_lower(&mut Uuid::encode_buffer())))),
                "wall ancestors up to the project",
            )?;
            federated.schedule.matched((0..federated.schedule.count).map(|index| {
                let node = model.head(guid(index).encode_lower(&mut Uuid::encode_buffer())).or_refuse("composed node")?;
                let class = Class::read(node).or_refuse("classification record")?.or_refuse("composed classification")?;
                let label = Property::<&str>::new(NAME.id).read(node).or_refuse("label record")?.or_refuse("composed label")?;
                let find = move |key: &str| {
                    let (name, child) = node.children.get_key_value(key)?;
                    Some((name, &child.path))
                };
                Ok(Row { path: &node.path, class, label, child_count: node.children.len(), find })
            }))
        },
    ))
    .chain(Case::new(
        NODES,
        |nodes| Id::new("ifcx-relations", "building", Size::new(u64::from(nodes), "nodes")),
        |nodes| {
            let schedule = Depth::Flat.schedule(nodes);
            Scheduled { source: must(compose(nev![schedule.layer(Part::VARIANTS, |_| schedule.title)]).map_err(Refused::joining("IFCX composition"))), schedule }
        },
        |spatial| {
            relations(&spatial.source).map(|graph| {
                graph.all_edges().fold([0; 3], |[aggregates, contains, edges], (_, _, kinds)| {
                    [aggregates + usize::from(kinds.contains(&Relation::Aggregates)), contains + usize::from(kinds.contains(&Relation::Contains)), edges + 1]
                })
            })
        },
        |spatial, found| {
            let counts = *found.as_ref().map_err(Refused::joining("spatial relations"))?;
            let schedule = spatial.schedule;
            Refused::unless(
                counts == [schedule.depth + schedule.storeys, schedule.count - schedule.first_wall(), schedule.count - 1].map(|count| must(usize::try_from(count))),
                "aggregation edges, wall containment edges and one relation per non-root node",
            )?;
            let graph = relations(&spatial.source).map_err(Refused::joining("spatial relations"))?;
            (0..schedule.first_wall()).try_for_each(|index| {
                let parent = &spatial.source.head(guid(index).encode_lower(&mut Uuid::encode_buffer())).or_refuse("parent node")?.path;
                let expected = match index {
                    floor if floor > schedule.depth => Relation::Contains,
                    _ => Relation::Aggregates,
                };
                schedule.children(index).try_for_each(|index| {
                    let child = &spatial.source.head(guid(index).encode_lower(&mut Uuid::encode_buffer())).or_refuse("child node")?.path;
                    let kinds = graph.edge_weight(parent, child).or_refuse("relation from parent to child")?;
                    Refused::unless(kinds.len().get() == 1 && kinds.contains(&expected), "containment tree of the fixture")
                })
            })?;
            Ok(digest(counts.map(usize::to_le_bytes)))
        },
    ))
    .chain(Case::new(
        NODES,
        |nodes| Id::new("ifcx-diff", "edited-subset", Size::new(u64::from(nodes), "nodes")),
        Edited::new,
        |edited| diff(&edited.base, &edited.left),
        |edited, found| edited.patched(found, &[(LEFT_STRIDE, 0)]),
    ))
    .chain(Case::per_call(
        NODES,
        |nodes| Id::new("ifcx-merge", "edited-subset", Size::new(u64::from(nodes), "nodes")),
        Edited::new,
        |edited| edited.base.header.clone(),
        |edited, header| merge(header, &edited.base, &edited.left, &edited.right),
        |edited, found| {
            let merged = found.as_ref().map_err(Refused::joining("three-way merge"))?;
            Refused::equal(merged.data.len(), must(usize::try_from(edited.schedule.count)), "merged node count")?;
            edited.patched(&diff(&edited.base, merged), &[(LEFT_STRIDE, 0), (RIGHT_STRIDE, 1)])
        },
    ))
    .chain(Case::new(
        [100_u32, 10_000],
        |meshes| Id::new("ifcx-instances", "meshes", Size::new(u64::from(meshes), "meshes")),
        |meshes| {
            const MESH: &str = "usd::usdgeom::mesh";
            const XFORM: &str = "usd::xformop";
            let corners = core::array::from_fn::<_, 8, _>(|corner| [0, 1, 2].map(|axis| f64::from(u8::from(corner & (1 << axis) != 0))));
            let faces = [[0, 1, 3, 0, 3, 2], [4, 6, 7, 4, 7, 5], [0, 4, 5, 0, 5, 1], [2, 3, 7, 2, 7, 6], [0, 2, 6, 0, 6, 4], [1, 5, 7, 1, 7, 3]];
            let root = Value::Object(Map::from_iter([("path".into(), Value::String(guid(0).to_string())), ("children".into(), Value::Object(links(1..=meshes)))]));
            let data = iter::once(root)
                .chain((1..=meshes).map(|index| {
                    json!({
                        "path": guid(index).to_string(),
                        "attributes": {
                            (MESH): { "points": corners, "faceVertexIndices": faces.as_flattened() },
                            (XFORM): { "transform": [[1.0, 0.0, 0.0, 0.0], [0.0, 1.0, 0.0, 0.0], [0.0, 0.0, 1.0, 0.0], [PITCH * f64::from(index - 1), 0.0, 0.0, 1.0]] },
                        }
                    })
                }))
                .collect::<Vec<_>>();
            let schemas = json!({ (MESH): { "value": { "dataType": "Object" } }, (XFORM): { "value": { "dataType": "Object" } } });
            (must(compose(nev![layer("meshes", schemas, data)]).map_err(Refused::joining("mesh composition"))), meshes)
        },
        |(model, _)| instances(model, None, TriMeshFlags::empty()),
        |&(_, meshes), found| {
            let found = found.as_ref().map_err(Refused::joining("mesh instances"))?;
            let placed = found
                .iter()
                .map(|instance| {
                    let mesh = match &instance.shape {
                        Shape::Mesh(mesh) => Some(mesh),
                        Shape::Curve(_) | Shape::Points(_) => None,
                    }
                    .or_refuse("mesh shape")?;
                    let points = mesh.vertices().iter().map(|vertex| Vector::from_array((instance.placement.world * Point3::from(vertex.to_array())).coords.into()));
                    let bounds = Aabb::from_points(points);
                    Ok::<_, Refused>((bounds.mins.to_array(), bounds.maxs.to_array()))
                })
                .process_results(|bounds| bounds.sorted_by(|(left, _), (right, _)| left[0].total_cmp(&right[0])))?;
            Refused::equal(placed.len(), must(usize::try_from(meshes)), "one instance per mesh node")?;
            iter::zip(0..meshes, placed.as_slice()).try_for_each(|(index, (low, high))| {
                let start = PITCH * f64::from(index);
                Refused::unless(iter::zip(low, [start, 0.0, 0.0]).chain(iter::zip(high, [start + 1.0, 1.0, 1.0])).all(|(bound, expected)| (bound - expected).abs() < NEAR), "placed unit box bounds")
            })?;
            Ok(digest(placed.flat_map(|(low, high)| iter::chain(low, high)).map(|value| (value * 1.0e6).round().to_le_bytes())))
        },
    ))
    .chain(Case::new(
        [1_000_u32, 100_000],
        |queries| Id::new("alignment-project", "clothoid", Size::new(u64::from(queries), "queries")),
        |queries| {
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
                json!({ "path": "H_1", "attributes": { (HORIZONTAL): segment(TANGENT, 200.0, 80.0, "CLOTHOID") } }),
            ];
            let schemas = json!({ (LAYOUT): { "value": { "dataType": "Object" } }, (HORIZONTAL): { "value": { "dataType": "Object" } } });
            let model = must(compose(nev![layer("alignment", schemas, data)]).map_err(Refused::joining("alignment composition")));
            let (alignment, refused) = must(Alignment::new(&model, &must(ALIGNMENT.parse::<Path>()), &Evaluation { .. }).map_err(Refused::joining("alignment layout")));
            let alignment = must(refused.is_empty().then_some(alignment).ok_or("alignment without refused segments"));
            let mut rng = ChaCha8Rng::seed_from_u64(u64::from(queries));
            let span = alignment.length().get::<meter>();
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
        |aligned| aligned.alignment.projections(aligned.chord, aligned.queries.iter().copied()).collect::<Option<Vec<_>>>(),
        |aligned, found| {
            let found = found.as_deref().or_refuse("projection of every query onto the alignment")?;
            Refused::equal(found.len(), aligned.references.len(), "one reference per query")?;
            iter::zip(found, &aligned.references)
                .map(|(reference, &[station, lateral])| {
                    let projected = reference.station.get::<meter>();
                    Refused::near(projected, station, NEAR, "projected station returns itself")?;
                    Refused::near(reference.offset_lateral.get::<meter>(), lateral, NEAR, "projected lateral offset")?;
                    Refused::near(reference.offset_vertical.get::<meter>(), 0.0, NEAR, "projected vertical offset")?;
                    Ok::<_, Refused>(projected)
                })
                .process_results(|stations| digest(stations.map(|station| (station * 1.0e6).round().to_le_bytes())))
        },
    ))
}
