use core::f64::consts::{FRAC_PI_4, SQRT_2};
use core::{assert_matches, iter};
use std::borrow::Cow;

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use manifold_rust::types::OpType;
use nalgebra::{Isometry3, Point2, Translation3, UnitQuaternion, Vector3};
use parry3d_f64::query::SplitResult;
use proptest::{prop_assert, property_test};
use rasm_mesh::{Contour, Csg, boolean, contours, export, measure, segments, split, trim};
use rstest::rstest;

use crate::fixtures::{Failure, Missing, make_box};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn polygon_area(ring: &[Point2<f64>]) -> f64 { ring.iter().circular_array_windows().map(|[current, next]| current.x.mul_add(next.y, -(next.x * current.y))).sum::<f64>().abs() * 0.5 }

#[test]
fn trim_on_fully_retained_side_borrows_without_cap() -> Result<(), Failure> {
    let cube = make_box(0.0, 0.0, 0.0, 1.0, 1.0, 1.0)?;

    let behind = Isometry3::translation(0.0, 0.0, -0.5);
    let kept = trim(&cube, &behind, None)?.ok_or(Failure::Missing(Missing::BehindTrim))?;
    assert_matches!(kept.solid, Cow::Borrowed(retained) if core::ptr::eq(retained, &raw const cube));
    assert_eq!(kept.cap, None);
    Ok(())
}

