use core::{iter, ptr};
use std::borrow::Cow;
use std::collections::hash_map::Entry;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use color::{AlphaColor, OpaqueColor, Srgb};
use indexmap::IndexMap;
use nalgebra::{Affine3, Matrix4, Point3};
use nonempty_collections::NEVec;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::{Polyline, TriMesh, TriMeshBuilderError, TriMeshFlags};
#[cfg(feature = "pcd")]
use pcd_rs::{DynReader, DynRecord, Field, Rgb};
use serde::de::{self, Deserializer, IntoDeserializer as _, Visitor};
use serde::{Deserialize, Serialize};
use serde_with::base64::Base64;
use serde_with::{DeserializeAs, serde_as};
use strict_num::NormalizedF32;
use validated::Validated;

use crate::model::{reached, walk};
use crate::schemas::{self, Attribute, Property, id};
use crate::{Composed, Fault, IfcError, Model, Path, Value};

// --- [VALUES] --------------------------------------------------------------------------

const POINT_ARRAY_BASE64: &str = "points::base64";
#[cfg(feature = "pcd")]
const POINT_CLOUD_BASE64: &str = "pcd::base64";

// --- [TYPES] ---------------------------------------------------------------------------

// --- [INSTANCES]

#[derive(Debug, Clone)]
pub struct Instance {
    pub path: Path,
    pub node: Path,
    pub shape: Shape,
    pub placement: Placement,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Placement {
    pub world: Affine3<f64>,
    pub color: Option<AlphaColor<Srgb>>,
    pub material: Option<Arc<Material>>,
    pub visible: bool,
}

#[derive(Debug, Clone)]
pub enum Shape {
    Mesh(Arc<TriMesh>),
    Curve(Arc<Polyline>),
    Points(Arc<Points>),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Points {
    pub mut(self) positions: Vec<Point3<f64>>,
    pub mut(self) colors: Option<Vec<OpaqueColor<Srgb>>>,
}

impl Points {
    pub fn new(positions: Vec<Point3<f64>>, colors: Option<Vec<OpaqueColor<Srgb>>>) -> Result<Self, Fault> { Self::with_colors(positions, colors, Ok) }

    fn with_colors<T>(positions: Vec<Point3<f64>>, colors: Option<Vec<T>>, shade: impl Fn(T) -> Result<OpaqueColor<Srgb>, Fault>) -> Result<Self, Fault> {
        match colors {
            Some(colors) if colors.len() != positions.len() => Err(Fault::Colors { colors: colors.len(), points: positions.len() }),
            colors => {
                let colors = colors.map(|colors| colors.into_iter().map(shade).collect()).transpose()?;
                Ok(Self { positions, colors })
            }
        }
    }

