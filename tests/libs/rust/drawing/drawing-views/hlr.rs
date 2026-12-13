use core::f64::consts::PI;
use core::{cmp, iter};

use approx::assert_abs_diff_eq;
use color::{OpaqueColor, Srgb};
use enum_map::EnumMap;
use itertools::Itertools as _;
use kurbo::{BezPath, Line, ParamCurve as _, Point, Rect, Shape as _};
use nalgebra::{Isometry3, Orthographic3, Point3, Translation3, UnitQuaternion, Vector3};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::{Class, Color, Deflection, Edge, EdgeKind, Element, Path, Pen, Visibility};
use rasm_drawing_views::{Body, Projection, View, edges, faces, strokes, window};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use uom::si::angle::radian;
use uom::si::f64::Angle;

use crate::{Failure, Missing, TOLERANCE, box_solid, quad_surface};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn class_length(items: &[Edge], kind: EdgeKind, visibility: Visibility) -> f64 { items.iter().filter(|edge| edge.class == Class { kind, visibility }).map(|edge| edge.path.perimeter(1.0e-4)).sum() }

fn covered_length(items: &[Edge], class: Class, span: Line) -> f64 {
    let length = span.length();
    items
        .iter()
        .filter(|edge| edge.class == class)
        .flat_map(|edge| edge.path.segments())
        .filter_map(|segment| {
            let [start, end] = [segment.start(), segment.end()];
            let unit = (span.p1 - span.p0) / length;
            let stations = [start, end].map(|point| {
                let delta = point - span.p0;
                let along = delta.dot(unit);
                (along, (delta - unit * along).hypot())
            });
            let [(first, first_offset), (last, last_offset)] = stations;
            (first_offset <= 1.0e-3 && last_offset <= 1.0e-3).then(|| cmp::minmax_by(first, last, f64::total_cmp).map(|at| at.clamp(0.0, length))).filter(|&[low, high]| low < high)
        })
        .sorted_by(|left, right| left[0].total_cmp(&right[0]))
        .fold((0.0_f64, 0.0_f64), |(total, end), [low, high]| (total + (high - low.max(end)).max(0.0), high.max(end)))
        .0
}

#[test]
fn isometric_unit_cube_has_classified_silhouette_and_crease_perimeters() -> Result<(), Failure> {
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(5.0, 5.0, 5.0), &Point3::new(0.5, 0.5, 0.5), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 3.0, -3.0, 3.0, 0.5, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(cube)], Deflection::try_new(Angle::new::<radian>(0.35))?, TOLERANCE, None)?;
    let got = edges(&view)?;
    let frame = window(&view);
    got.iter().map(|edge| edge.path.bounding_box()).for_each(|bbox| {
        assert!(bbox.x0 >= frame.x0 - 1.0e-2 && bbox.x1 <= frame.x1 + 1.0e-2 && bbox.y0 >= frame.y0 - 1.0e-2 && bbox.y1 <= frame.y1 + 1.0e-2, "edge outside window: {bbox:?}");
    });
    let root6 = 6.0_f64.sqrt();
    assert_abs_diff_eq!(class_length(&got, EdgeKind::Silhouette, Visibility::Visible), 2.0 * root6, epsilon = 2.0e-2);
    assert_abs_diff_eq!(class_length(&got, EdgeKind::Crease, Visibility::Visible), root6, epsilon = 2.0e-2);
    assert_abs_diff_eq!(class_length(&got, EdgeKind::Crease, Visibility::Hidden), root6, epsilon = 2.0e-2);
    Ok(())
}

