use core::iter;
use std::collections::HashMap;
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

use crate::schemas::{Attribute, attribute, encoded};
use crate::{Composed, Fault, IfcError, Model, Path, Value, distinct};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum VisibilityToken {
    Inherited,
    Invisible,
}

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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "UPPERCASE")]
pub enum AlphaMode {
    Opaque,
    Mask,
    Blend,
}

// --- [MODELS] --------------------------------------------------------------------------

// --- [INSTANCES]

#[derive(Debug, Clone, PartialEq)]
pub enum Points {
    Plain(Vec<Point3<f64>>),
    Colored(Vec<(Point3<f64>, OpaqueColor<Srgb>)>),
}

#[derive(Debug, Clone)]
pub enum Shape {
    Mesh(Arc<TriMesh>),
    Curve(Arc<Polyline>),
    Points(Arc<Points>),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Placement {
    pub world: Affine3<f64>,
    pub color: Option<AlphaColor<Srgb>>,
    pub material: Option<Arc<Material>>,
    pub visible: bool,
}

#[derive(Debug, Clone)]
pub struct Instance {
    pub path: Path,
    pub node: Path,
    pub shape: Shape,
    pub placement: Placement,
}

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

impl Attribute for Material {
    const ID: &'static str = "gltf::material";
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

// --- [ATTRIBUTES]

#[derive(Serialize, Deserialize)]
struct Transform {
    transform: [[f64; 4]; 4],
}

impl Attribute for Transform {
    const ID: &'static str = "usd::xformop";
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Mesh {
    points: Vec<[f64; 3]>,
    face_vertex_indices: Vec<u32>,
}

impl Attribute for Mesh {
    const ID: &'static str = "usd::usdgeom::mesh";
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Curves {
    points: Vec<[f64; 3]>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    curve_vertex_counts: Option<Vec<u32>>,
}

impl Attribute for Curves {
    const ID: &'static str = "usd::usdgeom::basiscurves";
}

#[derive(Deserialize)]
struct Visibility {
    visibility: VisibilityToken,
}

impl Attribute for Visibility {
    const ID: &'static str = "usd::usdgeom::visibility";
}

#[derive(Serialize, Deserialize)]
struct PointArray {
    positions: Vec<[f64; 3]>,
    #[serde(skip_serializing_if = "Option::is_none")]
    colors: Option<Vec<[f32; 3]>>,
}

impl Attribute for PointArray {
    const ID: &'static str = "points::array";
}

struct BlobBytes;

impl<'de> DeserializeAs<'de, Vec<u8>> for BlobBytes {
    fn deserialize_as<D>(deserializer: D) -> Result<Vec<u8>, D::Error>
    where D: Deserializer<'de> {
        struct BlobVisitor;
        impl Visitor<'_> for BlobVisitor {
            type Value = Vec<u8>;

