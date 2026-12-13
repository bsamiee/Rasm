use std::assert_matches;

use approx::assert_abs_diff_eq;
use data_encoding::BASE64;
use indexmap::IndexMap;
use nalgebra::Point3;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMeshFlags;
use rasm_ifc::geometry::{Points, Shape, instances, placement_attribute, shape_attribute};
use rasm_ifc::{DataType, Fault, IfcError, Node};
use rstest::rstest;
use serde_json::json;

use crate::{Failure, Missing, composed, layer, name, obj_schema, path, schema, vd};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn geom_schemas() -> IndexMap<Box<str>, rasm_ifc::Schema> {
    IndexMap::from([
        ("usd::xformop".into(), schema(DataType::Object { restrictions: None })),
        ("usd::usdgeom::mesh".into(), schema(DataType::Object { restrictions: None })),
        ("usd::usdgeom::basiscurves".into(), schema(DataType::Object { restrictions: None })),
        ("usd::usdgeom::visibility".into(), schema(DataType::Object { restrictions: None })),
        ("points::array".into(), schema(DataType::Object { restrictions: None })),
        ("points::base64".into(), obj_schema(vec![("positions", vd(false, DataType::Blob)), ("colors", vd(true, DataType::Blob))])),
        ("pcd::base64".into(), schema(DataType::Blob)),
        (
            "bsi::ifc::presentation::diffuseColor".into(),
            schema(DataType::Array { restrictions: Box::new(rasm_ifc::ArrayRestrictions { min: Some(3), max: Some(3), value: vd(false, DataType::Real { quantity_kind: None }) }) }),
        ),
        ("bsi::ifc::presentation::opacity".into(), schema(DataType::Real { quantity_kind: None })),
        ("gltf::material".into(), schema(DataType::Object { restrictions: None })),
    ])
}

#[test]
fn usd_row_vector_transform_mesh_and_curve_are_encoded_in_wire_coordinates() -> Result<(), Failure> {
    let wire_transform = [[0.0, 1.0, 0.0, 0.0], [-1.0, 0.0, 0.0, 0.0], [0.0, 0.0, 1.0, 0.0], [10.0, 20.0, 30.0, 1.0]];
    let wire_mesh = json!({ "points": [[0.0, 0.0, 0.0], [1.0, 0.0, 0.0], [0.0, 1.0, 0.0]], "faceVertexIndices": [0, 1, 2] });
    let wire_curve = json!({ "points": [[0.0, 0.0, 0.0], [2.0, 0.0, 0.0], [2.0, 2.0, 0.0]], "curveVertexCounts": [3] });
    let mut node = Node::new(path("Box")?);
    node.attributes.extend([
        ("usd::xformop".into(), Some(json!({ "transform": wire_transform }))),
        ("usd::usdgeom::mesh".into(), Some(wire_mesh.clone())),
        ("usd::usdgeom::basiscurves".into(), Some(wire_curve)),
    ]);
    let model = composed(layer("g", geom_schemas(), vec![node]))?;
    let insts = instances(&model, None, TriMeshFlags::empty())?;
    let mesh = insts.iter().find(|instance| matches!(instance.shape, Shape::Mesh(_))).ok_or(Failure::Missing(Missing::TriangleMesh))?;
    let curve = insts.iter().find(|instance| matches!(instance.shape, Shape::Curve(_))).ok_or(Failure::Missing(Missing::Curve))?;
    assert_eq!(insts.len(), 2);
    let moved = mesh.placement.world.transform_point(&Point3::new(2.0, 3.0, 4.0));
    assert_abs_diff_eq!((moved - Point3::new(7.0, 22.0, 34.0)).norm(), 0.0, epsilon = 1.0e-12);
    let triangles = match &mesh.shape {
        Shape::Mesh(value) => Ok(value),
        Shape::Curve(_) | Shape::Points(_) => Err(Failure::Missing(Missing::Mesh)),
    }?;
    assert_eq!(triangles.vertices(), &[Vector::ZERO, Vector::new(1.0, 0.0, 0.0), Vector::new(0.0, 1.0, 0.0)]);
    assert_eq!(triangles.indices(), &[[0, 1, 2]]);
    let polyline = match &curve.shape {
        Shape::Curve(value) => Ok(value),
        Shape::Mesh(_) | Shape::Points(_) => Err(Failure::Missing(Missing::Curve)),
    }?;
    assert_eq!(polyline.vertices(), &[Vector::ZERO, Vector::new(2.0, 0.0, 0.0), Vector::new(2.0, 2.0, 0.0)]);
    assert_eq!(polyline.indices(), &[[0, 1], [1, 2]]);
    let (m_id, m_val) = shape_attribute(&path("Box")?, &mesh.shape)?;
    assert_eq!((&*m_id, serde_json::to_value(m_val)?), ("usd::usdgeom::mesh", wire_mesh));
    let (p_id, p_val) = placement_attribute(&path("Box")?, &mesh.placement.world)?;
    assert_eq!((&*p_id, serde_json::to_value(p_val)?), ("usd::xformop", json!({ "transform": wire_transform })));
    Ok(())
}