#[test]
fn occluding_front_cube_splits_rear_wall_and_hides_occluded_spans() -> Result<(), Failure> {
    let rear = box_solid([0.0, 0.0, 0.0], [2.0, 2.0, 0.2])?;
    let front = box_solid([0.5, 1.5, 1.0], [1.0, 1.0, 0.5])?;
    let eye = Isometry3::look_at_rh(&Point3::new(1.0, 1.0, 5.0), &Point3::new(1.0, 1.0, 0.0), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 0.5, 10.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(rear), Body::Solid(front)], Deflection::try_new(Angle::new::<radian>(0.35))?, TOLERANCE, None)?;
    let visible_faces = faces(&view)?;
    let rear_area: f64 = visible_faces.iter().filter(|face| face.body == 0).map(|face| face.region.area().abs()).sum();
    let front_area: f64 = visible_faces.iter().filter(|face| face.body == 1).map(|face| face.region.area().abs()).sum();
    assert_abs_diff_eq!(front_area, 1.0, epsilon = 2.0e-2);
    assert_abs_diff_eq!(rear_area, 3.5, epsilon = 1.0e-2);
    let hidden_rear = Line::new((-0.5, 1.0), (0.5, 1.0));
    let visible_rear = [Line::new((-1.0, 1.0), (-0.5, 1.0)), Line::new((0.5, 1.0), (1.0, 1.0))];
    let got = edges(&view)?;
    assert_abs_diff_eq!(covered_length(&got, Class { kind: EdgeKind::Silhouette, visibility: Visibility::Hidden }, hidden_rear), 1.0, epsilon = 1.0e-2);
    visible_rear.into_iter().for_each(|span| {
        assert_abs_diff_eq!(covered_length(&got, Class { kind: EdgeKind::Silhouette, visibility: Visibility::Visible }, span), 0.5, epsilon = 1.0e-2);
    });
    Ok(())
}

#[test]
fn intersecting_boxes_generate_meeting_crease_and_piercing_splits() -> Result<(), Failure> {
    let first = box_solid([0.0, 0.0, 0.0], [2.0, 2.0, 2.0])?;
    let second = box_solid([1.0, 0.5, 0.5], [2.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(4.0, 4.0, 4.0), &Point3::new(1.0, 1.0, 1.0), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-4.0, 4.0, -4.0, 4.0, 0.5, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(first), Body::Solid(second)], Deflection::try_new(Angle::new::<radian>(0.35))?, TOLERANCE, None)?;
    let got = edges(&view)?;
    let screen = |point: Point3<f64>| {
        let projected = eye.transform_point(&point);
        Point::new(projected.x, projected.y)
    };
    let expected = [
        (Visibility::Visible, [(2.0, 1.5, 0.5), (2.0, 1.5, 1.5)]),
        (Visibility::Visible, [(2.0, 0.5, 1.5), (2.0, 1.5, 1.5)]),
        (Visibility::Hidden, [(2.0, 0.5, 0.5), (2.0, 0.5, 1.5)]),
        (Visibility::Hidden, [(2.0, 0.5, 0.5), (2.0, 1.5, 0.5)]),
    ];
    expected.into_iter().for_each(|(visibility, ends)| {
        let [start, end] = ends.map(|(x, y, z)| screen(Point3::new(x, y, z)));
        let covered = covered_length(&got, Class { kind: EdgeKind::Crease, visibility }, Line::new(start, end));
        assert_abs_diff_eq!(covered, (2.0_f64 / 3.0).sqrt(), epsilon = 1.0e-2);
    });
    Ok(())
}

#[rstest]
#[case::cut_over_silhouette(Class { visibility: Visibility::Visible, kind: EdgeKind::Cut }, Class { visibility: Visibility::Visible, kind: EdgeKind::Silhouette })]
#[case::silhouette_over_boundary(Class { visibility: Visibility::Visible, kind: EdgeKind::Silhouette }, Class { visibility: Visibility::Visible, kind: EdgeKind::Boundary })]
#[case::boundary_over_crease(Class { visibility: Visibility::Visible, kind: EdgeKind::Boundary }, Class { visibility: Visibility::Visible, kind: EdgeKind::Crease })]
#[case::visible_over_hidden(Class { visibility: Visibility::Visible, kind: EdgeKind::Crease }, Class { visibility: Visibility::Hidden, kind: EdgeKind::Cut })]
fn coincident_strokes_preserve_the_higher_painter_priority(#[case] winner: Class, #[case] loser: Class) -> Result<(), Failure> {
    let line = Path::try_new(BezPath::from_vec(vec![kurbo::PathEl::MoveTo(Point::new(0.0, 0.0)), kurbo::PathEl::LineTo(Point::new(3.0, 0.0))])).map_err(rasm_drawing::LineworkError::from)?;
    let edges = [loser, winner].map(|class| Edge { class, path: line.clone(), depth: 1.0 });
    let width = as_const!(PositiveFinite, 0.25);
    let red = Color::Srgb(OpaqueColor::<Srgb>::new([1.0, 0.0, 0.0]));
    let blue = Color::Srgb(OpaqueColor::<Srgb>::new([0.0, 0.0, 1.0]));
    let styles = EnumMap::from_fn(|class: Class| (Pen { width, color: if class == winner { red.clone() } else { blue.clone() }, .. }, None));
    let drawn = strokes(edges, &styles, TOLERANCE)?;
    let (path, pen) = match &drawn {
        [Element::Stroke { path, pen, linetype: None }] => Ok((path, pen)),
        _ => Err(Failure::Missing(Missing::CoincidentStroke)),
    }?;
    assert_eq!(pen, &styles[winner].0, "{winner:?} must replace coincident {loser:?}");
    assert_abs_diff_eq!(path.perimeter(1.0e-4), 3.0, epsilon = 1.0e-3);
    assert_eq!(path.bounding_box(), line.bounding_box());
    Ok(())
}

