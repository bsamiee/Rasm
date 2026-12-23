use core::f64::consts::{FRAC_PI_4, PI, SQRT_2};
use core::panic::Location;
use core::{assert_matches, iter};
use std::borrow::Cow;

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use manifold_rust::types::OpType;
use nalgebra::{Isometry3, Point2, Translation3, UnitQuaternion, Vector3};
use parry3d_f64::bounding_volume::Aabb;
use parry3d_f64::query::SplitResult;
use proptest::{prop_assert, property_test};
use rasm_mesh::csg::Csg;
use rasm_mesh::sections::{Contour, contours, segments, split, trim};
use rstest::rstest;

use crate::errors::Failure;
use crate::fixtures::{cuboid, volume};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn signed_ring_area(ring: &[Point2<f64>]) -> f64 {
    ring.split_first().map_or_default(|(origin, remainder)| remainder.array_windows().map(|[start, end]| (start - origin).perp(&(end - origin))).sum::<f64>() / 2.0)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CLIPPING]

#[test]
fn trim_on_fully_retained_side_borrows_without_cap() -> Result<(), Failure> {
    let cube = cuboid([0.0; 3], [1.0; 3])?;
    let kept = trim(&cube, &Isometry3::translation(0.0, 0.0, -0.5), None)?.ok_or(Location::caller())?;
    assert_matches!(kept.solid, Cow::Borrowed(retained) if core::ptr::eq(retained, &raw const cube));
    assert_eq!(kept.cap, None);
    Ok(())
}

#[test]
fn trim_across_solid_exports_owned_cut_with_outward_tagged_cap() -> Result<(), Failure> {
    let cube = cuboid([0.0; 3], [1.0; 3])?;
    let mid = Isometry3::translation(0.0, 0.0, 0.3);
    let cut = trim(&cube, &mid, None)?.ok_or(Location::caller())?;
    assert_matches!(cut.solid, Cow::Owned(_));
    let cap_id = cut.cap.ok_or(Location::caller())?;
    assert_abs_diff_eq!(volume(&cut.solid), 0.7, epsilon = 1.0e-10);
    let (mesh, sources) = cut.solid.export()?;
    assert_eq!(sources.len(), mesh.indices().len());
    let cap_area = iter::zip(mesh.triangles(), &sources)
        .filter(|(_, source)| source.original == Some(cap_id))
        .map(|(triangle, _)| {
            assert_abs_diff_eq!(triangle.vertices().map(|vertex| vertex.z), [mid.translation.z; 3], epsilon = 1.0e-10);
            let cross = triangle.scaled_normal();
            assert!(cross.z < 0.0, "new bottom face must face outward");
            cross.length() / 2.0
        })
        .sum::<f64>();
    assert_abs_diff_eq!(cap_area, 1.0, epsilon = 1.0e-10);
    Ok(())
}