#[rstest]
#[case::typed_blob(DataType::Blob)]
#[case::untyped_base64(DataType::String)]
fn base64_points_decode_little_endian_float32_positions_and_colors(#[case] data_type: DataType) -> Result<(), Failure> {
    let positions = [1.0_f32, 2.0, 3.0, 4.0, 5.0, 6.0].into_iter().flat_map(f32::to_le_bytes).collect::<Vec<_>>();
    let colors = [1.0_f32, 0.5, 0.0, 0.0, 1.0, 0.25].into_iter().flat_map(f32::to_le_bytes).collect::<Vec<_>>();
    let mut schemas = geom_schemas();
    schemas.insert("points::base64".into(), obj_schema(vec![("positions", vd(false, data_type.clone())), ("colors", vd(true, data_type))]));
    let mut node = Node::new(path("Cloud")?);
    node.attributes.insert("points::base64".into(), Some(json!({ "positions": BASE64.encode(&positions), "colors": BASE64.encode(&colors) })));
    let model = composed(layer("b64", schemas, vec![node]))?;
    let insts = instances(&model, None, TriMeshFlags::empty())?;
    let [instance] = insts.as_array().ok_or(Failure::Missing(Missing::SinglePointsInstance))?;
    let pts = match &instance.shape {
        Shape::Points(value) => Ok(value),
        Shape::Mesh(_) | Shape::Curve(_) => Err(Failure::Missing(Missing::ShapePoints)),
    }?;
    assert_eq!(**pts, Points::Colored(vec![(Point3::new(1.0, 2.0, 3.0), color::OpaqueColor::new([1.0, 0.5, 0.0])), (Point3::new(4.0, 5.0, 6.0), color::OpaqueColor::new([0.0, 1.0, 0.25])),]));
    Ok(())
}

