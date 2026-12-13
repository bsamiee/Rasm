use std::assert_matches;

use approx::assert_abs_diff_eq;
use indexmap::IndexMap;
use rasm_ifc::schemas::Attribute as _;
use rasm_ifc::spatial::{Class, Coordinates, FlowDirection, Kind, Link, Relation, SpaceBoundary, classifications, classified, georeference, kind, network, relations};
use rasm_ifc::{DataType, IfcError, Node};
use rstest::rstest;
use serde_json::json;
use uom::si::angle::degree;
use uom::si::length::meter;

use crate::{Failure, Missing, composed, layer, name, path, schema};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::project("IfcProject", Kind::Project)]
#[case::site("IfcSite", Kind::Site)]
#[case::facility("IfcFacility", Kind::Facility)]
#[case::building("IfcBuilding", Kind::Building)]
#[case::bridge("IfcBridge", Kind::Bridge)]
#[case::marine("IfcMarineFacility", Kind::MarineFacility)]
#[case::railway("IfcRailway", Kind::Railway)]
#[case::road("IfcRoad", Kind::Road)]
#[case::facility_part("IfcFacilityPartCommon", Kind::FacilityPartCommon)]
#[case::storey("IfcBuildingStorey", Kind::BuildingStorey)]
#[case::bridge_part("IfcBridgePart", Kind::BridgePart)]
#[case::marine_part("IfcMarinePart", Kind::MarinePart)]
#[case::railway_part("IfcRailwayPart", Kind::RailwayPart)]
#[case::road_part("IfcRoadPart", Kind::RoadPart)]
#[case::space("IfcSpace", Kind::Space)]
#[case::spatial_zone("IfcSpatialZone", Kind::SpatialZone)]
#[case::external_spatial("IfcExternalSpatialElement", Kind::ExternalSpatialElement)]
#[case::with_predefined_suffix("IfcBuildingStorey_ELEMENT", Kind::BuildingStorey)]
fn all_17_spatial_kinds_parse_from_ifc_class_code(#[case] code: &str, #[case] want: Kind) -> Result<(), Failure> {
    let definitions = IndexMap::from([(Class::ID.into(), schema(DataType::Object { restrictions: None }))]);
    let mut node = Node::new(path("e")?);
    node.attributes.insert(Class::ID.into(), Some(json!({ "code": code, "uri": "https://identifier.buildingsmart.org/uri/buildingsmart/ifc/4.3" })));
    let model = composed(layer("sp", definitions, vec![node]))?;
    assert_eq!(kind(model.get(&path("e")?)?)?, Some(want), "code `{code}`");
    Ok(())
}