#[test]
fn surface_in_front_of_near_plane_does_not_occlude_visible_cube() -> Result<(), Failure> {
    let tolerance = as_const!(StrictlyPositiveFinite, 0.05);
    let out_of_frustum_quad = quad_surface([[-2.0, -2.0, 3.025], [2.0, -2.0, 3.025], [2.0, 2.0, 3.025], [-2.0, 2.0, 3.025]])?;
    let cube = box_solid([-0.5, -0.5, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, 0.0, 5.0), &Point3::origin(), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 2.0, 10.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Surface(out_of_frustum_quad), Body::Solid(cube)], Deflection::try_new(Angle::new::<radian>(0.35))?, tolerance, None)?;

    let got_faces = faces(&view)?;
    let cube_area: f64 = got_faces.iter().filter(|face| face.body == 1).map(|face| face.region.area().abs()).sum();
    let surface_area: f64 = got_faces.iter().filter(|face| face.body == 0).map(|face| face.region.area().abs()).sum();
    assert_abs_diff_eq!(surface_area, 0.0, epsilon = 1.0e-3);
    assert_abs_diff_eq!(cube_area, 1.0, epsilon = 2.0e-2);

    let got_edges = edges(&view)?;
    assert_abs_diff_eq!(class_length(&got_edges, EdgeKind::Silhouette, Visibility::Visible), 4.0, epsilon = 5.0e-2);
    Ok(())
}

#[property_test(config = ProptestConfig { cases: 24, ..ProptestConfig::default() })]
fn hlr_and_faces_are_equivariant_under_3d_rigid_isometry(
    #[strategy = proptest::array::uniform3(-10.0_f64..10.0)] shift: [f64; 3],
    #[strategy = proptest::array::uniform3(-PI..PI)] axis: [f64; 3],
) -> Result<(), TestCaseError> {
    let tolerance = TOLERANCE;
    let deflection = Deflection::try_new(Angle::new::<radian>(0.35))?;
    let base_cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let base_eye = Isometry3::look_at_rh(&Point3::new(4.3, 2.9, 5.1), &Point3::new(0.5, 0.5, 0.5), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 3.0, -3.0, 3.0, 0.5, 20.0), receding: None };

    let rigid = Isometry3::from_parts(Translation3::from(shift), UnitQuaternion::from_scaled_axis(Vector3::from(axis)));
    let moved_cube = rasm_mesh::transform(&base_cube, &nalgebra::Affine3::from_matrix_unchecked(rigid.to_homogeneous()), None)?.ok_or(Failure::Missing(Missing::TransformedSolid))?;
    let moved_eye = base_eye * rigid.inverse();

    let view = View::new(moved_eye, proj, vec![Body::Solid(moved_cube)], deflection, tolerance, None).map_err(Failure::from)?;

    let direction = Vector3::new(3.8_f64, 2.4, 4.6).normalize();
    let expected_area = direction.x + direction.y + direction.z;
    let expected_crease: f64 = direction.iter().map(|component| (1.0 - component.powi(2)).sqrt()).sum();
    let area = faces(&view).map_err(Failure::from)?.iter().map(|face| face.region.area().abs()).sum::<f64>();
    let got = edges(&view).map_err(Failure::from)?;
    let silhouette = class_length(&got, EdgeKind::Silhouette, Visibility::Visible);
    let visible_crease = class_length(&got, EdgeKind::Crease, Visibility::Visible);
    let hidden_crease = class_length(&got, EdgeKind::Crease, Visibility::Hidden);
    prop_assert!((area - expected_area).abs() <= 1.0e-2, "area {area} vs {expected_area}, axis {axis:?}, shift {shift:?}");
    prop_assert!(2.0_f64.mul_add(-expected_crease, silhouette).abs() <= 2.0e-2, "silhouette perimeter {silhouette}, axis {axis:?}, shift {shift:?}");
    prop_assert!((visible_crease - expected_crease).abs() <= 2.0e-2, "visible crease {visible_crease}, axis {axis:?}, shift {shift:?}");
    prop_assert!((hidden_crease - expected_crease).abs() <= 2.0e-2, "hidden crease {hidden_crease}, axis {axis:?}, shift {shift:?}");
    Ok(())
}

