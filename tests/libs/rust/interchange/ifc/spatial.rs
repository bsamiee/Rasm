use core::num::NonZero;
use core::panic::Location;
use std::assert_matches;
use std::collections::BTreeSet;

use approx::assert_abs_diff_eq;
use rasm_ifc::schemas::{ArrayRestrictions, Attribute, DataType};
use rasm_ifc::spatial::{Class, Coordinates, FlowDirection, Kind, Link, Relation, SpaceBoundary, classifications, classified, georeference, kind, network, relations};
use rasm_ifc::{IfcError, Node};
use rstest::rstest;
use serde_json::json;
use uom::si::angle::degree;
use uom::si::length::meter;

use crate::{Failure, composed, described, layer, links, node, object_schemas, path, schemas};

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
    let subject = path("e")?;
    let entity = node(subject.clone(), [(<Class as Attribute>::ID, json!({ "code": code, "uri": "https://identifier.buildingsmart.org/uri/buildingsmart/ifc/4.3" }))]);
    let model = composed(layer("sp", object_schemas([Class::ID]), vec![entity]))?;
    assert_eq!(kind(model.get(&subject)?)?, Some(want), "code `{code}`");
    Ok(())
}

#[test]
fn relations_classifications_and_georeference_extract_typed_graphs() -> Result<(), Failure> {
    let definitions = object_schemas([Class::ID, "uniclass::class", SpaceBoundary::ID, "epsg4326", "epsg32631", "epsg5703", "epsgBAD"]);
    let (building, space, wall) = (path("B")?, path("Sp")?, path("W")?);
    let class = |code| (Class::ID, json!({ "code": code, "uri": "https://example.com/ifc" }));
    let bldg = Node {
        children: links([("space", "Sp"), ("wall", "W")])?,
        ..node(building.clone(), [
            class("IfcBuilding"),
            ("uniclass::class", json!({ "code": "Co_20", "uri": "https://example.com/uni" })),
            ("epsg4326", json!({ "latitude": 51.5, "longitude": -0.1, "height": 15.0 })),
            ("epsg32631", json!({ "eastings": 500_000.0, "northings": 5_700_000.0 })),
            ("epsg5703", json!({ "height": 12.0 })),
        ])
    };
    let boundary = node(path("Bnd")?, [(SpaceBoundary::ID, json!({ "relatedelement": { "ref": wall }, "relatingspace": { "ref": space } }))]);
    let model = composed(layer("rel", definitions.clone(), vec![bldg, node(space.clone(), [class("IfcSpace")]), node(wall.clone(), [class("IfcWall")]), boundary]))?;
    let b_node = model.get(&building)?;
    let classes = classifications(b_node)?;
    assert_eq!(classes.values().map(|classification| &*classification.code).collect::<BTreeSet<_>>(), BTreeSet::from(["IfcBuilding", "Co_20"]));
    assert_eq!(classified(&model, "IfcWall")?.iter().map(|node| &node.path).collect::<Vec<_>>(), [&wall]);
    let rels = relations(&model)?;
    assert!(rels.edge_weight(&building, &space).is_some_and(|set| set.contains(&Relation::Aggregates)));
    assert!(rels.edge_weight(&building, &wall).is_some_and(|set| set.contains(&Relation::Contains)));
    assert!(rels.edge_weight(&wall, &space).is_some_and(|set| set.iter().any(|r| matches!(r, Relation::Bounds { .. }))));

    let geo = georeference(b_node)?;
    assert_eq!(geo.keys().map(|key| key.get()).collect::<BTreeSet<_>>(), BTreeSet::from([4326, 32631, 5703]));
    let g4326 = geo.get(&const { NonZero::new(4326).unwrap() }).ok_or(Location::caller())?;
    let (latitude, longitude, geographic_height) = match *g4326 {
        Coordinates::Geographic { latitude, longitude, height: geographic_height } => Ok((latitude, longitude, geographic_height)),
        Coordinates::Projected { .. } | Coordinates::Vertical { .. } => Err(Failure::Missing(Location::caller())),
    }?;
    assert_abs_diff_eq!(latitude.get::<degree>(), 51.5, epsilon = 1.0e-12);
    assert_abs_diff_eq!(longitude.get::<degree>(), -0.1, epsilon = 1.0e-12);
    assert_abs_diff_eq!(geographic_height.ok_or(Location::caller())?.get::<meter>(), 15.0, epsilon = 1.0e-12);

    let bad_path = path("BadGeo")?;
    let bad_epsg = node(bad_path.clone(), [("epsgBAD", json!({ "height": 1.0 }))]);
    let bad_model = composed(layer("bg", definitions, vec![bad_epsg]))?;
    assert_matches!(georeference(bad_model.get(&bad_path)?), Err(errors) if matches!(errors.first(), IfcError::Epsg { .. }));
    let projected = geo[&const { NonZero::new(32631).unwrap() }];
    let (eastings, northings, projected_height) = match projected {
        Coordinates::Projected { eastings, northings, height: projected_height } => Ok((eastings, northings, projected_height)),
        Coordinates::Geographic { .. } | Coordinates::Vertical { .. } => Err(Failure::Missing(Location::caller())),
    }?;
    assert_abs_diff_eq!(eastings.get::<meter>(), 500_000.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(northings.get::<meter>(), 5_700_000.0, epsilon = 1.0e-12);
    assert_eq!(projected_height, None);
    let vertical = geo[&const { NonZero::new(5703).unwrap() }];
    let vertical_height = match vertical {
        Coordinates::Vertical { height: vertical_height } => Ok(vertical_height),
        Coordinates::Geographic { .. } | Coordinates::Projected { .. } => Err(Failure::Missing(Location::caller())),
    }?;
    assert_abs_diff_eq!(vertical_height.get::<meter>(), 12.0, epsilon = 1.0e-12);
    Ok(())
}

#[rstest]
#[case::source_to_sink("SOURCE", "SINK", &[(0, 1)])]
#[case::sink_to_source("SINK", "SOURCE", &[(1, 0)])]
#[case::bidirectional("SOURCEANDSINK", "NOTDEFINED", &[(0, 1), (1, 0)])]
fn network_orients_ports_and_collapses_to_owning_equipment(#[case] from_direction: &str, #[case] to_direction: &str, #[case] expected: &[(usize, usize)]) -> Result<(), Failure> {
    let connects_to = <&str>::from(Link::ConnectsTo);
    let restrictions = Box::new(ArrayRestrictions { min: None, max: None, value: described(DataType::Object { restrictions: None }) });
    let schemas = schemas([(FlowDirection::ID, DataType::String), (connects_to, DataType::Array { restrictions })]);
    let equipment_paths = [path("A")?, path("B")?];
    let [source, sink] = equipment_paths.clone().map(Node::new);
    let first = Node { children: links([("port", "P0")])?, ..source };
    let second = Node { children: links([("port", "P1")])?, ..sink };
    let p0 = node(path("P0")?, [(FlowDirection::ID, json!(from_direction)), (connects_to, json!([{ "ref": "P1" }]))]);
    let p1 = node(path("P1")?, [(FlowDirection::ID, json!(to_direction))]);
    let model = composed(layer("network", schemas, vec![first, second, p0, p1]))?;
    let graph = network(&model)?;
    let actual = graph.all_edges().map(|(from, to, ())| (from, to)).collect::<BTreeSet<_>>();
    let expected = expected.iter().map(|&(from, to)| (&equipment_paths[from], &equipment_paths[to])).collect();
    assert_eq!(actual, expected);
    Ok(())
}