            fn expecting(&self, formatter: &mut core::fmt::Formatter<'_>) -> core::fmt::Result { formatter.write_str("raw bytes or a base64 string") }

            fn visit_bytes<E>(self, v: &[u8]) -> Result<Self::Value, E>
            where E: de::Error {
                Ok(v.to_vec())
            }

            fn visit_byte_buf<E>(self, v: Vec<u8>) -> Result<Self::Value, E>
            where E: de::Error {
                Ok(v)
            }

            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E>
            where E: de::Error {
                <Base64 as DeserializeAs<'_, Vec<u8>>>::deserialize_as(v.into_deserializer())
            }
        }
        deserializer.deserialize_any(BlobVisitor)
    }
}

#[serde_as]
#[derive(Deserialize)]
struct PointBase64 {
    #[serde_as(as = "BlobBytes")]
    positions: Vec<u8>,
    #[serde_as(as = "Option<BlobBytes>")]
    colors: Option<Vec<u8>>,
}

impl Attribute for PointBase64 {
    const ID: &'static str = "points::base64";
}

#[cfg(feature = "pcd")]
#[serde_as]
#[derive(Deserialize)]
struct PointCloud(#[serde_as(as = "BlobBytes")] Vec<u8>);

#[cfg(feature = "pcd")]
impl Attribute for PointCloud {
    const ID: &'static str = "pcd::base64";
}

#[derive(Deserialize)]
struct DiffuseColor([NormalizedF32; 3]);

impl Attribute for DiffuseColor {
    const ID: &'static str = "bsi::ifc::presentation::diffuseColor";
}

#[derive(Deserialize)]
struct Opacity(NormalizedF32);

impl Attribute for Opacity {
    const ID: &'static str = "bsi::ifc::presentation::opacity";
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

pub fn instances(model: &Model, scope: Option<&[Path]>, flags: TriMeshFlags) -> Result<Vec<Instance>, NEVec<IfcError>> {
    type Decode<'form> = &'form dyn Fn(&Composed) -> Validated<Option<Shape>, IfcError>;
    fn form<T>(node: &Composed, shape: impl FnOnce(T) -> Validated<Option<Shape>, IfcError>) -> Validated<Option<Shape>, IfcError>
    where T: Attribute {
        attribute::<T>(node).map_or_else(Validated::fail, |record| record.map_or(Validated::Good(None), shape))
    }
    let cloud = |node: &Composed, id: &str, positions: Vec<Point3<f64>>, colors: Option<Vec<[f32; 3]>>| -> Result<Option<Shape>, IfcError> {
        let refused = |reason| IfcError::Attribute { node: node.path.clone(), attribute: id.into(), reason };
        match colors {
            _ if positions.is_empty() => Ok(None),
            None => Ok(Some(Shape::Points(Arc::new(Points::Plain(positions))))),
            Some(colors) if colors.len() != positions.len() => Err(refused(Fault::Colors { colors: colors.len(), points: positions.len() })),
            Some(colors) => colors.as_flattened().iter().find(|component| !(0.0..=1.0).contains(*component)).map_or_else(
                || Ok(Some(Shape::Points(Arc::new(Points::Colored(iter::zip(positions, colors.iter().copied().map(OpaqueColor::new)).collect()))))),
                |&outside| Err(refused(Fault::Range { value: f64::from(outside) })),
            ),
        }
    };
    let triples = |node: &Composed, bytes: &[u8]| -> Result<Vec<[f32; 3]>, IfcError> {
        let refused = |reason| IfcError::Attribute { node: node.path.clone(), attribute: PointBase64::ID.into(), reason };
        let (words, []) = bytes.as_chunks::<4>() else { return Err(refused(Fault::Partial { count: bytes.len() })) };
        let (vectors, []) = words.as_chunks::<3>() else { return Err(refused(Fault::Partial { count: words.len() })) };
        vectors
            .iter()
            .map(|vector| vector.map(f32::from_le_bytes))
            .map(|triple| triple.iter().find(|component| !component.is_finite()).map_or(Ok(triple), |&outside| Err(refused(Fault::Range { value: f64::from(outside) }))))
            .try_collect::<Vec<_>>()
    };
    #[cfg(feature = "pcd")]
    let point_cloud = |node: &Composed| {
        form::<PointCloud>(node, |PointCloud(bytes)| {
            let failed = |source| IfcError::Cloud { node: node.path.clone(), source };
            let absent = |field| IfcError::Attribute { node: node.path.clone(), attribute: PointCloud::ID.into(), reason: Fault::Column(field) };
            let reader = match DynReader::from_bytes(&bytes) {
                Ok(reader) => reader,
                Err(source) => return Validated::fail(failed(source)),
            };
            let located = |field: Column| reader.meta().field_defs.iter().position(|definition| definition.name == <&str>::from(field)).map(|index| (field, index));
            let column = |field: Column| Validated::from(located(field).ok_or_else(|| absent(field)));
            let rgb = located(Column::Rgb);
            let coordinate = |fields: &[Field], (name, index): (Column, usize)| {
                Validated::from(fields.get(index).and_then(|field| field.to_value::<f32>().map(f64::from).or_else(|| field.to_value::<f64>())).ok_or_else(|| absent(name)))
            };
            let color = |field: &Field| {
                let Rgb { r, g, b } = Rgb::from_packed(field.to_value::<f32>().or_else(|| field.to_value::<u32>().map(f32::from_bits))?);
                Some(OpaqueColor::<Srgb>::from_rgb8(r, g, b).components)
            };
            let point = |DynRecord(fields): DynRecord, [x, y, z]: [(Column, usize); 3]| {
                let tint = Validated::from(rgb.map(|(name, index)| fields.get(index).and_then(color).ok_or_else(|| absent(name))).transpose());
                coordinate(&fields, x).map4(coordinate(&fields, y), coordinate(&fields, z), tint, |east, north, up, shade| (Point3::new(east, north, up), shade))
            };
            column(Column::East).map3(column(Column::North), column(Column::Up), |x, y, z| [x, y, z]).ok().map_or_else(Validated::Fail, |axes| {
                let records = reader.map(|record| record.map_err(failed).map_or_else(Validated::fail, |fields| point(fields, axes))).collect::<Validated<(Vec<_>, Vec<_>), _>>();
                records.ok().map_or_else(Validated::Fail, |(positions, colors)| Validated::from(cloud(node, PointCloud::ID, positions, colors.into_iter().collect())))
            })
        })
    };
    let forms: [(&str, Decode<'_>); 4] = [
        (Mesh::ID, &|node: &Composed| {
            form::<Mesh>(node, |Mesh { points, face_vertex_indices }| {
                let refused = |reason| IfcError::Attribute { node: node.path.clone(), attribute: Mesh::ID.into(), reason };
                let (_, []) = face_vertex_indices.as_chunks::<3>() else { return Validated::fail(refused(Fault::Partial { count: face_vertex_indices.len() })) };
                if let Some(&index) = face_vertex_indices.iter().find(|index| !usize::try_from(**index).is_ok_and(|vertex| vertex < points.len())) {
                    return Validated::fail(refused(Fault::Face { index, points: points.len() }));
                }
                match &face_vertex_indices {
                    [] => Validated::Good(None),
                    [_, ..] => Validated::from(
                        TriMesh::new(points.into_iter().map(Vector::from_array).collect(), face_vertex_indices.into_chunks::<3>())
                            .and_then(|mut mesh| mesh.set_flags(flags).map_err(TriMeshBuilderError::TopologyError).map(|()| Some(Shape::Mesh(Arc::new(mesh)))))
                            .map_err(|source| IfcError::Mesh { node: node.path.clone(), source }),
                    ),
                }
            })
        }),
        (Curves::ID, &|node: &Composed| {
            form::<Curves>(node, |Curves { points, curve_vertex_counts }| {
                let vertices = points.into_iter().map(Vector::from_array).collect::<Vec<_>>();
                let indices = match curve_vertex_counts {
                    None => None,
                    Some(counts)
                        if counts.iter().try_fold(0_u32, |stated, &count| stated.checked_add(count)).is_some_and(|stated| usize::try_from(stated).is_ok_and(|stated| stated == vertices.len())) =>
                        Some(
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
                        ),
                    Some(_) => return Validated::fail(IfcError::Attribute { node: node.path.clone(), attribute: Curves::ID.into(), reason: Fault::Counts { points: vertices.len() } }),
                };
                Validated::Good(indices.as_ref().map_or(vertices.len() > 1, |segments| !segments.is_empty()).then(|| Shape::Curve(Arc::new(Polyline::new(vertices, indices)))))
            })
        }),
        (PointArray::ID, &|node: &Composed| {
            form::<PointArray>(node, |PointArray { positions, colors }| Validated::from(cloud(node, PointArray::ID, positions.into_iter().map(Point3::from).collect(), colors)))
        }),
        (PointBase64::ID, &|node: &Composed| {
            form::<PointBase64>(node, |PointBase64 { positions: position_bytes, colors: color_bytes }| {
                let decoded = Validated::from(triples(node, &position_bytes))
                    .map2(Validated::from(color_bytes.as_deref().map(|colors| triples(node, colors)).transpose()), |positions, colors| (positions, colors));
                decoded.ok().map_or_else(Validated::Fail, |(positions, colors)| {
                    Validated::from(cloud(node, PointBase64::ID, positions.into_iter().map(|position| Point3::from(position.map(f64::from))).collect(), colors))
                })
            })
        }),
    ];
    let forms = iter::chain(
        forms,
        cfg_select! {
            feature = "pcd" => Some((PointCloud::ID, &point_cloud as Decode<'_>)),
            _ => None,
        },
    )
    .collect::<Vec<_>>();
    let own = |node: &Composed| {
        let local = attribute::<Transform>(node).and_then(|record| {
            record.map_or_else(
                || Ok(Affine3::identity()),
                |Transform { transform }| {
                    nalgebra::try_convert::<Matrix4<f64>, Affine3<f64>>(Matrix4::from(transform)).ok_or_else(|| IfcError::Attribute {
                        node: node.path.clone(),
                        attribute: Transform::ID.into(),
                        reason: Fault::Singular,
                    })
                },
            )
        });
        let color = attribute::<DiffuseColor>(node).and_then(|diffuse| {
            attribute::<Opacity>(node)
                .map(|opacity| (diffuse.map(|DiffuseColor(components)| OpaqueColor::<Srgb>::new(components.map(NormalizedF32::get))), opacity.map(|Opacity(alpha)| alpha)))
        });
        let shown = attribute::<Visibility>(node).map(|record| record.is_none_or(|Visibility { visibility }| matches!(visibility, VisibilityToken::Inherited)));
        Validated::from(local).map4(Validated::from(color), Validated::from(attribute::<Material>(node)), Validated::from(shown), |local, (diffuse, opacity), material, shown| {
            (local, diffuse, opacity, material.map(Arc::new), shown)
        })
    };
    let chains = match scope {
        None => model.roots.iter().map(|root| Ok((root.path.clone(), Vec::from([root])))).collect::<Validated<Vec<_>, IfcError>>(),
        Some(paths) => paths
            .iter()
            .map(|path| {
                let (head, names) = path.0.split_first();
                model
                    .heads
                    .get(head)
                    .and_then(|first| {
                        names.iter().try_fold(Vec::from([first]), |mut chain, name| {
                            let node = chain.last().copied()?.children.get(name)?;
                            chain.push(node);
                            Some(chain)
                        })
                    })
                    .map(|chain| (path.clone(), chain))
                    .ok_or_else(|| IfcError::Missing { path: path.clone() })
            })
            .collect(),
    };
    let chains = chains.ok()?;
    let subtrees = distinct(chains.iter().filter_map(|(_, chain)| chain.last().copied())).collect::<Vec<_>>();
    let placements = chains
        .iter()
        .flat_map(|(_, chain)| chain.iter().copied())
        .chain(subtrees.iter().copied())
        .map(|node| (Arc::as_ptr(node), node))
        .collect::<IndexMap<_, _>>()
        .into_iter()
        .map(|(definition, node)| own(node).map(|own| (definition, own)))
        .collect::<Validated<HashMap<_, _>, _>>();
    let shapes = subtrees
        .iter()
        .copied()
        .flat_map(|node| forms.iter().filter_map(move |&(id, decode)| node.attributes.get(id).map(|value| (Arc::as_ptr(value), (node, decode)))))
        .collect::<IndexMap<_, _>>()
        .into_iter()
        .map(|(value, (node, decode))| decode(node).map(|shape| (value, shape)))
        .collect::<Validated<HashMap<_, _>, _>>();
    let (placements, shapes) = placements.map2(shapes, |placements, shapes| (placements, shapes)).ok()?;
    let placed = |(inherited, inherited_alpha): &(Placement, Option<f32>), node: &Arc<Composed>| {
        let (local, diffuse, opacity, material, shown) = &placements[&Arc::as_ptr(node)];
        let alpha = opacity.map(NormalizedF32::get).or(*inherited_alpha);
        let color = diffuse.or(inherited.color.map(AlphaColor::discard_alpha)).map(|rgb| rgb.with_alpha(alpha.unwrap_or(1.0)));
        (Placement { world: inherited.world * local, color, material: material.clone().or_else(|| inherited.material.clone()), visible: inherited.visible && *shown }, alpha)
    };
    let origin = (Placement { world: Affine3::identity(), color: None, material: None, visible: true }, None);
    let (placed, shapes, forms) = (&placed, &shapes, &forms);
    Ok(chains
        .into_iter()
        .flat_map(|(scoped, chain)| {
            let start = chain.last().copied().map(|node| (scoped, node, chain.iter().copied().fold(origin.clone(), |inherited, ancestor| placed(&inherited, ancestor))));
            gen move {
                let mut pending = start.into_iter().collect::<Vec<_>>();
                while let Some((path, node, placement)) = pending.pop() {
                    pending.extend(node.children.iter().rev().map(|(name, child)| (path.child(name.clone()), child, placed(&placement, child))));
                    yield (path, node, placement);
                }
            }
        })
        .flat_map(|(path, node, (placement, _))| {
            forms.iter().filter_map(move |&(id, _)| node.attributes.get(id).and_then(|value| shapes[&Arc::as_ptr(value)].clone())).map(move |shape| Instance {
                path: path.clone(),
                node: node.path.clone(),
                shape,
                placement: placement.clone(),
            })
        })
        .collect())
}

// --- [ENCODING]

pub fn shape_attribute(node: &Path, shape: &Shape) -> Result<(Box<str>, Option<Value>), IfcError> {
    match shape {
        Shape::Mesh(mesh) => encoded(node, &Mesh { points: mesh.vertices().iter().map(Vector::to_array).collect(), face_vertex_indices: mesh.indices().as_flattened().to_vec() }),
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
            encoded(node, &Curves { points, curve_vertex_counts: matches!(&curve_vertex_counts, [_, _, ..]).then_some(curve_vertex_counts) })
        }
        Shape::Points(points) => encoded(
            node,
            &match points {
                Points::Plain(positions) => PointArray { positions: positions.iter().map(|position| position.coords.into()).collect(), colors: None },
                Points::Colored(colored) =>
                    PointArray { positions: colored.iter().map(|(position, _)| position.coords.into()).collect(), colors: Some(colored.iter().map(|(_, color)| color.components).collect()) },
            },
        ),
    }
}

pub fn placement_attribute(node: &Path, world: &Affine3<f64>) -> Result<(Box<str>, Option<Value>), IfcError> { encoded(node, &Transform { transform: (*world.matrix()).into() }) }
