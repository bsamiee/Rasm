use enum_map::EnumMap;
use itertools::{Itertools as _, iproduct};
use kurbo::{BezPath, ParamCurve as _, Point, Rect, Shape as _};
use nalgebra::{Isometry3, Orthographic3, Point2, Unit, UnitVector3, Vector3};
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_drawing::{Class, Deflection, Edge, EdgeKind, Element, Linetype, Pen, Visibility};
use rasm_drawing_views::{Body, Projection, View, edges, faces, sections, shadows, strokes};
use rasm_mesh::{Extrusion, Solid};
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;
use typed_floats::tf64::PositiveFinite;
use uom::si::angle::radian;
use uom::si::f64::Angle;

use super::{INK, TOLERANCE, key};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Elevation {
    Sparse,
    Overdraw,
}

impl Elevation {
    const fn copies(self) -> u32 {
        match self {
            Self::Sparse => 1,
            Self::Overdraw => LAYERS,
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const BAY: f64 = 16.0;
const PANEL: f64 = 12.0;
const FIN: f64 = 1.0;
const DEPTH: f64 = 6.0;
const ROW: u32 = 128;
const LAYERS: u32 = 5;
const CREASE: f64 = 0.35;
const SHADE: u64 = 0b1111;
const PROBES: [(f64, f64); 8] = [(2.25, 4.25), (3.75, 4.25), (2.25, 5.75), (3.75, 5.75), (1.0, 5.0), (5.0, 5.25), (3.0, 3.25), (3.0, 7.0)];
const VISIBLE: Pen = Pen { width: as_const!(PositiveFinite, 0.35), color: INK, .. };
const HIDDEN: Pen = Pen { width: as_const!(PositiveFinite, 0.18), color: INK, .. };

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Panel {
    bounds: Rect,
    depth: f64,
}

impl Panel {
    fn body(self) -> Body {
        let Rect { x0, y0, x1, y1 } = self.bounds;
        Body::Surface(must(TriMesh::new([(x0, y0), (x1, y0), (x1, y1), (x0, y1)].map(|(x, y)| Vector::new(x, y, self.depth)).to_vec(), vec![[0, 1, 2], [0, 2, 3]])))
    }

    fn sides(self) -> impl Iterator<Item = [Point; 2]> {
        let Rect { x0, y0, x1, y1 } = self.bounds;
        [Point::new(x0, y0), Point::new(x1, y0), Point::new(x1, y1), Point::new(x0, y1)].into_iter().circular_tuple_windows().map(<[Point; 2]>::from)
    }
}

struct Facade {
    bodies: Vec<Body>,
    projection: Projection,
    crease: Deflection,
    expected: Vec<[u64; 5]>,
    visible: usize,
}

impl Facade {
    fn new(elevation: Elevation, count: u32) -> Self {
        let copies = elevation.copies();
        let bays = count / (4 * copies);
        let panels = (0..bays)
            .flat_map(|index| {
                let origin = bay(index);
                (0..copies).map(move |layer| {
                    let inset = f64::from(layer);
                    Panel { bounds: Rect::new(origin.x + inset, origin.y + inset, origin.x + PANEL - inset, origin.y + PANEL - inset), depth: 2.0_f64.mul_add(-inset, -2.0) }
                })
            })
            .collect::<Vec<_>>();
        Self {
            bodies: panels.iter().copied().map(Panel::body).collect(),
            projection: projection(bays),
            crease: crease(),
            expected: panels
                .iter()
                .enumerate()
                .flat_map(|(index, panel)| {
                    let front = u64::from(index.is_multiple_of(copies.strict_cast::<usize>()));
                    panel.sides().map(move |ends| {
                        let [x0, y0, x1, y1] = must(key(ends).ok_or("fixture side off the grid"));
                        [front, x0, y0, x1, y1]
                    })
                })
                .sorted_unstable()
                .collect(),
            visible: (4 * bays).strict_cast::<usize>(),
        }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [u32; 2] = [1_000, 100_000];
        iproduct!(Elevation::VARIANTS, SIZES).map(|(&elevation, count)| {
            Case::per_call(
                Id::new("hidden-line", elevation.into(), Size::new(u64::from(count), "edges")),
                Throughput::Elements(u64::from(count)),
                move || Self::new(elevation, count),
                |facade| facade.bodies.clone(),
                |facade, bodies| View::new(Isometry3::identity(), facade.projection, bodies, facade.crease, TOLERANCE, None),
                |facade, built| {
                    let view = built.as_ref().map_err(|errors| Refused::joined("view refused the facade", errors))?;
                    let found = edges(view).map_err(|errors| Refused::joined("edges refused the view", errors))?;
                    let keys = found
                        .iter()
                        .flat_map(|edge| {
                            let front = u64::from(edge.class.visibility == Visibility::Visible);
                            spans(&edge.path).map(move |ends| key(ends).map(|[x0, y0, x1, y1]| [front, x0, y0, x1, y1]))
                        })
                        .collect::<Option<Vec<_>>>()
                        .or_refuse("edge off the fixture grid")?;
                    Refused::unless(found.iter().all(|edge| edge.class.kind == EdgeKind::Boundary), "disjoint panels hold boundary features alone")?;
                    Refused::equal(keys.iter().filter(|[front, ..]| *front == 1).count(), facade.visible, "front-most segment count")?;
                    Refused::unless(keys.into_iter().sorted_unstable().eq(facade.expected.iter().copied()), "visible and hidden edges match the analytic facade")?;
                    Ok(digest(facade.expected.iter().flatten().map(|word| word.to_le_bytes())))
                },
            )
            .pooled()
        })
    }
}

struct Overdrawn {
    edges: Vec<Edge>,
    styles: EnumMap<Class, (Pen, Option<Linetype>)>,
    expected: Vec<[u64; 4]>,
}

impl Overdrawn {
    fn new(count: u32) -> Self {
        let bays = count / (4 * LAYERS);
        let bounds = |index: u32| Rect::from_origin_size(bay(index), (PANEL, PANEL));
        let stacked = view((0..bays).flat_map(|index| (1..=LAYERS).map(move |layer| Panel { bounds: bounds(index), depth: -2.0 * f64::from(layer) }.body())).collect(), bays);
        Self {
            edges: must(edges(&stacked).map_err(|errors| Refused::joined("edges refused the fixture view", errors))),
            styles: EnumMap::from_fn(|class: Class| {
                (
                    match class.visibility {
                        Visibility::Visible => VISIBLE,
                        Visibility::Hidden => HIDDEN,
                    },
                    None,
                )
            }),
            expected: (0..bays).flat_map(|index| Panel { bounds: bounds(index), depth: 0.0 }.sides()).map(|ends| must(key(ends).ok_or("fixture side off the grid"))).sorted_unstable().collect(),
        }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [u32; 2] = [1_000, 100_000];
        SIZES.into_iter().map(|count| {
            Case::per_call(
                Id::new("view-strokes", Elevation::Overdraw.into(), Size::new(u64::from(count), "edges")),
                Throughput::Elements(u64::from(count)),
                move || Self::new(count),
                |overdrawn| overdrawn.edges.clone(),
                |overdrawn, edges| strokes(edges, &overdrawn.styles, TOLERANCE),
                |overdrawn, drawn| {
                    let keys = drawn
                        .as_ref()
                        .map_err(|errors| Refused::joined("strokes refused the edges", errors))?
                        .iter()
                        .filter_map(|element| match element {
                            Element::Stroke { path, .. } => Some(path),
                            _ => None,
                        })
                        .flat_map(|path| spans(path).map(key))
                        .collect::<Option<Vec<_>>>()
                        .or_refuse("stroke off the fixture grid")?;
                    Refused::unless(keys.into_iter().sorted_unstable().eq(overdrawn.expected.iter().copied()), "no coincident stroke remains")?;
                    Ok(digest(overdrawn.expected.iter().flatten().map(|word| word.to_le_bytes())))
                },
            )
            .pooled()
        })
    }
}

struct Facing {
    view: View,
    area: f64,
}

impl Facing {
    fn new(count: u32) -> Self {
        let bays = count / 4;
        Self { view: view((0..bays).map(|index| Panel { bounds: Rect::from_origin_size(bay(index), (PANEL, PANEL)), depth: -2.0 }.body()).collect(), bays), area: PANEL * PANEL * f64::from(bays) }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [u32; 2] = [1_000, 100_000];
        SIZES.into_iter().map(|count| {
            Case::new(
                Id::new("visible-faces", "facade", Size::new(u64::from(count), "edges")),
                Throughput::Elements(u64::from(count)),
                move || Self::new(count),
                |facing| faces(&facing.view),
                |facing, found| {
                    let found = found.as_ref().map_err(|errors| Refused::joined("faces refused the view", errors))?;
                    Refused::near(found.iter().map(|face| face.region.area().abs()).sum::<f64>(), facing.area, 1.0e-6 * facing.area, "visible face areas sum to the silhouette")?;
                    Ok(digest([found.len().to_le_bytes()]))
                },
            )
            .pooled()
        })
    }
}

struct Sunlit {
    view: View,
    sun: UnitVector3<f64>,
    bays: u32,
}

impl Sunlit {
    fn new(bays: u32) -> Self {
        Self {
            view: view(
                (0..bays)
                    .flat_map(|index| {
                        let Point { x, y } = bay(index);
                        [Panel { bounds: Rect::new(x, y, x + PANEL, y + PANEL), depth: -4.0 }, Panel { bounds: Rect::new(x + 4.0, y + 4.0, x + 6.0, y + 6.0), depth: -2.0 }].map(Panel::body)
                    })
                    .collect(),
                bays,
            ),
            sun: Unit::new_normalize(Vector3::new(1.0, 0.0, 1.0)),
            bays,
        }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [u32; 2] = [10, 1_000];
        SIZES.into_iter().map(|count| {
            Case::new(
                Id::new("shadows", "brise-soleil", Size::new(u64::from(count), "bays")),
                Throughput::Elements(u64::from(count)),
                move || Self::new(count),
                |sunlit| shadows(&sunlit.view, sunlit.sun, None),
                |sunlit, cast| {
                    let shaded = cast.as_ref().map_err(|errors| Refused::joined("shadows refused the view", errors))?.iter().map(|face| (face.body, &face.region)).into_group_map();
                    let epsilon = TOLERANCE.get();
                    (0..sunlit.bays).try_for_each(|index| {
                        let origin = bay(index);
                        let parts = shaded.get(&(2 * index).strict_cast::<usize>()).or_refuse("each receiver holds shade")?;
                        let coverage =
                            PROBES.iter().enumerate().map(|(probe, &(x, y))| u64::from(parts.iter().any(|region| region.winding(Point::new(origin.x + x, origin.y + y)) != 0)) << probe).sum::<u64>();
                        Refused::equal(coverage, SHADE, "shade falls two metres left of its blocker")?;
                        Refused::near(parts.iter().map(|region| region.area().abs()).sum::<f64>(), 4.0, 112.0 * epsilon, "each receiver holds four square metres of shade")
                    })?;
                    Refused::unless(
                        shaded.iter().filter(|(body, _)| !body.is_multiple_of(2)).all(|(_, parts)| parts.iter().map(|region| region.area().abs()).sum::<f64>() <= 16.0 * epsilon),
                        "sun-facing blockers keep boundary slivers alone",
                    )?;
                    Ok(digest([u64::from(sunlit.bays).to_le_bytes()]))
                },
            )
            .pooled()
        })
    }
}

struct Finned {
    view: View,
    fins: usize,
}

impl Finned {
    fn new(bays: u32) -> Self {
        Self {
            view: view(
                (0..bays)
                    .map(|index| {
                        let Point { x, y } = bay(index);
                        let profile = [[Point2::new(x, y), Point2::new(x + PANEL, y), Point2::new(x + PANEL, y + FIN), Point2::new(x, y + FIN)]];
                        Body::Solid(must(must(Solid::extrude(profile, -DEPTH, Extrusion { .. }, None)).ok_or("fin profile extrudes to a solid")))
                    })
                    .collect(),
                bays,
            ),
            fins: bays.strict_cast::<usize>(),
        }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [u32; 2] = [10, 1_000];
        SIZES.into_iter().map(|count| {
            Case::new(
                Id::new("sections", "brise-soleil", Size::new(u64::from(count), "bays")),
                Throughput::Elements(u64::from(count)),
                move || Self::new(count),
                |finned| sections(&finned.view),
                |finned, cut| {
                    let cut = cut.as_ref().map_err(|errors| Refused::joined("sections refused the view", errors))?;
                    Refused::equal(cut.len(), finned.fins, "one section per fin")?;
                    Refused::unless(cut.iter().map(|(body, _)| body).all_unique(), "each fin cuts once")?;
                    cut.iter().try_for_each(|(_, region)| {
                        Refused::near(region.area().abs(), PANEL * FIN, 1.0e-6, "section area equals the fin profile")?;
                        Refused::near(region.perimeter(TOLERANCE.get()), 2.0 * (PANEL + FIN), 1.0e-6, "cut length equals the fin perimeter")
                    })?;
                    Ok(digest([cut.len().to_le_bytes()]))
                },
            )
            .pooled()
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn bay(index: u32) -> Point { Point::new(f64::from(index % ROW) * BAY, f64::from(index / ROW) * BAY) }

fn projection(bays: u32) -> Projection { Projection::Parallel { volume: Orthographic3::new(-1.0, BAY * f64::from(ROW), -1.0, BAY * f64::from(bays.div_ceil(ROW)), 1.0, 32.0), .. } }

fn crease() -> Deflection { must(Deflection::try_new(Angle::new::<radian>(CREASE))) }

fn view(bodies: Vec<Body>, bays: u32) -> View {
    must(View::new(Isometry3::identity(), projection(bays), bodies, crease(), TOLERANCE, None).map_err(|errors| Refused::joined("view refused the fixture bodies", errors)))
}

fn spans(path: &BezPath) -> impl Iterator<Item = [Point; 2]> {
    path.segments().filter(|segment| segment.start().distance(segment.end()) > TOLERANCE.get()).map(|segment| [segment.start(), segment.end()])
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> { Facade::cases().chain(Overdrawn::cases()).chain(Facing::cases()).chain(Sunlit::cases()).chain(Finned::cases()) }