    fn shape(self) -> Option<Shape> { (!self.positions.is_empty()).then(|| Shape::Points(Arc::new(self))) }
}

// --- [MATERIALS]

#[id("gltf::material")]
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Material {
    pub pbr_metallic_roughness: Option<PbrMetallicRoughness>,
    pub normal_texture: Option<TextureInfo>,
    pub occlusion_texture: Option<TextureInfo>,

    pub emissive_texture: Option<Box<str>>,
    pub emissive_factor: Option<[f32; 3]>,

    pub alpha_mode: Option<AlphaMode>,
    pub alpha_cutoff: Option<f32>,
    pub double_sided: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PbrMetallicRoughness {
    pub base_color_factor: Option<[f32; 4]>,
    pub base_color_texture: Option<Box<str>>,
    pub metallic_factor: Option<f32>,
    pub roughness_factor: Option<f32>,
    pub metallic_roughness_texture: Option<Box<str>>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct TextureInfo {
    pub texture: Box<str>,
    #[serde(alias = "strength")]
    pub scale: Option<f32>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "UPPERCASE")]
pub enum AlphaMode {
    Opaque,
    Mask,
    Blend,
}

// --- [PLACEMENT_ATTRIBUTES]

#[id("usd::xformop")]
#[derive(Serialize, Deserialize)]
struct Transform {
    transform: [[f64; 4]; 4],
}

#[id("usd::usdgeom::visibility")]
#[derive(Deserialize)]
struct Visibility {
    visibility: VisibilityToken,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum VisibilityToken {
    Inherited,
    Invisible,
}

// --- [SHAPE_ATTRIBUTES]

#[id("usd::usdgeom::mesh")]
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Mesh {
    points: Vec<[f64; 3]>,
    face_vertex_indices: Vec<u32>,
}

impl Mesh {
    fn shape(self, node: &Path, flags: TriMeshFlags) -> Result<Option<Shape>, IfcError> {
        let Self { points, face_vertex_indices } = self;
        let refused = |reason| IfcError::Attribute { node: node.clone(), attribute: Self::ID.into(), reason };
        match face_vertex_indices.as_chunks::<3>() {
            (_, [_, ..]) => Err(refused(Fault::Partial { count: face_vertex_indices.len() })),
            (&[], &[]) => Ok(None),
            (_, &[]) if let Some(&index) = face_vertex_indices.iter().find(|&&index| !usize::try_from(index).is_ok_and(|vertex| vertex < points.len())) =>
                Err(refused(Fault::Face { index, points: points.len() })),
            (&[_, ..], &[]) => {
                let vertices = points.into_iter().map(Vector::from_array).collect();
                let faces = face_vertex_indices.into_chunks::<3>();
                let mesh = match flags {
                    flags if flags.intersects(TriMeshFlags::HALF_EDGE_TOPOLOGY | TriMeshFlags::DELETE_BAD_TOPOLOGY_TRIANGLES) => TriMesh::new(vertices, faces).and_then(|mut mesh| {
                        mesh.set_flags(flags).map_err(TriMeshBuilderError::TopologyError)?;
                        Ok(mesh)
                    }),
                    flags => TriMesh::with_flags(vertices, faces, flags),
                };
                mesh.map(|mesh| Some(Shape::Mesh(Arc::new(mesh)))).map_err(|source| IfcError::Mesh { node: node.clone(), source })
            }
        }
    }
}

#[id("usd::usdgeom::basiscurves")]
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Curves {
    points: Vec<[f64; 3]>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    curve_vertex_counts: Option<Vec<u32>>,
}

#[id("points::array")]
#[derive(Serialize, Deserialize)]
struct PointArray {
    positions: Vec<[f64; 3]>,
    #[serde(skip_serializing_if = "Option::is_none")]
    colors: Option<Vec<[f32; 3]>>,
}

struct BlobBytes;

impl<'de: 'bytes, 'bytes> DeserializeAs<'de, Cow<'bytes, [u8]>> for BlobBytes {
    fn deserialize_as<D>(deserializer: D) -> Result<Cow<'bytes, [u8]>, D::Error>
    where D: Deserializer<'de> {
        struct BlobVisitor;
        impl<'de> Visitor<'de> for BlobVisitor {
            type Value = Cow<'de, [u8]>;

            fn expecting(&self, formatter: &mut core::fmt::Formatter<'_>) -> core::fmt::Result { formatter.write_str("raw bytes or a base64 string") }

            fn visit_borrowed_bytes<E>(self, v: &'de [u8]) -> Result<Self::Value, E>
            where E: de::Error {
                Ok(Cow::Borrowed(v))
            }

            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E>
            where E: de::Error {
                <Base64 as DeserializeAs<'_, Vec<u8>>>::deserialize_as(v.into_deserializer()).map(Cow::Owned)
            }
        }
        deserializer.deserialize_any(BlobVisitor)
    }
}

#[serde_as]
#[derive(Deserialize)]
struct PointBase64<'bytes> {
    #[serde(borrow)]
    #[serde_as(as = "BlobBytes")]
    positions: Cow<'bytes, [u8]>,
    #[serde(borrow)]
    #[serde_as(as = "Option<BlobBytes>")]
    colors: Option<Cow<'bytes, [u8]>>,
}

#[cfg(feature = "pcd")]
#[serde_as]
#[derive(Deserialize)]
struct PointCloud<'bytes>(
    #[serde(borrow)]
    #[serde_as(as = "BlobBytes")]
    Cow<'bytes, [u8]>,
);

#[cfg(feature = "pcd")]
#[derive(Debug, Clone, Copy, PartialEq, Eq, strum::IntoStaticStr, strum::Display)]
pub enum Column {
    #[strum(serialize = "x")]
    East,
    #[strum(serialize = "y")]
    North,
    #[strum(serialize = "z")]
    Up,
    #[strum(serialize = "rgb")]
    Rgb,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

pub fn instances(model: &Model, scope: Option<&[Path]>, flags: TriMeshFlags) -> Result<Vec<Instance>, NEVec<IfcError>> {
    fn form<T>(shape: impl Fn(&Composed, T) -> Result<Option<Shape>, IfcError>) -> impl Fn(&Composed, &Value) -> Result<Option<Shape>, NEVec<IfcError>>
    where T: Attribute {
        move |node, value| shape(node, schemas::decode(node, T::ID, value)?).map_err(NEVec::new)
    }
    fn triples<T>(node: &Composed, bytes: &[u8], value: impl Fn([f32; 3]) -> T) -> Result<Vec<T>, IfcError> {
        let refused = |reason| IfcError::Attribute { node: node.path.clone(), attribute: POINT_ARRAY_BASE64.into(), reason };
        let (words, loose_bytes) = bytes.as_chunks::<4>();
        loose_bytes.is_empty().ok_or_else(|| refused(Fault::Partial { count: bytes.len() }))?;
        let (vectors, loose_words) = words.as_chunks::<3>();
        loose_words.is_empty().ok_or_else(|| refused(Fault::Partial { count: words.len() }))?;
        vectors
            .iter()
            .map(|vector| {
                let triple = vector.map(f32::from_le_bytes);
                triple.iter().copied().find(|component| !component.is_finite()).map_or_else(|| Ok(value(triple)), |outside| Err(refused(Fault::Range { value: f64::from(outside) })))
            })
            .collect()
    }
    fn cloud(node: &Composed, id: &str, positions: Vec<Point3<f64>>, colors: Option<Vec<[f32; 3]>>) -> Result<Option<Shape>, IfcError> {
        let shade =
            |rgb: [f32; 3]| rgb.iter().copied().find(|component| !(0.0..=1.0).contains(component)).map_or_else(|| Ok(OpaqueColor::new(rgb)), |outside| Err(Fault::Range { value: f64::from(outside) }));
        Points::with_colors(positions, colors, shade).map(Points::shape).map_err(|reason| IfcError::Attribute { node: node.path.clone(), attribute: id.into(), reason })
    }

    #[cfg(feature = "pcd")]
    fn point_cloud(node: &Composed, value: &Value) -> Result<Option<Shape>, NEVec<IfcError>> {
        let PointCloud(bytes) = schemas::decode(node, POINT_CLOUD_BASE64, value)?;
        let failed = |source| IfcError::Cloud { node: node.path.clone(), source };
        let absent = |field| IfcError::Attribute { node: node.path.clone(), attribute: POINT_CLOUD_BASE64.into(), reason: Fault::Column(field) };
        let reader = DynReader::from_bytes(&bytes).map_err(failed)?;
        let located = |field: Column| Some(field).zip(reader.meta().field_defs.iter().position(|definition| definition.name == <&str>::from(field)));
        let column = |field: Column| Validated::from(located(field).ok_or_else(|| absent(field)));
        let rgb = located(Column::Rgb);
        let axes = column(Column::East).map3(column(Column::North), column(Column::Up), |x, y, z| [x, y, z]).ok()?;
        let coordinate = |fields: &[Field], (name, index): (Column, usize)| {
            Validated::from(fields.get(index).and_then(|field| field.to_value::<f32>().map(f64::from).or_else(|| field.to_value::<f64>())).ok_or_else(|| absent(name)))
        };
        let color = |field: &Field| {
            let Rgb { r, g, b } = Rgb::from_packed(field.to_value::<f32>().or_else(|| field.to_value::<u32>().map(f32::from_bits))?);
            Some(OpaqueColor::<Srgb>::from_rgb8(r, g, b))
        };
        let point = |fields: &[Field]| {
            let [east, north, up] = axes.map(|axis| coordinate(fields, axis));
            east.map3(north, up, Point3::new)
        };
        let tint = |fields: &[Field], name, index| Validated::from(fields.get(index).and_then(color).ok_or_else(|| absent(name)));
        let painted = |DynRecord(fields): DynRecord, (name, index)| point(&fields).map2(tint(&fields, name, index), |position, tint| (position, tint));
        let records = reader.map(|record| record.map_err(failed));
        let points = match rgb {
            Some(rgb_field) => records
                .map(|record| record.map_or_else(Validated::fail, |row| painted(row, rgb_field)))
                .collect::<Validated<(Vec<_>, Vec<_>), _>>()
                .map(|(positions, colors)| Points { positions, colors: Some(colors) }),
            None => records.map(|record| record.map_or_else(Validated::fail, |DynRecord(fields)| point(&fields))).collect::<Validated<Vec<_>, _>>().map(|positions| Points { positions, colors: None }),
        };
        points.map(Points::shape).ok()
    }
    let point_array = |node: &Composed, value: &Value| -> Result<_, NEVec<IfcError>> {
        let PointBase64 { positions, colors } = schemas::decode(node, POINT_ARRAY_BASE64, value)?;
        let xyz = Validated::from(triples(node, &positions, |position| Point3::from(position.map(f64::from))));
        let rgb = Validated::from(colors.as_deref().map(|bytes| triples(node, bytes, core::convert::identity)).transpose());
        let (xyz, rgb) = xyz.map2(rgb, |xyz, rgb| (xyz, rgb)).ok()?;
        cloud(node, POINT_ARRAY_BASE64, xyz, rgb).map_err(NEVec::new)
    };
    let forms: [(&str, &dyn Fn(&Composed, &Value) -> Result<Option<Shape>, NEVec<IfcError>>); _] = [
        (Mesh::ID, &form::<Mesh>(|node, mesh| mesh.shape(&node.path, flags))),
        (
            Curves::ID,
            &form::<Curves>(|node: &Composed, Curves { points, curve_vertex_counts }| {
                let point_count = points.len();
                let vertices_count = u32::try_from(point_count).map_err(|source| IfcError::Vertices { node: node.path.clone(), count: point_count, source })?;
                let vertices = points.into_iter().map(Vector::from_array).collect::<Vec<_>>();
                let indices = match curve_vertex_counts {
                    None => Ok(None),
                    Some(counts) if counts.iter().try_fold(0_u32, |stated, &count| stated.checked_add(count)) == Some(vertices_count) => Ok(Some(
                        counts
                            .iter()
                            .scan(0_u32, |start, &count| {
                                let first = *start;
                                *start = first + count;
                                Some(first..start.saturating_sub(1))
                            })
                            .flatten()
                            .map(|from| [from, from + 1])
                            .collect::<Vec<_>>(),
                    )),
                    Some(_) => Err(IfcError::Attribute { node: node.path.clone(), attribute: Curves::ID.into(), reason: Fault::Counts { points: vertices.len() } }),
                };
                indices.map(|indices| indices.as_ref().map_or(vertices.len() > 1, |segments| !segments.is_empty()).then(|| Shape::Curve(Arc::new(Polyline::new(vertices, indices)))))
            }),
        ),
        (PointArray::ID, &form::<PointArray>(|node: &Composed, PointArray { positions, colors }| cloud(node, PointArray::ID, positions.into_iter().map(Point3::from).collect(), colors))),
        (POINT_ARRAY_BASE64, &point_array),
        #[cfg(feature = "pcd")]
        (POINT_CLOUD_BASE64, &point_cloud),
    ];

    let own = |node: &Composed| {
        let local = Transform::read(node).and_then(|record| {
            record
                .map_or_else(|| Some(Affine3::identity()), |Transform { transform }| nalgebra::try_convert::<Matrix4<f64>, Affine3<f64>>(Matrix4::from(transform)))
                .ok_or_else(|| IfcError::Attribute { node: node.path.clone(), attribute: Transform::ID.into(), reason: Fault::Singular })
        });
        let pigment =
            Property::<[NormalizedF32; 3]>::new("bsi::ifc::presentation::diffuseColor").read(node).map(|value| value.map(|components| OpaqueColor::<Srgb>::new(components.map(NormalizedF32::get))));
        let alpha = Property::<NormalizedF32>::new("bsi::ifc::presentation::opacity").read(node);
        let color = Validated::from(pigment).map2(Validated::from(alpha), |diffuse, opacity| (diffuse, opacity));
        let shown = Visibility::read(node).map(|record| record.is_none_or(|Visibility { visibility }| matches!(visibility, VisibilityToken::Inherited)));
        Validated::from(local)
            .map4(color, Validated::from(Material::read(node)), Validated::from(shown), |local, (diffuse, opacity), material, shown| (local, diffuse, opacity, material.map(Arc::new), shown))
    };

    let chains = match scope {
        None => model.roots().map(|root| (&root.path, root, Vec::new())).collect(),
        Some(paths) => {
            let mut scoped = HashSet::with_capacity(paths.len());
            let chains = paths
                .iter()
                .filter(|&path| scoped.insert(path.parts()))
                .map(|path| model.lineage(path).map(|(root, chain)| (path, root, chain)).ok_or_else(|| IfcError::Missing { path: path.clone() }))
                .collect::<Validated<Vec<_>, _>>()
                .ok()?;
            chains
                .into_iter()
                .filter(|&(path, ..)| {
                    let names = path.parts();
                    !(1..names.len()).any(|length| scoped.contains(&names[..length]))
                })
                .collect::<Vec<_>>()
        }
    };

    let mut placements = HashMap::new();
    let mut rejected_placements = HashSet::new();
    let mut placement_errors = Vec::new();
    let mut place = |node: &Composed| {
        let needed = match placements.entry(ptr::from_ref(node)) {
            Entry::Vacant(vacant) if !rejected_placements.contains(vacant.key()) => Some(vacant),
            Entry::Occupied(_) | Entry::Vacant(_) => None,
        };
        needed.into_iter().for_each(|vacant| match own(node) {
            Validated::Good(placed) => _ = vacant.insert(placed),
            Validated::Fail(errors) => {
                rejected_placements.insert(*vacant.key());
                placement_errors.extend(errors);
            }
        });
    };
    chains.iter().flat_map(|(_, root, chain)| chain.iter().copied().chain([*root])).for_each(&mut place);

    let mut decoded = IndexMap::new();
    let mut shape_errors = Vec::new();
    let mut refused = |errors: NEVec<IfcError>| {
        shape_errors.extend(errors);
        None
    };
    let shapes = reached(chains.iter().map(|&(_, root, _)| root), ptr::from_ref, |node| node.children.values().map(Arc::as_ref))
        .filter_map(|node| {
            place(node);
            let indices = forms.map(|(id, decode)| {
                let value = node.attributes.get(id)?;
                let entry = decoded.entry((id, Arc::as_ptr(value)));
                let index = entry.index();
                entry.or_insert_with(|| decode(node, value).unwrap_or_else(&mut refused)).as_ref().map(|_| index)
            });
            indices.iter().any(Option::is_some).then_some((ptr::from_ref(node), indices))
        })
        .collect::<HashMap<_, _>>();
    placement_errors.extend(shape_errors);
    NEVec::try_from_vec(placement_errors).map_or(Ok(()), Err)?;

    let placed = |(inherited, inherited_alpha): &(Placement, Option<f32>), node: &Composed| {
        let (local, diffuse, opacity, material, shown) = &placements[&ptr::from_ref(node)];
        let alpha = opacity.map(NormalizedF32::get).or(*inherited_alpha);
        let color = diffuse.or(inherited.color.map(AlphaColor::discard_alpha)).map(|rgb| rgb.with_alpha(alpha.unwrap_or(1.0)));
        (Placement { world: inherited.world * local, color, material: material.clone().or_else(|| inherited.material.clone()), visible: inherited.visible && *shown }, alpha)
    };
    let origin = (Placement { world: Affine3::identity(), color: None, material: None, visible: true }, None);
    let (placed, shapes, decoded) = (&placed, &shapes, &decoded);

    Ok(chains
        .into_iter()
        .flat_map(|(scoped, root, chain)| {
            let placement = iter::chain(chain, [root]).fold(origin.clone(), |inherited, ancestor| placed(&inherited, ancestor));
            walk(
                (root, placement),
                move |(node, inherited)| node.children.iter().map(move |(name, child)| (name, (child.as_ref(), placed(&inherited, child)))),
                move |(node, (placement, _)), names| {
                    let found = shapes.get(&ptr::from_ref(*node))?;
                    let path = scoped.join(names.iter().copied());
                    let placement = placement.clone();
                    let node = *node;
                    Some(found.iter().flatten().filter_map(|&index| decoded[index].as_ref()).map(move |shape| Instance {
                        path: path.clone(),
                        node: node.path.clone(),
                        shape: shape.clone(),
                        placement: placement.clone(),
                    }))
                },
            )
            .flatten()
            .flatten()
        })
        .collect())
}

// --- [ENCODING]

pub fn shape_attribute(node: &Path, shape: &Shape) -> Result<(Box<str>, Option<Value>), IfcError> {
    match shape {
        Shape::Mesh(mesh) => Mesh { points: mesh.vertices().iter().map(Vector::to_array).collect(), face_vertex_indices: mesh.indices().as_flattened().to_vec() }.encode(node),
        Shape::Curve(curve) => {
            let mut segments = curve.segments();
            let (points, curve_vertex_counts) = curve.indices().chunk_by(|left, right| left[1] == right[0]).try_fold((Vec::new(), Vec::new()), |(mut points, mut counts), run| {
                let count = run.len() + 1;
                counts.push(u32::try_from(count).map_err(|source| IfcError::Vertices { node: node.clone(), count, source })?);
                let mut run = segments.by_ref().take(run.len()).peekable();
                points.extend(run.peek().map(|segment| segment.a.to_array()));
                points.extend(run.map(|segment| segment.b.to_array()));
                Ok::<_, IfcError>((points, counts))
            })?;
            Curves { points, curve_vertex_counts: matches!(&curve_vertex_counts, [_, _, ..]).then_some(curve_vertex_counts) }.encode(node)
        }
        Shape::Points(points) => PointArray {
            positions: points.positions.iter().map(|position| position.coords.into()).collect(),
            colors: points.colors.as_ref().map(|colors| colors.iter().map(|color| color.components).collect()),
        }
        .encode(node),
    }
}

pub fn placement_attribute(node: &Path, world: &Affine3<f64>) -> Result<(Box<str>, Option<Value>), IfcError> { Transform { transform: (*world.matrix()).into() }.encode(node) }