#[rstest]
#[case::parallel(Projection::Parallel { volume: Orthographic3::new(-1.0, 1.0, -1.0, 1.0, 1.0, 5.0), .. }, 2.0)]
#[case::perspective(Projection::Perspective { volume: nalgebra::Perspective3::new(1.0, core::f64::consts::FRAC_PI_2, 1.0, 5.0), .. }, 1.0)]
fn partially_visible_surface_is_clipped_to_window(#[case] projection: Projection, #[case] expected_area: f64) -> Result<(), Failure> {
    let sheet = quad_surface([[-3.0, -0.5, -2.0], [3.0, -0.5, -2.0], [3.0, 0.5, -2.0], [-3.0, 0.5, -2.0]])?;
    let eye = Isometry3::identity();
    let view = View::new(eye, projection, vec![Body::Surface(sheet)], Deflection::try_new(Angle::new::<radian>(0.35))?, TOLERANCE, None)?;
    let got = edges(&view)?;
    assert_abs_diff_eq!(class_length(&got, EdgeKind::Boundary, Visibility::Visible), 4.0, epsilon = 1.0e-2);
    let area: f64 = faces(&view)?.iter().map(|face| face.region.area().abs()).sum();
    assert_abs_diff_eq!(area, expected_area, epsilon = 1.0e-2);
    let frame = window(&view);
    got.iter().map(|edge| edge.path.bounding_box()).for_each(|bounds| {
        assert!(bounds.x0 >= frame.x0 - 1.0e-3 && bounds.x1 <= frame.x1 + 1.0e-3, "clipped edge {bounds:?} outside {frame:?}");
    });
    Ok(())
}

#[rstest]
#[case::oblique(Projection::Parallel { volume: Orthographic3::new(-5.0, 5.0, -5.0, 5.0, 0.0, 10.0), receding: Some(nalgebra::Vector2::new(0.5, 0.25)) }, Rect::new(1.5, 0.5, 3.5, 1.5))]
#[case::perspective(Projection::Perspective { volume: nalgebra::Perspective3::new(1.0, core::f64::consts::FRAC_PI_2, 1.0, 10.0), .. }, Rect::new(-0.125, -0.125, 0.375, 0.125))]
fn asymmetric_rectangle_projects_as_four_visible_boundary_spans(#[case] projection: Projection, #[case] bounds: Rect) -> Result<(), Failure> {
    let sheet = quad_surface([[-0.5, -0.5, -4.0], [1.5, -0.5, -4.0], [1.5, 0.5, -4.0], [-0.5, 0.5, -4.0]])?;
    let view = View::new(Isometry3::identity(), projection, vec![Body::Surface(sheet)], Deflection::try_new(Angle::new::<radian>(0.35))?, TOLERANCE, None)?;
    let got = edges(&view)?;
    let perimeter = got.iter().map(|edge| edge.path.perimeter(1.0e-4)).sum::<f64>();
    assert_abs_diff_eq!(perimeter, bounds.perimeter(1.0e-4), epsilon = 1.0e-3);
    let corners = [Point::new(bounds.x0, bounds.y0), Point::new(bounds.x1, bounds.y0), Point::new(bounds.x1, bounds.y1), Point::new(bounds.x0, bounds.y1)];
    let following = corners.into_iter().cycle().skip(1);
    iter::zip(corners, following).map(|(start, end)| Line::new(start, end)).for_each(|span| {
        assert_abs_diff_eq!(covered_length(&got, Class { kind: EdgeKind::Boundary, visibility: Visibility::Visible }, span), span.length(), epsilon = 1.0e-3);
    });
    Ok(())
}