#[test]
fn relations_classifications_and_georeference_extract_typed_graphs() -> Result<(), Failure> {
    let definitions = IndexMap::from([
        (Class::ID.into(), schema(DataType::Object { restrictions: None })),
        ("uniclass::class".into(), schema(DataType::Object { restrictions: None })),
        (SpaceBoundary::ID.into(), schema(DataType::Object { restrictions: None })),
        ("epsg4326".into(), schema(DataType::Object { restrictions: None })),
        ("epsg32631".into(), schema(DataType::Object { restrictions: None })),
        ("epsg5703".into(), schema(DataType::Object { restrictions: None })),
        ("epsgBAD".into(), schema(DataType::Object { restrictions: None })),
    ]);
    let mut bldg = Node::new(path("B")?);
    bldg.attributes.insert(Class::ID.into(), Some(json!({ "code": "IfcBuilding", "uri": "https://example.com/ifc" })));
    bldg.attributes.insert("uniclass::class".into(), Some(json!({ "code": "Co_20", "uri": "https://example.com/uni" })));
    bldg.attributes.insert("epsg4326".into(), Some(json!({ "latitude": 51.5, "longitude": -0.1, "height": 15.0 })));
    bldg.attributes.insert("epsg32631".into(), Some(json!({ "eastings": 500_000.0, "northings": 5_700_000.0 })));
    bldg.attributes.insert("epsg5703".into(), Some(json!({ "height": 12.0 })));
    bldg.children.insert(name("space")?, Some(path("Sp")?));
    bldg.children.insert(name("wall")?, Some(path("W")?));

    let mut sp = Node::new(path("Sp")?);
    sp.attributes.insert(Class::ID.into(), Some(json!({ "code": "IfcSpace", "uri": "https://example.com/ifc" })));
    let mut wall = Node::new(path("W")?);
    wall.attributes.insert(Class::ID.into(), Some(json!({ "code": "IfcWall", "uri": "https://example.com/ifc" })));
    let mut bnd = Node::new(path("Bnd")?);
    bnd.attributes.insert(SpaceBoundary::ID.into(), Some(json!({ "relatedelement": { "ref": "W" }, "relatingspace": { "ref": "Sp" } })));

    let model = composed(layer("rel", definitions.clone(), vec![bldg, sp, wall, bnd]))?;
    let b_node = model.get(&path("B")?)?;
    let classes = classifications(b_node)?;
    assert_eq!(classes.values().map(|class| &*class.code).collect::<std::collections::BTreeSet<_>>(), std::collections::BTreeSet::from(["IfcBuilding", "Co_20"]));
    assert_eq!(classified(&model, "IfcWall")?.iter().map(|node| &node.path).collect::<Vec<_>>(), [&path("W")?]);
    let rels = relations(&model)?;
    let bp = path("B")?;
    let spp = path("Sp")?;
    let wp = path("W")?;
    assert!(rels.edge_weight(&bp, &spp).is_some_and(|set| set.contains(&Relation::Aggregates)));
    assert!(rels.edge_weight(&bp, &wp).is_some_and(|set| set.contains(&Relation::Contains)));
    assert!(rels.edge_weight(&wp, &spp).is_some_and(|set| set.iter().any(|r| matches!(r, Relation::Bounds { .. }))));

    let geo = georeference(b_node)?;
    assert_eq!(geo.keys().map(|key| key.get()).collect::<std::collections::BTreeSet<_>>(), std::collections::BTreeSet::from([4326, 32631, 5703]));
    let g4326 = geo.get(&const { core::num::NonZero::new(4326).unwrap() }).ok_or(Failure::Missing(Missing::Epsg4326))?;
    let (latitude, longitude, geographic_height) = match *g4326 {
        Coordinates::Geographic { latitude, longitude, height: geographic_height } => Ok((latitude, longitude, geographic_height)),
        Coordinates::Projected { .. } | Coordinates::Vertical { .. } => Err(Failure::Missing(Missing::Geographic)),
    }?;
    assert_abs_diff_eq!(latitude.get::<degree>(), 51.5, epsilon = 1.0e-12);
    assert_abs_diff_eq!(longitude.get::<degree>(), -0.1, epsilon = 1.0e-12);
    assert_abs_diff_eq!(geographic_height.ok_or(Failure::Missing(Missing::Height))?.get::<meter>(), 15.0, epsilon = 1.0e-12);

    let mut bad_epsg = Node::new(path("BadGeo")?);
    bad_epsg.attributes.insert("epsgBAD".into(), Some(json!({ "height": 1.0 })));
    let bad_model = composed(layer("bg", definitions, vec![bad_epsg]))?;
    assert_matches!(georeference(bad_model.get(&path("BadGeo")?)?), Err(errors) if matches!(errors.first(), IfcError::Epsg { .. }));
    let projected = geo[&const { core::num::NonZero::new(32631).unwrap() }];
    let (eastings, northings, projected_height) = match projected {
        Coordinates::Projected { eastings, northings, height: projected_height } => Ok((eastings, northings, projected_height)),
        Coordinates::Geographic { .. } | Coordinates::Vertical { .. } => Err(Failure::Missing(Missing::ProjectedCoordinates)),
    }?;
    assert_abs_diff_eq!(eastings.get::<meter>(), 500_000.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(northings.get::<meter>(), 5_700_000.0, epsilon = 1.0e-12);
    assert_eq!(projected_height, None);
    let vertical = geo[&const { core::num::NonZero::new(5703).unwrap() }];
    let vertical_height = match vertical {
        Coordinates::Vertical { height: vertical_height } => Ok(vertical_height),
        Coordinates::Geographic { .. } | Coordinates::Projected { .. } => Err(Failure::Missing(Missing::VerticalCoordinate)),
    }?;
    assert_abs_diff_eq!(vertical_height.get::<meter>(), 12.0, epsilon = 1.0e-12);
    Ok(())
}

#[rstest]
#[case::source_to_sink("SOURCE", "SINK", &[(0, 1)])]
#[case::sink_to_source("SINK", "SOURCE", &[(1, 0)])]
#[case::bidirectional("SOURCEANDSINK", "NOTDEFINED", &[(0, 1), (1, 0)])]
fn network_orients_ports_and_collapses_to_owning_equipment(#[case] from_direction: &str, #[case] to_direction: &str, #[case] expected: &[(usize, usize)]) -> Result<(), Failure> {
    let schemas = IndexMap::from([
        (FlowDirection::ID.into(), schema(DataType::String)),
        (
            <&str>::from(Link::ConnectsTo).into(),
            schema(DataType::Array { restrictions: Box::new(rasm_ifc::ArrayRestrictions { min: None, max: None, value: crate::vd(false, DataType::Object { restrictions: None }) }) }),
        ),
    ]);
    let equipment_paths = [path("A")?, path("B")?];
    let mut equipment = equipment_paths.clone().map(Node::new);
    equipment[0].children.insert(name("port")?, Some(path("P0")?));
    equipment[1].children.insert(name("port")?, Some(path("P1")?));
    let mut p0 = Node::new(path("P0")?);
    p0.attributes.insert(FlowDirection::ID.into(), Some(json!(from_direction)));
    p0.attributes.insert(<&str>::from(Link::ConnectsTo).into(), Some(json!([{ "ref": "P1" }])));
    let mut p1 = Node::new(path("P1")?);
    p1.attributes.insert(FlowDirection::ID.into(), Some(json!(to_direction)));
    let model = composed(layer("network", schemas, equipment.into_iter().chain([p0, p1]).collect()))?;
    let graph = network(&model)?;
    let actual = graph.all_edges().map(|(from, to, ())| (from, to)).collect::<std::collections::BTreeSet<_>>();
    let expected = expected.iter().map(|&(from, to)| (&equipment_paths[from], &equipment_paths[to])).collect();
    assert_eq!(actual, expected);
    Ok(())
}
