use enum_map::EnumMap;
use itertools::{Itertools as _, iproduct};
use kurbo::{BezPath, ParamCurve as _, Point, Rect, Shape as _, Vec2};
use nalgebra::{Isometry3, Orthographic3, Point2, Unit, UnitVector3, Vector3};
use nonempty_collections::NEVec;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_drawing::strokes::{Linetype, Pen};
use rasm_drawing::views::{Body, Class, Edge, EdgeKind, Face, Projection, View, ViewError, shadows, strokes};
use rasm_drawing::{Deflection, Visibility};
use rasm_mesh::{Extrusion, Solid};
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;
use uom::si::angle::radian;
use uom::si::f64::Angle;

use super::{INK, ROW, TOLERANCE, grid_origin, key, stroke_paths};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Elevation {
    Sparse,
    Overdraw,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const BAY: f64 = 16.0;
const PANEL: f64 = 12.0;
const FIN: f64 = 1.0;
const LAYERS: u32 = 5;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Panel {
    bounds: Rect,
    depth: f64,
}

impl Panel {
    fn body(self) -> Body {
        let vertices = self.bounds.path_elements(0.0).filter_map(|element| element.end_point()).map(|point| Vector::new(point.x, point.y, self.depth)).collect();
        Body::Surface(must(TriMesh::new(vertices, vec![[0, 1, 2], [0, 2, 3]])))
    }
}

struct Facade {
    bodies: Vec<Body>,
    projection: Projection,
    crease: Deflection,
    expected: Vec<[u64; 5]>,
    visible: usize,
}

struct Overdrawn {
    edges: Vec<Edge>,
    styles: EnumMap<Class, (Pen, Option<Linetype>)>,
    expected: Vec<[u64; 4]>,
}

struct Facing {
    view: View,
    area: f64,
}

struct Sunlit {
    view: View,
    sun: UnitVector3<f64>,
    bays: u32,
}

struct Finned {
    view: View,
    fins: usize,
}

impl Sunlit {
    fn checked(&self, cast: &Result<Vec<Face>, NEVec<ViewError>>) -> Result<u64, Refused> {
        let shaded = cast.as_ref().map_err(Refused::joining("shadows refused the view"))?.iter().map(|face| (face.body, &face.region)).into_group_map();
        let epsilon = TOLERANCE.get();
        let probes = [(2.25, 4.25), (3.75, 4.25), (2.25, 5.75), (3.75, 5.75), (1.0, 5.0), (5.0, 5.25), (3.0, 3.25), (3.0, 7.0)];
        (0..self.bays).try_for_each(|index| {
            let origin = grid_origin(index, BAY);
            let parts = shaded.get(&(2 * index).strict_cast::<usize>()).or_refuse("each receiver holds shade")?;
            let coverage = probes.iter().enumerate().map(|(probe, &(x, y))| u64::from(parts.iter().any(|region| region.winding(Point::new(origin.x + x, origin.y + y)) != 0)) << probe).sum::<u64>();
            Refused::equal(coverage, 0b1111, "shade falls two metres left of its blocker")?;
            Refused::near(parts.iter().map(|region| region.area().abs()).sum::<f64>(), 4.0, 112.0 * epsilon, "each receiver holds four square metres of shade")
        })?;
        Refused::unless(
            shaded.iter().filter(|(body, _)| !body.is_multiple_of(2)).all(|(_, parts)| parts.iter().map(|region| region.area().abs()).sum::<f64>() <= 16.0 * epsilon),
            "sun-facing blockers keep boundary slivers alone",
        )?;
        Ok(digest([u64::from(self.bays).to_le_bytes()]))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn panels(bays: u32, layers: u32, inset: f64) -> impl Iterator<Item = (u32, Panel)> + Clone {
    (0..bays).flat_map(move |index| {
        let bounds = Rect::from_origin_size(grid_origin(index, BAY), (PANEL, PANEL));
        (0..layers).map(move |layer| (layer, Panel { bounds: bounds.inset(-inset * f64::from(layer)), depth: f64::from(layer).mul_add(-2.0, -2.0) }))
    })
}

fn projection(bays: u32) -> Projection { Projection::Parallel { volume: Orthographic3::new(-1.0, BAY * f64::from(ROW), -1.0, BAY * f64::from(bays.div_ceil(ROW)), 1.0, 32.0), .. } }

fn crease() -> Deflection { must(Deflection::try_new(Angle::new::<radian>(0.35))) }

fn view(bodies: Vec<Body>, bays: u32) -> View {
    must(View::new(Isometry3::identity(), projection(bays), bodies, crease(), TOLERANCE, None).map_err(Refused::joining("view refused the fixture bodies")))
}

fn spans(path: &BezPath) -> impl Iterator<Item = [Point; 2]> {
    path.segments().filter(|segment| segment.start().distance(segment.end()) > TOLERANCE.get()).map(|segment| [segment.start(), segment.end()])
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    const EDGES: [u32; 2] = [1_000, 100_000];
    const BAYS: [u32; 2] = [10, 1_000];
    Case::per_call(
        iproduct!(Elevation::VARIANTS, EDGES),
        |(&elevation, count)| Id::new("hidden-line", elevation.into(), Size::new(u64::from(count), "edges")),
        |(&elevation, count)| {
            let copies = match elevation {
                Elevation::Sparse => 1,
                Elevation::Overdraw => LAYERS,
            };
            let bays = count / (4 * copies);
            let panels = panels(bays, copies, 1.0);
            Facade {
                bodies: panels.clone().map(|(_, panel)| panel.body()).collect(),
                projection: projection(bays),
                crease: crease(),
                expected: panels
                    .flat_map(|(layer, panel)| {
                        let front = u64::from(layer == 0);
                        panel.bounds.path_segments(0.0).map(move |side| {
                            let [x0, y0, x1, y1] = must(key([side.start(), side.end()]).ok_or("fixture side off the grid"));
                            [front, x0, y0, x1, y1]
                        })
                    })
                    .sorted_unstable()
                    .collect(),
                visible: (4 * bays).strict_cast::<usize>(),
            }
        },
        |facade| facade.bodies.clone(),
        |facade, bodies| View::new(Isometry3::identity(), facade.projection, bodies, facade.crease, TOLERANCE, None),
        |facade, built| {
            let view = built.as_ref().map_err(Refused::joining("view refused the facade"))?;
            let found = view.edges().map_err(Refused::joining("edges refused the view"))?;
            let mut keys = found
                .iter()
                .flat_map(|edge| {
                    let front = u64::from(edge.class.visibility == Visibility::Visible);
                    spans(&edge.path).map(move |ends| {
                        let [x0, y0, x1, y1] = key(ends)?;
                        Some([front, x0, y0, x1, y1])
                    })
                })
                .collect::<Option<Vec<_>>>()
                .or_refuse("edge off the fixture grid")?;
            Refused::unless(found.iter().all(|edge| edge.class.kind == EdgeKind::Boundary), "disjoint panels hold boundary features alone")?;
            Refused::equal(keys.iter().filter(|&&[front, ..]| front == 1).count(), facade.visible, "front-most segment count")?;
            keys.sort_unstable();
            Refused::unless(keys == facade.expected, "visible and hidden edges match the analytic facade")?;
            Ok(digest(facade.expected.iter().flatten().map(|word| word.to_le_bytes())))
        },
    )
    .map(Case::pooled)
    .chain(
        Case::per_call(
            EDGES,
            |count| Id::new("view-strokes", Elevation::Overdraw.into(), Size::new(u64::from(count), "edges")),
            |count| {
                let bays = count / (4 * LAYERS);
                let stacked = view(panels(bays, LAYERS, 0.0).map(|(_, panel)| panel.body()).collect(), bays);
                Overdrawn {
                    edges: must(stacked.edges().map_err(Refused::joining("edges refused the fixture view"))),
                    styles: EnumMap::from_fn(|class: Class| {
                        (
                            match class.visibility {
                                Visibility::Visible => Pen { width: as_const!(PositiveFinite, 0.35), color: INK, .. },
                                Visibility::Hidden => Pen { width: as_const!(PositiveFinite, 0.18), color: INK, .. },
                            },
                            None,
                        )
                    }),
                    expected: panels(bays, 1, 0.0)
                        .flat_map(|(_, panel)| panel.bounds.path_segments(0.0))
                        .map(|side| must(key([side.start(), side.end()]).ok_or("fixture side off the grid")))
                        .sorted_unstable()
                        .collect(),
                }
            },
            |overdrawn| overdrawn.edges.clone(),
            |overdrawn, edges| strokes(edges, &overdrawn.styles, TOLERANCE),
            |overdrawn, drawn| {
                let drawn = drawn.as_ref().map_err(Refused::joining("strokes refused the edges"))?;
                let mut keys = stroke_paths(drawn).flat_map(|path| spans(path).map(key)).collect::<Option<Vec<_>>>().or_refuse("stroke off the fixture grid")?;
                keys.sort_unstable();
                Refused::unless(keys == overdrawn.expected, "no coincident stroke remains")?;
                Ok(digest(overdrawn.expected.iter().flatten().map(|word| word.to_le_bytes())))
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            EDGES,
            |count| Id::new("visible-faces", "facade", Size::new(u64::from(count), "edges")),
            |count| {
                let bays = count / 4;
                Facing { view: view(panels(bays, 1, 0.0).map(|(_, panel)| panel.body()).collect(), bays), area: PANEL * PANEL * f64::from(bays) }
            },
            |facing| facing.view.faces(),
            |facing, found| {
                let found = found.as_ref().map_err(Refused::joining("faces refused the view"))?;
                Refused::near(found.iter().map(|face| face.region.area().abs()).sum::<f64>(), facing.area, 1.0e-6 * facing.area, "visible face areas sum to the silhouette")?;
                Ok(digest([found.len().to_le_bytes()]))
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            BAYS,
            |count| Id::new("shadows", "brise-soleil", Size::new(u64::from(count), "bays")),
            |count| Sunlit {
                view: view(
                    (0..count)
                        .flat_map(|index| {
                            let origin = grid_origin(index, BAY);
                            [Panel { bounds: Rect::from_origin_size(origin, (PANEL, PANEL)), depth: -4.0 }, Panel {
                                bounds: Rect::from_origin_size(origin + Vec2::new(4.0, 4.0), (2.0, 2.0)),
                                depth: -2.0,
                            }]
                            .map(Panel::body)
                        })
                        .collect(),
                    count,
                ),
                sun: Unit::new_normalize(Vector3::new(1.0, 0.0, 1.0)),
                bays: count,
            },
            |sunlit| shadows(&sunlit.view, sunlit.sun, None),
            Sunlit::checked,
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            BAYS,
            |count| Id::new("sections", "brise-soleil", Size::new(u64::from(count), "bays")),
            |count| Finned {
                view: view(
                    (0..count)
                        .map(|index| {
                            let Point { x, y } = grid_origin(index, BAY);
                            let profile = [[Point2::new(x, y), Point2::new(x + PANEL, y), Point2::new(x + PANEL, y + FIN), Point2::new(x, y + FIN)]];
                            Body::Solid(must(must(Solid::extrude(profile, -6.0, Extrusion { .. }, None)).ok_or("fin profile extrudes to a solid")))
                        })
                        .collect(),
                    count,
                ),
                fins: count.strict_cast::<usize>(),
            },
            |finned| finned.view.sections(),
            |finned, cut| {
                let cut = cut.as_ref().map_err(Refused::joining("sections refused the view"))?;
                Refused::equal(cut.len(), finned.fins, "one section per fin")?;
                Refused::unless(cut.iter().map(|(body, _)| body).all_unique(), "each fin cuts once")?;
                cut.iter().try_for_each(|(_, region)| {
                    Refused::near(region.area().abs(), PANEL * FIN, 1.0e-6, "section area equals the fin profile")?;
                    Refused::near(region.perimeter(TOLERANCE.get()), 2.0 * (PANEL + FIN), 1.0e-6, "cut length equals the fin perimeter")
                })?;
                Ok(digest([cut.len().to_le_bytes()]))
            },
        )
        .map(Case::pooled),
    )
}