#[rstest]
#[case::bottom(0.0)]
#[case::near_top(0.999)]
#[case::top(1.0)]
#[case::ahead(1.5)]
fn trim_matches_exact_box_volume_at_plane_boundaries(#[case] height: f64) -> Result<(), Failure> {
    let cube = cuboid([0.0; 3], [1.0; 3])?;
    let part = trim(&cube, &Isometry3::translation(0.0, 0.0, height), None)?;
    assert_abs_diff_eq!(part.map(|part| volume(&part.solid)), (height < 1.0).then_some(1.0 - height), epsilon = 1.0e-10);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn complementary_plane_trims_conserve_solid_volume(
    #[strategy = -0.8_f64..0.8] offset: f64,
    #[strategy = -1.5_f64..1.5] tilt_x: f64,
    #[strategy = -1.5_f64..1.5] tilt_y: f64,
) -> Result<(), TestCaseError> {
    let cube = cuboid([-1.0; 3], [2.0; 3])?;
    let rotation = UnitQuaternion::from_scaled_axis(Vector3::new(tilt_x, tilt_y, 0.0));
    let normal = rotation * Vector3::z();
    let origin = Translation3::from(normal * offset);
    let [vol_pos, vol_neg] = [0.0, PI].try_map(|angle| -> Result<_, Failure> {
        let plane = Isometry3::from_parts(origin, rotation * UnitQuaternion::from_axis_angle(&Vector3::x_axis(), angle));
        Ok(volume(&trim(&cube, &plane, None)?.ok_or(Location::caller())?.solid))
    })?;

    prop_assert!(vol_pos > 0.0 && vol_neg > 0.0, "both halfspaces intersect cube interior");
    prop_assert!((vol_pos + vol_neg - 8.0).abs() < 1.0e-8, "trim conservation: {vol_pos} + {vol_neg} vs 8.0");
    Ok(())
}

#[test]
fn split_returns_meshes_on_their_named_halfspaces() -> Result<(), Failure> {
    let (mesh, _) = cuboid([0.0; 3], [1.0; 3])?.export()?;
    let parts = match split(&mesh, &Isometry3::translation(0.0, 0.0, 0.5), None) {
        SplitResult::Pair(negative, positive) => Ok([negative, positive]),
        SplitResult::Negative | SplitResult::Positive => Err(Failure::Missing(Location::caller())),
    }?;
    let ranges = parts.each_ref().map(|part| {
        let bounds = Aabb::from_points_ref(part.vertices());
        [bounds.mins.z, bounds.maxs.z]
    });
    assert_abs_diff_eq!(ranges, [[0.0, 0.5], [0.5, 1.0]], epsilon = 1.0e-10);
    Ok(())
}

// --- [SECTION_CURVES]

#[test]
fn section_segments_have_exact_cube_perimeter() -> Result<(), Failure> {
    let (mesh, _) = cuboid([0.0; 3], [1.0; 3])?.export()?;
    let perimeter = segments(&mesh, &Isometry3::translation(0.0, 0.0, 0.5), None).into_iter().map(|[start, end]| nalgebra::distance(&start, &end)).sum::<f64>();
    assert_abs_diff_eq!(perimeter, 4.0, epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::prism_section([2.0, 3.0, 1.0], Isometry3::identity(), Contour::Section { height: 0.5 }, 6.0, 1.0e-10)]
#[case::tilted_cube_silhouette([1.0; 3], Isometry3::from_parts(Translation3::identity(), UnitQuaternion::from_axis_angle(&Vector3::x_axis(), FRAC_PI_4)), Contour::Silhouette, SQRT_2, 1.0e-7)]
fn contour_matches_analytic_area(#[case] size: [f64; 3], #[case] plane: Isometry3<f64>, #[case] contour: Contour, #[case] expected: f64, #[case] epsilon: f64) -> Result<(), Failure> {
    let block = cuboid([0.0; 3], size)?;
    let [polygons] = contours(&block, &plane, [contour]).collect_array().ok_or(Location::caller())?;
    let area = polygons.iter().filter_map(|polygon| polygon.first()).map(|ring| signed_ring_area(ring).abs()).sum::<f64>();
    assert_abs_diff_eq!(area, expected, epsilon = epsilon);
    Ok(())
}

#[test]
fn section_through_cavity_keeps_outer_ring_and_hole() -> Result<(), Failure> {
    let [outer, inner] = [4.0, 2.0].try_map(|side| cuboid([-side / 2.0; 3], [side; 3]))?;
    let hollow = Csg::op(OpType::Subtract, [Csg::leaf(outer), Csg::leaf(inner)]).evaluate(None, None)?.ok_or(Location::caller())?;
    let [through, above] = contours(&hollow, &Isometry3::identity(), [Contour::Section { height: 0.0 }, Contour::Section { height: 3.0 }]).collect_array().ok_or(Location::caller())?;
    let [polygon] = through.as_array().ok_or(Location::caller())?;
    let rings = polygon.as_array::<2>().ok_or(Location::caller())?;
    assert_abs_diff_eq!(rings.each_ref().map(|ring| signed_ring_area(ring)), [16.0, -4.0], epsilon = 1.0e-9);
    assert_matches!(above.as_slice(), []);
    Ok(())
}
