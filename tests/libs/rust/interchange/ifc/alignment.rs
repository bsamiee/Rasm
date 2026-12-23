use core::f64::consts::{FRAC_1_SQRT_2, FRAC_PI_2, TAU};
use core::num::NonZero;
use core::panic::Location;
use std::assert_matches;

use approx::assert_abs_diff_eq;
use gauss_quad::GaussLegendre;
use nalgebra::{Point3, Vector3};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, property_test};
use rasm_ifc::alignment::{Alignment, Evaluation, LinearReference};
use rasm_ifc::schemas::{DataType, STATION};
use rasm_ifc::{Fault, IfcError, Node};
use rstest::rstest;
use serde_json::{Value, json};
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::{Failure, composed, layer, meters, node, objects, path, schemas};

// --- [FIXTURES] ------------------------------------------------------------------------

fn build_alignment(
    horizontal: impl IntoIterator<Item = Value>,
    vertical: impl IntoIterator<Item = Value>,
    cant: impl IntoIterator<Item = Value>,
    evaluation: &Evaluation,
) -> Result<(Alignment, Vec<IfcError>), Failure> {
    let root_path = path("Align")?;
    let layout_id = "bsi::ifc::alignment";
    let layouts = [
        ("H", "bsi::ifc::alignmenthorizontalsegment", horizontal.into_iter().collect::<Vec<_>>()),
        ("V", "bsi::ifc::alignmentverticalsegment", vertical.into_iter().collect()),
        ("C", "bsi::ifc::alignmentcantsegment", cant.into_iter().collect()),
    ];
    let definitions =
        schemas(objects(core::iter::once(layout_id).chain(layouts.iter().map(|&(_, id, _)| id))).chain([(STATION.id, DataType::Real { quantity_kind: Some(rasm_ifc::QuantityKind::Length) })]));
    let layouts = layouts
        .into_iter()
        .filter(|(_, _, segments)| !segments.is_empty())
        .map(|(label, id, segments)| {
            let segments = segments.into_iter().enumerate().map(|(index, segment)| path(&format!("{label}_{index}")).map(|at| node(at, [(id, segment)]))).collect::<Result<Vec<_>, _>>()?;
            let references = segments.iter().map(|segment| json!({ "ref": segment.path })).collect::<Vec<_>>();
            let layout = node(path(label)?, [(layout_id, json!({ "segments": references }))]);
            Ok::<_, Failure>((layout, segments))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let root = Node { children: layouts.iter().map(|(layout, _)| (layout.path.head().clone(), Some(layout.path.clone()))).collect(), ..Node::new(root_path.clone()) };
    let nodes = layouts.into_iter().flat_map(|(layout, nodes)| nodes.into_iter().chain([layout])).chain([root]).collect();
    let model = composed(layer("aln", definitions, nodes))?;
    Alignment::new(&model, &root_path, evaluation).map_err(Failure::from)
}

fn horizontal(geometry: &str, length: f64, start: [f64; 2], direction: f64, [start_radius, end_radius]: [f64; 2]) -> Value {
    json!({ "StartPoint": start, "StartDirection": direction, "StartRadiusOfCurvature": start_radius, "EndRadiusOfCurvature": end_radius, "SegmentLength": length, "GeometryType": geometry })
}

fn vertical(geometry: &str, length: f64, height: f64, [start_gradient, end_gradient]: [f64; 2]) -> Value {
    json!({ "StartDistAlong": 0.0, "HorizontalLength": length, "StartHeight": height, "StartGradient": start_gradient, "EndGradient": end_gradient, "GeometryType": geometry })
}

fn cant(geometry: &str, length: f64, [start_left, end_left]: [f64; 2]) -> Value {
    json!({ "StartDistAlong": 0.0, "HorizontalLength": length, "StartCantLeft": start_left, "StartCantRight": 0.0, "EndCantLeft": end_left, "EndCantRight": 0.0, "GeometryType": geometry })
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [STATION_FRAMES]

#[test]
fn horizontal_circular_arc_clothoid_and_vertical_parabola_match_analytical_oracles() -> Result<(), Failure> {
    let radius = 100.0;
    let arc_len = radius * FRAC_PI_2;
    let (arc, errs) = build_alignment([horizontal("CIRCULARARC", arc_len, [0.0; 2], 0.0, [radius; 2])], Some(vertical("PARABOLICARC", arc_len, 10.0, [0.02, -0.02])), None, &Evaluation { .. })?;
    assert!(errs.is_empty());
    let end = arc.station(Length::new::<meter>(arc_len)).ok_or(Location::caller())?;
    assert_abs_diff_eq!(end.translation.x, radius, epsilon = 1.0e-9);
    assert_abs_diff_eq!(end.translation.y, radius, epsilon = 1.0e-9);
    assert_abs_diff_eq!(end.translation.z, 10.0, epsilon = 1.0e-9);
    let mid = arc.station(Length::new::<meter>(arc_len * 0.5)).ok_or(Location::caller())?;
    let expected_mid_z = 0.005_f64.mul_add(arc_len, 10.0);
    assert_abs_diff_eq!(mid.translation.z, expected_mid_z, epsilon = 1.0e-9);

    let l_cloth = 80.0;
    let r_end = 200.0;
    let (cloth, errs_c) = build_alignment([horizontal("CLOTHOID", l_cloth, [0.0; 2], 0.0, [0.0, r_end])], None, None, &Evaluation { .. })?;
    assert!(errs_c.is_empty());
    let gl = GaussLegendre::new(const { NonZero::new(32).unwrap() });
    let want_x = gl.integrate(0.0, l_cloth, |station| (station * station / (2.0 * r_end * l_cloth)).cos());
    let want_y = gl.integrate(0.0, l_cloth, |station| (station * station / (2.0 * r_end * l_cloth)).sin());
    let got_end = cloth.station(Length::new::<meter>(l_cloth)).ok_or(Location::caller())?;
    assert_abs_diff_eq!(got_end.translation.x, want_x, epsilon = 1.0e-10);
    assert_abs_diff_eq!(got_end.translation.y, want_y, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn cubic_horizontal_segment_and_vertical_circular_arc_match_coordinate_equations() -> Result<(), Failure> {
    let (length, terminal_radius) = (80.0, 200.0);
    let (alignment, errors) = build_alignment([horizontal("CUBIC", length, [0.0; 2], 0.0, [0.0, terminal_radius])], Some(vertical("CIRCULARARC", length, 0.0, [0.0, 0.2])), None, &Evaluation { .. })?;
    assert!(errors.is_empty(), "valid cubic and vertical arc returned errors");
    let vertical_radius = length / 0.2_f64.atan().sin();
    let end = alignment.station(Length::new::<meter>(length)).ok_or(Location::caller())?;
    assert_abs_diff_eq!(end.translation.x, length, epsilon = 1.0e-12);
    assert_abs_diff_eq!(end.translation.y, length.powi(2) / (6.0 * terminal_radius), epsilon = 1.0e-12);
    assert_abs_diff_eq!(end.translation.z, vertical_radius - vertical_radius.mul_add(vertical_radius, -length.powi(2)).sqrt(), epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::clothoid("CLOTHOID", 0.25)]
#[case::helmert("HELMERTCURVE", 0.125)]
#[case::bloss("BLOSSCURVE", 5.0 / 32.0)]
#[case::cosine("COSINECURVE", (1.0 - FRAC_1_SQRT_2) / 2.0)]
#[case::sine("SINECURVE", 0.25 - TAU.recip())]
#[case::viennese("VIENNESEBEND", 289.0 / 4096.0)]
fn horizontal_transitions_have_their_published_quarter_station_curvature_and_continuous_end_tangents(#[case] geometry: &str, #[case] progress: f64) -> Result<(), Failure> {
    let (length, radius) = (80.0, 200.0);
    let mut transition = horizontal(geometry, length, [0.0; 2], 0.0, [0.0, radius]);
    transition["GravityCenterLineHeight"] = json!(0.0);
    let (alignment, errors) = build_alignment([transition], None, None, &Evaluation { .. })?;
    assert!(errors.is_empty(), "valid transition returned errors");
    let heading = |station| alignment.station(Length::new::<meter>(station)).map(|frame| frame.rotation.euler_angles().2).ok_or(Failure::Missing(Location::caller()));
    let step = 0.001;
    let quarter = length / 4.0;
    assert_abs_diff_eq!(heading(0.0)?, 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(heading(length)?, length / (2.0 * radius), epsilon = 1.0e-12);
    assert_abs_diff_eq!((heading(step)? - heading(0.0)?) / step, 0.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!((heading(quarter + step)? - heading(quarter - step)?) / (2.0 * step), progress / radius, epsilon = 1.0e-8);
    assert_abs_diff_eq!((heading(length)? - heading(length - step)?) / step, radius.recip(), epsilon = 1.0e-7);
    Ok(())
}

#[test]
fn negative_segment_length_does_not_corrupt_subsequent_horizontal_stations() -> Result<(), Failure> {
    let (aln, errs) = build_alignment([(0.0, 10.0), (10.0, -5.0), (10.0, 20.0)].map(|(x, length)| horizontal("LINE", length, [x, 0.0], 0.0, [0.0; 2])), None, None, &Evaluation { .. })?;
    assert_eq!(errs.len(), 1);
    assert_matches!(
        &errs[0],
        IfcError::Attribute { node, attribute, reason: Fault::Range { value } }
            if node.to_string() == "H_1" && &**attribute == "bsi::ifc::alignmenthorizontalsegment" && (*value + 5.0).abs() < 1e-12
    );
    assert_abs_diff_eq!(aln.length().get::<meter>(), 30.0, epsilon = 1.0e-12);
    let at_25 = aln.station(Length::new::<meter>(25.0)).ok_or(Location::caller())?;
    assert_abs_diff_eq!(at_25.translation.x, 25.0, epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::constant("CONSTANTCANT", 0.0)]
#[case::linear("LINEARTRANSITION", 0.25)]
#[case::helmert("HELMERTCURVE", 0.125)]
#[case::bloss("BLOSSCURVE", 5.0 / 32.0)]
#[case::cosine("COSINECURVE", (1.0 - FRAC_1_SQRT_2) / 2.0)]
#[case::sine("SINECURVE", 0.25 - TAU.recip())]
#[case::viennese("VIENNESEBEND", 289.0 / 4096.0)]
fn cant_laws_produce_centerline_height_and_roll_for_rail_head_separation(#[case] geometry: &str, #[case] progress: f64) -> Result<(), Failure> {
    let (alignment, errors) =
        build_alignment([horizontal("LINE", 80.0, [0.0; 2], 0.0, [0.0; 2])], None, Some(cant(geometry, 80.0, [0.0, 0.2])), &Evaluation { rail_head_distance: Some(meters(2.0)?), .. })?;
    assert!(errors.is_empty(), "valid cant returned errors");
    let frame = alignment.station(Length::new::<meter>(20.0)).ok_or(Location::caller())?;
    assert_abs_diff_eq!(frame.translation.z, 0.1 * progress, epsilon = 1.0e-10);
    assert_abs_diff_eq!(frame.rotation.euler_angles().0, (0.1 * progress).asin(), epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn cant_exceeding_rail_head_distance_is_refused_with_fault_cant() -> Result<(), Failure> {
    let (_, errs) =
        build_alignment([horizontal("LINE", 50.0, [0.0; 2], 0.0, [0.0; 2])], None, Some(cant("CONSTANTCANT", 50.0, [2.0; 2])), &Evaluation { rail_head_distance: Some(meters(1.435)?), .. })?;
    assert_eq!(errs.len(), 1);
    assert_matches!(
        errs.first(),
        Some(IfcError::Attribute { node, attribute, reason: Fault::Cant { cant, distance } })
            if node.to_string() == "C_0" && &**attribute == "bsi::ifc::alignmentcantsegment" && (*cant - 2.0).abs() < 1e-12 && (*distance - 1.435).abs() < 1e-12
    );
    Ok(())
}

// --- [POLYLINES]

#[rstest]
#[case::planar(0.0)]
#[case::combined_horizontal_and_vertical(0.01)]
fn alignment_polyline_bounds_spatial_chord_sagitta(#[case] vertical_curvature: f64) -> Result<(), Failure> {
    let (radius, span, sagitta) = (100.0, 40.0, 0.125);
    let (alignment, errors) =
        build_alignment([horizontal("CIRCULARARC", span, [0.0; 2], 0.0, [radius; 2])], Some(vertical("PARABOLICARC", span, 0.0, [0.0, vertical_curvature * span])), None, &Evaluation { .. })?;
    assert!(errors.is_empty(), "valid spatial alignment returned errors");
    let polyline = alignment.polyline(meters(sagitta)?).ok_or(Location::caller())?;
    let vertices = polyline.vertices();
    let station = |point: parry3d_f64::math::Vector| radius * point.x.atan2(radius - point.y);
    let expected = |along: f64| Point3::new(radius * (along / radius).sin(), radius * (1.0 - (along / radius).cos()), 0.5 * vertical_curvature * along.powi(2));
    let actual = |point: parry3d_f64::math::Vector| Point3::new(point.x, point.y, point.z);
    let (first, last) = vertices.split_first().and_then(|(first, rest)| rest.last().map(|last| (first, last))).ok_or(Location::caller())?;
    assert_abs_diff_eq!((actual(*first) - expected(0.0)).norm(), 0.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!((actual(*last) - expected(span)).norm(), 0.0, epsilon = 1.0e-10);
    vertices.array_windows::<2>().for_each(|&[left, right]| {
        let (start, end) = (actual(left), actual(right));
        let chord = end - start;
        let midpoint = expected(station(left).midpoint(station(right)));
        let fraction = ((midpoint - start).dot(&chord) / chord.norm_squared()).clamp(0.0, 1.0);
        let distance = (midpoint - (start + chord * fraction)).norm();
        assert!(distance <= sagitta + 1.0e-10, "spatial chord deviation {distance} exceeds {sagitta}");
    });
    Ok(())
}

// --- [PROJECTION]

#[property_test]
fn alignment_projection_recovers_station_and_tangent_matches_finite_difference(#[strategy = 1.0_f64..79.0] station: f64, #[strategy = -2.0_f64..2.0] lat: f64) {
    let (aln, _) = build_alignment([horizontal("CLOTHOID", 80.0, [0.0; 2], 0.3, [0.0, 150.0])], None, None, &Evaluation { .. })?;
    let lr = LinearReference { station: Length::new::<meter>(station), offset_lateral: Length::new::<meter>(lat), offset_vertical: Length::new::<meter>(0.0), cartesian_point: [0.0; 3] };
    let placed = aln.placement(&lr).ok_or_else(|| TestCaseError::fail("placement"))?;
    let proj = aln.projection(Point3::from(placed.translation.vector), meters(0.05)?).ok_or_else(|| TestCaseError::fail("projection"))?;
    prop_assert!((proj.station.get::<meter>() - station).abs() <= 1.0e-5, "s={} got={}", station, proj.station.get::<meter>());
    prop_assert!((proj.offset_lateral.get::<meter>() - lat).abs() <= 1.0e-5);
    let step = 1.0e-5;
    let p_minus = aln.station(Length::new::<meter>(station - step)).ok_or_else(|| TestCaseError::fail("minus"))?.translation.vector;
    let p_plus = aln.station(Length::new::<meter>(station + step)).ok_or_else(|| TestCaseError::fail("plus"))?.translation.vector;
    let fd = (p_plus - p_minus) / (2.0 * step);
    let tangent = aln.station(Length::new::<meter>(station)).ok_or_else(|| TestCaseError::fail("at"))?.rotation.transform_vector(&Vector3::x());
    prop_assert!((fd - tangent).norm() <= 1.0e-6);
}

#[test]
fn projection_clamps_to_alignment_endpoints_without_returning_none() -> Result<(), Failure> {
    let (aln, _) = build_alignment([horizontal("LINE", 100.0, [0.0; 2], 0.0, [0.0; 2])], None, None, &Evaluation { tolerance: None, .. })?;
    let before = aln.projection(Point3::new(-0.5, 1.0, 0.0), meters(0.1)?).ok_or(Location::caller())?;
    assert_abs_diff_eq!(before.station.get::<meter>(), 0.0, epsilon = 1.0e-9);
    let after = aln.projection(Point3::new(100.5, -2.0, 0.0), meters(0.1)?).ok_or(Location::caller())?;
    assert_abs_diff_eq!(after.station.get::<meter>(), 100.0, epsilon = 1.0e-9);
    Ok(())
}