/// PCD v0.7 `TYPE F` stores the packed `0x00RRGGBB` word as an IEEE-754 float, and the LZF case writes one literal run (length minus one, then bytes) after the PCD size prefix
#[rstest]
#[case::ascii(pcd_rs::DataKind::Ascii, DataType::String)]
#[case::ascii_blob(pcd_rs::DataKind::Ascii, DataType::Blob)]
#[case::binary(pcd_rs::DataKind::Binary, DataType::Blob)]
#[case::lzf(pcd_rs::DataKind::BinaryCompressed, DataType::Blob)]
fn pcd_decodes_pcl_packed_float_rgb_and_coordinates(#[case] encoding: pcd_rs::DataKind, #[case] data_type: DataType) -> Result<(), Failure> {
    const HEADER: &str = "# .PCD v0.7\nVERSION 0.7\nFIELDS x y z rgb\nSIZE 4 4 4 4\nTYPE F F F F\nCOUNT 1 1 1 1\nWIDTH 1\nHEIGHT 1\nVIEWPOINT 0 0 0 1 0 0 0\nPOINTS 1\nDATA ";
    let packed = f32::from_bits(0x00FF_8040);
    let fields = [1.0_f32, 2.0, 3.0, packed];
    let raw = fields.into_iter().flat_map(f32::to_le_bytes).collect::<Vec<_>>();
    let bytes = match encoding {
        pcd_rs::DataKind::Ascii => format!("{HEADER}ascii\n1.0 2.0 3.0 {packed:e}\n").into_bytes(),
        pcd_rs::DataKind::Binary => [HEADER.as_bytes(), b"binary\n", &raw].concat(),
        pcd_rs::DataKind::BinaryCompressed => [HEADER.as_bytes(), b"binary_compressed\n", &17_u32.to_le_bytes(), &16_u32.to_le_bytes(), &[15], &raw].concat(),
    };
    let mut node = Node::new(path("Cloud")?);
    node.attributes.insert("pcd::base64".into(), Some(json!(BASE64.encode(&bytes))));
    let mut schemas = geom_schemas();
    schemas.insert("pcd::base64".into(), schema(data_type));
    let model = composed(layer("pcd", schemas, vec![node]))?;
    let insts = instances(&model, None, TriMeshFlags::empty())?;
    let [instance] = insts.as_array().ok_or(Failure::Missing(Missing::SinglePcdInstance))?;
    let pts = match &instance.shape {
        Shape::Points(value) => Ok(value),
        Shape::Mesh(_) | Shape::Curve(_) => Err(Failure::Missing(Missing::PcdPoints)),
    }?;
    let colored = match pts.as_ref() {
        Points::Colored(value) => Ok(value),
        Points::Plain(_) => Err(Failure::Missing(Missing::ColoredPcdPoints)),
    }?;
    let [(point, tint)] = colored.as_array().ok_or(Failure::Missing(Missing::SinglePcdRecord))?;
    let rgba = tint.to_rgba8();
    assert_eq!((*point, (rgba.r, rgba.g, rgba.b)), (Point3::new(1.0, 2.0, 3.0), (255, 128, 64)));
    Ok(())
}

#[rstest]
#[case::singular("usd::xformop", json!({"transform": [[0,0,0,0],[0,0,0,0],[0,0,0,0],[0,0,0,0]]}), Fault::Singular)]
#[case::partial_face("usd::usdgeom::mesh", json!({"points": [[0,0,0]], "faceVertexIndices": [0]}), Fault::Partial { count: 1 })]
#[case::out_of_range_face("usd::usdgeom::mesh", json!({"points": [[0,0,0]], "faceVertexIndices": [0,1,0]}), Fault::Face { index: 1, points: 1 })]
#[case::curve_counts("usd::usdgeom::basiscurves", json!({"points": [[0,0,0], [1,0,0]], "curveVertexCounts": [3]}), Fault::Counts { points: 2 })]
#[case::point_color_count("points::array", json!({"positions": [[0,0,0]], "colors": []}), Fault::Colors { colors: 0, points: 1 })]
#[case::point_color_range("points::array", json!({"positions": [[0,0,0]], "colors": [[1,2,0]]}), Fault::Range { value: 2.0 })]
#[case::partial_blob("points::base64", json!({"positions": "AQ=="}), Fault::Partial { count: 1 })]
fn invalid_geometry_reports_the_exact_node_attribute_and_fault(#[case] id: &str, #[case] value: serde_json::Value, #[case] want: Fault) -> Result<(), Failure> {
    let subject = path("Bad")?;
    let mut node = Node::new(subject.clone());
    node.attributes.insert(id.into(), Some(value));
    let model = composed(layer("invalid", geom_schemas(), vec![node]))?;
    let got = instances(&model, None, TriMeshFlags::empty());
    assert_matches!(got, Err(errors) if matches!(errors.first(), IfcError::Attribute { node: location, attribute, reason } if *location == subject && &**attribute == id && *reason == want));
    Ok(())
}

