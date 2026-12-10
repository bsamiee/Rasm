use core::f64::consts::TAU;
use core::hint::black_box;

use cavalier_contours::polyline::PlineSource as _;
use itertools::Itertools as _;
use nalgebra::Point2;
use rasm_bench::{digest_chunks, must};
use rasm_planar_geometry::{Closure, Polyline, Region, Triangulation, region};
use typed_floats::tf64::{NonNaNFinite, StrictlyPositiveFinite};

use super::{AllocationGate, Runner, close};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn rectangle(center: Point2<f64>, half: f64, epsilon: StrictlyPositiveFinite) -> Polyline<{ Closure::Closed }> {
    must(Polyline::new([[-half, -half], [half, -half], [half, half], [-half, half]].map(|point| (center + nalgebra::Vector2::from(point), 0.0)), epsilon))
}

fn signed_area(points: &[Point2<f64>]) -> f64 { points.iter().circular_tuple_windows().map(|(first, second)| first.x.mul_add(second.y, -first.y * second.x)).sum::<f64>() * 0.5 }

fn outward_area(vertices: &[Point2<f64>], distance: f64) -> f64 {
    let perimeter = vertices.iter().circular_tuple_windows().map(|(first, second)| (second - first).norm()).sum::<f64>();
    let corners = vertices
        .iter()
        .circular_tuple_windows()
        .map(|(previous, center, next)| {
            let incoming = center - previous;
            let outgoing = next - center;
            let turn = incoming.perp(&outgoing).atan2(incoming.dot(&outgoing));
            if turn >= 0.0 { turn * 0.5 } else { (turn * 0.5).tan() }
        })
        .sum::<f64>();
    distance.powi(2).mul_add(corners, distance.mul_add(perimeter, signed_area(vertices)))
}

fn offset_case(runner: &mut impl Runner, count: u32) {
    runner.case(format!("planar/offset/acute-spikes/{count}-vertices"), AllocationGate::Balanced, move || {
        let epsilon = must(StrictlyPositiveFinite::new(1.0e-7));
        let distance = 0.02_f64;
        let offset = must(NonNaNFinite::new(-distance));
        let outer_radius = f64::from(count) * 0.3;
        let vertices = (0..count)
            .map(|index| {
                let radius = if index.is_multiple_of(2) { outer_radius } else { outer_radius - 8.0 };
                let (sin, cos) = (TAU * f64::from(index) / f64::from(count)).sin_cos();
                Point2::new(radius * cos, radius * sin)
            })
            .collect::<Vec<_>>();
        let expected_area = outward_area(&vertices, distance);
        let footprint = Region::from(must(Polyline::new(vertices.into_iter().map(|point| (point, 0.0)), epsilon)));
        (
            move || must(region(black_box(&footprint), offset, epsilon)),
            move |result: &Region| {
                let partitions = result.polygons();
                assert_eq!(partitions.len(), 1, "small outward offset must preserve the footprint topology");
                assert!(partitions[0].1.is_empty(), "outward offset cannot introduce holes");
                let shape: &cavalier_contours::shape_algorithms::Shape<f64> = result.as_ref();
                let area = shape.ccw_plines.iter().chain(&shape.cw_plines).map(|ring| ring.polyline.area()).sum::<f64>();
                close(area, expected_area, 1.0e-6 * expected_area);
                digest_chunks([partitions.len() as u64, shape.ccw_plines[0].polyline.vertex_count() as u64, (area * 1.0e3).round().to_bits()].map(u64::to_le_bytes))
            },
        )
    });
}

fn triangulation_case(runner: &mut impl Runner, grid: u32) {
    runner.case(format!("planar/cdt/nested-holes/{}-islands", grid.pow(2)), AllocationGate::Balanced, move || {
        let epsilon = must(StrictlyPositiveFinite::new(1.0e-7));
        let centers = (0..grid).cartesian_product(0..grid).map(|(x, y)| Point2::new(f64::from(x) * 15.0, f64::from(y) * 15.0)).collect::<Vec<_>>();
        let boundary = must(Region::new(
            centers.iter().flat_map(|&center| [(rectangle(center, 5.0, epsilon), [rectangle(center, 4.0, epsilon)]), (rectangle(center, 2.0, epsilon), [rectangle(center, 1.0, epsilon)])]),
            epsilon,
        ));
        let sites = centers.iter().flat_map(|center| [4.5, 3.0, 1.5, 0.0].map(|x| Point2::new(center.x + x, center.y))).collect::<Vec<_>>();
        (
            move || must(Triangulation::new(black_box(&boundary), black_box(&sites), epsilon, None)),
            move |result: &Triangulation| {
                let points: &[Point2<f64>] = result.as_ref();
                let triangles: &[[usize; 3]] = result.as_ref();
                let classified: &[Option<usize>] = result.as_ref();
                assert_eq!(points.len(), 18 * grid.pow(2) as usize, "every annulus has eight boundary vertices and one retained site");
                assert_eq!(triangles.len(), 20 * grid.pow(2) as usize, "Euler face count for two constrained annuli per tile");
                let area = triangles
                    .iter()
                    .map(|triangle| {
                        let [first, second, third] = triangle.map(|index| points[index]);
                        let area = (second - first).perp(&(third - first)) * 0.5;
                        assert!(area > 0.0, "CDT must keep positively oriented triangles");
                        let center = Point2::from((first.coords + second.coords + third.coords) / 3.0);
                        let radius = [(center.x / 15.0).round().mul_add(-15.0, center.x), (center.y / 15.0).round().mul_add(-15.0, center.y)].map(f64::abs);
                        let square_distance = radius[0].max(radius[1]);
                        assert!((4.0..=5.0).contains(&square_distance) || (1.0..=2.0).contains(&square_distance), "CDT produced a triangle in a hole");
                        area
                    })
                    .sum::<f64>();
                close(area, 48.0 * f64::from(grid.pow(2)), 1.0e-6);
                assert_eq!(classified.len(), 4 * grid.pow(2) as usize, "every site classified");
                let expected = (0..grid)
                    .cartesian_product(0..grid)
                    .flat_map(|(x, y)| [Some(4.5), None, Some(1.5), None].map(|offset| offset.map(|offset| Point2::new(f64::from(x).mul_add(15.0, offset), f64::from(y) * 15.0))));
                assert!(
                    classified.iter().zip(expected).all(|(site, wanted)| {
                        match (site.map(|index| points[index]), wanted) {
                            (Some(actual), Some(target)) => (actual - target).norm() <= 1.0e-9,
                            (None, None) => true,
                            _ => false,
                        }
                    }),
                    "nested holes must classify each site and preserve its coordinates"
                );
                digest_chunks([points.len() as u64, triangles.len() as u64, classified.iter().flatten().count() as u64].map(u64::to_le_bytes))
            },
        )
    });
}

pub(super) fn register(runner: &mut impl Runner) {
    for count in [100_u32, 10_000] {
        offset_case(runner, count);
    }
    for grid in [3_u32, 12] {
        triangulation_case(runner, grid);
    }
}
