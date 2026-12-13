use core::hint::black_box;
use core::iter;

use itertools::Itertools as _;
use kurbo::{ParamCurve as _, Point, Rect, Shape as _};
use nalgebra::{Isometry3, Orthographic3, Unit, Vector3};
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use rasm_bench::must;
use rasm_drawing::{Deflection, EdgeKind, Visibility};
use rasm_drawing_views::{Body, Projection, View, edges, shadows};
use uom::si::angle::radian;
use uom::si::f64::Angle;

use super::{Case, Measurement, Prepared, checked_keys, coordinate, segment_key, tolerance, value};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Elevation {
    Sparse,
    Overdraw,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
struct Panel {
    bounds: Rect,
    depth: f64,
}

impl Panel {
    fn mesh(self) -> Body {
        let Rect { x0, y0, x1, y1 } = self.bounds;
        let vertices = [(x0, y0), (x1, y0), (x1, y1), (x0, y1)].map(|(x, y)| Vector::new(x, y, self.depth)).to_vec();
        Body::Surface(must(TriMesh::new(vertices, vec![[0, 1, 2], [0, 2, 3]])))
    }

    fn boundary(self) -> impl Iterator<Item = [Point; 2]> {
        let Rect { x0, y0, x1, y1 } = self.bounds;
        let corners = [(x0, y0), (x1, y0), (x1, y1), (x0, y1)].map(Point::from);
        iter::zip(corners, corners.into_iter().cycle().skip(1)).map(<[Point; 2]>::from)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    let elevation_view = |count: u32, elevation: Elevation| {
        let visibility_key = |ends: [Point; 2], visibility: Visibility| {
            let [x0, y0, x1, y1] = segment_key(ends);
            [u64::from(visibility == Visibility::Visible), x0, y0, x1, y1]
        };
        let copies = match elevation {
            Elevation::Sparse => 1,
            Elevation::Overdraw => 5,
        };
        let bays = count / (4 * copies);
        let panels = (0..bays)
            .flat_map(|index| {
                let origin = bay(index);
                (0..copies).map(move |layer| {
                    let inset = f64::from(layer);
                    Panel { bounds: Rect::new(origin.x + inset, origin.y + inset, origin.x + 12.0 - inset, origin.y + 12.0 - inset), depth: 2.0_f64.mul_add(-inset, -2.0) }
                })
            })
            .collect::<Vec<_>>();
        let bodies = panels.iter().copied().map(Panel::mesh).collect::<Vec<_>>();
        let expected = panels.iter().copied().enumerate().flat_map(move |(index, panel)| {
            let visibility = if index.is_multiple_of(must(usize::try_from(copies))) { Visibility::Visible } else { Visibility::Hidden };
            panel.boundary().map(move |ends| visibility_key(ends, visibility))
        });
        let projection = projection(bays);
        Prepared::new(
            move || value(edges(&view(black_box(bodies.clone()), black_box(projection)))),
            |actual| {
                assert!(actual.iter().all(|edge| edge.class.kind == EdgeKind::Boundary), "disjoint façade panels have boundary features only");
                let visible = actual
                    .iter()
                    .filter(|edge| edge.class.visibility == Visibility::Visible)
                    .flat_map(|edge| edge.path.segments())
                    .filter(|segment| segment.start().distance(segment.end()) > tolerance().get())
                    .count();
                assert_eq!(visible, must(usize::try_from(bays * 4)), "front-most façade segment count");
                checked_keys(
                    expected,
                    actual.iter().flat_map(|edge| {
                        edge.path
                            .segments()
                            .filter(|segment| segment.start().distance(segment.end()) > tolerance().get())
                            .map(|segment| visibility_key([segment.start(), segment.end()], edge.class.visibility))
                    }),
                )
            },
        )
    };
    [5_000, 80_000]
        .into_iter()
        .flat_map(move |count| {
            [("sparse", Elevation::Sparse), ("overdraw", Elevation::Overdraw)]
                .map(|(name, elevation)| Case::new(format!("hlr/{name}/{count}"), Measurement::Native, move || elevation_view(count, elevation)))
        })
        .chain([50, 500].map(|bays| Case::new(format!("shadows/brise-soleil/{bays}"), Measurement::Timing, move || sunward(bays))))
}

fn bay(index: u32) -> Point { Point::new(f64::from(index % 128) * 16.0, f64::from(index / 128) * 16.0) }

fn projection(bays: u32) -> Projection { Projection::Parallel { volume: Orthographic3::new(-1.0, 2048.0, -1.0, 16.0 * f64::from(bays.div_ceil(128)), 1.0, 32.0), .. } }

fn view(bodies: Vec<Body>, projection: Projection) -> View { value(View::new(Isometry3::identity(), projection, bodies, must(Deflection::try_new(Angle::new::<radian>(0.35))), tolerance(), None)) }

fn sunward(bays: u32) -> Prepared {
    let bodies = (0..bays)
        .flat_map(|index| {
            let Point { x, y } = bay(index);
            [Panel { bounds: Rect::new(x, y, x + 12.0, y + 12.0), depth: -4.0 }, Panel { bounds: Rect::new(x + 4.0, y + 4.0, x + 6.0, y + 6.0), depth: -2.0 }].map(Panel::mesh)
        })
        .collect();
    let receiver = view(bodies, projection(bays));
    let sun = Unit::new_normalize(Vector3::new(1.0, 0.0, 1.0));
    Prepared::new(
        move || value(shadows(black_box(&receiver), black_box(sun), None)),
        |faces| {
            let areas = faces.iter().sorted_by_key(|face| face.body).chunk_by(|face| face.body);
            let actual = areas.into_iter().filter_map(|(body, parts)| {
                let regions = parts.map(|face| &face.region).collect::<Vec<_>>();
                let area = regions.iter().map(|region| region.area().abs()).sum::<f64>();
                let epsilon = tolerance().get();
                if body.is_multiple_of(2) {
                    let origin = bay(must(u32::try_from(body / 2)));
                    let probes = [(2.25, 4.25), (3.75, 4.25), (2.25, 5.75), (3.75, 5.75), (1.0, 5.0), (5.0, 5.25), (3.0, 3.25), (3.0, 7.0)];
                    let coverage =
                        probes.into_iter().enumerate().map(|(index, (x, y))| u64::from(regions.iter().any(|region| region.winding(Point::new(origin.x + x, origin.y + y)) != 0)) << index).sum::<u64>();
                    assert_eq!(coverage, 0b1111, "shade falls two metres left of its blocker in receiver bay {body}");
                    assert!((area - 4.0).abs() < 2.0 * epsilon * (48.0 + 8.0), "receiver {body} has four square metres of shade within the dual-projection boundary tolerance, observed {area}");
                    Some([must(u64::try_from(body)), coordinate(area.round()), coverage])
                } else {
                    assert!(area <= 2.0 * epsilon * 8.0, "sun-facing blocker {body} retains only boundary slivers from the two snapped projections, observed shaded area {area}");
                    None
                }
            });
            checked_keys((0..bays).map(|index| [u64::from(index) * 2, coordinate(4.0), 0b1111]), actual)
        },
    )
}