#[rstest]
#[case::opacity_on_child("bsi::ifc::presentation::diffuseColor", json!([1.0, 0.0, 0.0]), "bsi::ifc::presentation::opacity", json!(0.4))]
#[case::opacity_on_parent("bsi::ifc::presentation::opacity", json!(0.4), "bsi::ifc::presentation::diffuseColor", json!([1.0, 0.0, 0.0]))]
fn opacity_and_diffuse_color_inherit_independently(
    #[case] parent_id: &str,
    #[case] parent_value: serde_json::Value,
    #[case] child_id: &str,
    #[case] child_value: serde_json::Value,
) -> Result<(), Failure> {
    let mut parent = Node::new(path("Parent")?);
    parent.attributes.insert(parent_id.into(), Some(parent_value));
    parent.children.insert(name("child")?, Some(path("Child")?));
    let mut child = Node::new(path("Child")?);
    child.attributes.insert(child_id.into(), Some(child_value));
    child.attributes.insert("usd::usdgeom::mesh".into(), Some(json!({ "points": [[0.0, 0.0, 0.0], [1.0, 0.0, 0.0], [0.0, 1.0, 0.0]], "faceVertexIndices": [0, 1, 2] })));
    let model = composed(layer("op", geom_schemas(), vec![parent, child]))?;
    let insts = instances(&model, None, TriMeshFlags::empty())?;
    let [instance] = insts.as_array().ok_or(Failure::Missing(Missing::SingleChildInstance))?;
    assert_eq!(instance.path, path("Parent/child")?);
    let col = instance.placement.color.ok_or(Failure::Missing(Missing::InheritedColorWithChildOpacity))?;
    assert_abs_diff_eq!(col.components[0], 1.0, epsilon = 1.0e-6);
    assert_abs_diff_eq!(col.components[3], 0.4, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn geometry_instances_inherit_parent_placement_visibility_and_gltf_material_under_scope() -> Result<(), Failure> {
    let mut root = Node::new(path("Assembly")?);
    root.children.insert(name("part")?, Some(path("Part")?));
    root.attributes.extend([
        ("usd::xformop".into(), Some(json!({"transform": [[0,1,0,0],[-1,0,0,0],[0,0,1,0],[10,20,30,1]]}))),
        ("usd::usdgeom::visibility".into(), Some(json!({"visibility": "invisible"}))),
        (
            "gltf::material".into(),
            Some(json!({"pbrMetallicRoughness": {"baseColorFactor": [0.2,0.4,0.6,1.0], "metallicFactor": 0.75, "roughnessFactor": 0.25}, "alphaMode": "BLEND", "doubleSided": true})),
        ),
    ]);
    let mut part = Node::new(path("Part")?);
    part.attributes.extend([
        ("usd::xformop".into(), Some(json!({"transform": [[1,0,0,0],[0,1,0,0],[0,0,1,0],[2,3,4,1]]}))),
        ("usd::usdgeom::visibility".into(), Some(json!({"visibility": "inherited"}))),
        ("points::array".into(), Some(json!({"positions": [[0,0,0]]}))),
    ]);
    let model = composed(layer("assembly", geom_schemas(), vec![root, part]))?;
    let scope = [path("Assembly/part")?];
    let instances = instances(&model, Some(&scope), TriMeshFlags::empty())?;
    let [instance] = instances.as_array().ok_or(Failure::Missing(Missing::ScopedChildInstance))?;
    assert_eq!((&instance.path, &instance.node, instance.placement.visible), (&scope[0], &path("Part")?, false));
    assert_abs_diff_eq!((instance.placement.world.transform_point(&Point3::origin()) - Point3::new(7.0, 22.0, 34.0)).norm(), 0.0, epsilon = 1.0e-12);
    let material = instance.placement.material.as_deref().ok_or(Failure::Missing(Missing::InheritedMaterial))?;
    assert_eq!((material.alpha_mode, material.double_sided), (Some(rasm_ifc::geometry::AlphaMode::Blend), Some(true)));
    let pbr = material.pbr_metallic_roughness.as_ref().ok_or(Failure::Missing(Missing::PbrMaterial))?;
    assert_eq!((pbr.base_color_factor, pbr.metallic_factor, pbr.roughness_factor), (Some([0.2, 0.4, 0.6, 1.0]), Some(0.75), Some(0.25)));
    Ok(())
}