#[test]
fn trim_across_solid_exports_owned_cut_with_outward_tagged_cap() -> Result<(), Failure> {
    let cube = make_box(0.0, 0.0, 0.0, 1.0, 1.0, 1.0)?;
    let mid = Isometry3::translation(0.0, 0.0, 0.3);
    let cut = trim(&cube, &mid, None)?.ok_or(Failure::Missing(Missing::MidTrim))?;
    assert_matches!(cut.solid, Cow::Owned(_));
    let cap_id = cut.cap.ok_or(Failure::Missing(Missing::CapId))?;
    assert_abs_diff_eq!(measure(&cut.solid).mass_properties.mass(), 0.7, epsilon = 1.0e-10);
    let (mesh, sources) = export(&cut.solid)?;
    assert_eq!(sources.len(), mesh.indices().len());
    let cap_area = iter::zip(mesh.indices(), &sources)
        .filter(|(_, source)| source.original == Some(cap_id))
        .map(|(triangle, _)| {
            let [first, second, third] = triangle.map(|index| mesh.vertices()[index.strict_cast::<usize>()]);
            assert_abs_diff_eq!([first.z, second.z, third.z].as_slice(), [0.3; 3].as_slice(), epsilon = 1.0e-10);
            let cross = (second - first).cross(third - first);
            assert!(cross.z < 0.0, "new bottom face must face outward");
            cross.length() / 2.0
        })
        .sum::<f64>();
    assert_abs_diff_eq!(cap_area, 1.0, epsilon = 1.0e-10);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn complementary_plane_trims_conserve_solid_volume(
    #[strategy = -0.8_f64..0.8] offset: f64,
    #[strategy = -1.5_f64..1.5] tilt_x: f64,
    #[strategy = -1.5_f64..1.5] tilt_y: f64,
) -> Result<(), TestCaseError> {
    let cube = make_box(-1.0, -1.0, -1.0, 2.0, 2.0, 2.0)?;
    let rotation = UnitQuaternion::from_scaled_axis(Vector3::new(tilt_x, tilt_y, 0.0));
    let normal = rotation * Vector3::z();
    let origin = Translation3::from(normal * offset);
    let positive_plane = Isometry3::from_parts(origin, rotation);
    let flipped = rotation * UnitQuaternion::from_axis_angle(&Vector3::x_axis(), core::f64::consts::PI);
    let negative_plane = Isometry3::from_parts(origin, flipped);

    let vol_pos = trim(&cube, &positive_plane, None)?.ok_or(Failure::Missing(Missing::PositiveTrim))?;
    let vol_neg = trim(&cube, &negative_plane, None)?.ok_or(Failure::Missing(Missing::NegativeTrim))?;
    let (vol_pos, vol_neg) = (measure(&vol_pos.solid).mass_properties.mass(), measure(&vol_neg.solid).mass_properties.mass());

    prop_assert!(vol_pos > 0.0 && vol_neg > 0.0, "both halfspaces intersect cube interior");
    prop_assert!((vol_pos + vol_neg - 8.0).abs() < 1.0e-8, "trim conservation: {vol_pos} + {vol_neg} vs 8.0");
    Ok(())
}

#[test]
fn section_of_rectangular_prism_has_exact_area() -> Result<(), Failure> {
    let block = make_box(0.0, 0.0, 0.0, 2.0, 3.0, 1.0)?;
    let identity = Isometry3::identity();
    let results = contours(&block, &identity, [Contour::Section { height: 0.5 }]);
    assert_eq!(results.len(), 1);
    let section_area: f64 = results[0].iter().filter_map(|poly| poly.first()).map(|ring| polygon_area(ring)).sum();
    assert_abs_diff_eq!(section_area, 6.0, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn tilted_cube_silhouette_has_projected_area_sqrt_two() -> Result<(), Failure> {
    let unit = make_box(0.0, 0.0, 0.0, 1.0, 1.0, 1.0)?;
    let tilted = Isometry3::from_parts(Translation3::identity(), UnitQuaternion::from_axis_angle(&Vector3::x_axis(), FRAC_PI_4));
    let projected = contours(&unit, &tilted, [Contour::Silhouette]);
    let silhouette_area: f64 = projected[0].iter().filter_map(|poly| poly.first()).map(|ring| polygon_area(ring)).sum();
    assert_abs_diff_eq!(silhouette_area, SQRT_2, epsilon = 1.0e-7);
    Ok(())
}

#[test]
fn section_segments_have_exact_cube_perimeter() -> Result<(), Failure> {
    let unit = make_box(0.0, 0.0, 0.0, 1.0, 1.0, 1.0)?;
    let (trimesh, _) = export(&unit)?;
    let cut_plane = Isometry3::translation(0.0, 0.0, 0.5);
    let segs = segments(&trimesh, &cut_plane, None);
    let perimeter: f64 = segs.iter().map(|[start, end]| (end - start).norm()).sum();
    assert_abs_diff_eq!(perimeter, 4.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn split_returns_meshes_on_their_named_halfspaces() -> Result<(), Failure> {
    let unit = make_box(0.0, 0.0, 0.0, 1.0, 1.0, 1.0)?;
    let (trimesh, _) = export(&unit)?;
    let cut_plane = Isometry3::translation(0.0, 0.0, 0.5);
    let (negative, positive) = match split(&trimesh, &cut_plane, None) {
        SplitResult::Pair(negative, positive) => Ok((negative, positive)),
        SplitResult::Negative | SplitResult::Positive => Err(Failure::Missing(Missing::SplitPair)),
    }?;
    [(negative, (0.0, 0.5)), (positive, (0.5, 1.0))].into_iter().for_each(|(part, (lowest, highest))| {
        let (low, high) = part.vertices().iter().map(|vertex| vertex.z).fold((f64::INFINITY, f64::NEG_INFINITY), |(low, high), z| (low.min(z), high.max(z)));
        assert_abs_diff_eq!(low, lowest, epsilon = 1.0e-10);
        assert_abs_diff_eq!(high, highest, epsilon = 1.0e-10);
    });
    Ok(())
}

#[rstest]
#[case::bottom(0.0, Some(1.0))]
#[case::near_top(0.999, Some(0.001))]
#[case::top(1.0, None)]
#[case::ahead(1.5, None)]
fn trim_matches_exact_box_volume_at_plane_boundaries(#[case] height: f64, #[case] expected: Option<f64>) -> Result<(), Failure> {
    let cube = make_box(0.0, 0.0, 0.0, 1.0, 1.0, 1.0)?;
    let part = trim(&cube, &Isometry3::translation(0.0, 0.0, height), None)?;
    assert_eq!(part.is_some(), expected.is_some());
    assert_abs_diff_eq!(part.map_or(0.0, |part| measure(&part.solid).mass_properties.mass()), expected.unwrap_or_default(), epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn section_through_cavity_keeps_outer_ring_and_hole() -> Result<(), Failure> {
    let outer = make_box(-2.0, -2.0, -2.0, 4.0, 4.0, 4.0)?;
    let inner = make_box(-1.0, -1.0, -1.0, 2.0, 2.0, 2.0)?;
    let hollow = boolean(&Csg::op(OpType::Subtract, [Csg::leaf(outer), Csg::leaf(inner)]), None, None)?.ok_or(Failure::Missing(Missing::HollowBox))?;
    let result = contours(&hollow, &Isometry3::identity(), [Contour::Section { height: 0.0 }, Contour::Section { height: 3.0 }]);
    assert_eq!(result.len(), 2);
    assert_matches!(&result[0], [polygon] if polygon.len() == 2);
    let polygon = &result[0][0];
    assert_abs_diff_eq!(polygon_area(&polygon[0]), 16.0, epsilon = 1.0e-9);
    assert_abs_diff_eq!(polygon_area(&polygon[1]), 4.0, epsilon = 1.0e-9);
    assert_eq!(result[1], Vec::<Vec<Vec<Point2<f64>>>>::new());
    Ok(())
}
