use core::iter;
use std::sync::Arc;

use i_overlay::core::fill_rule::FillRule;
use i_overlay::core::overlay_rule::OverlayRule;
use i_overlay::float::single::SingleFloatOverlay as _;
use i_overlay::i_shape::base::data::{Paths, Shapes};
use kurbo::{BezPath, DEFAULT_ACCURACY, PathEl, Shape as _, flatten};
use rstar::{AABB, Envelope as _};
use typst::layout::{Abs, GroupItem, Point, Rect, Transform};
use typst::visualize::Curve;
use typst_utils::Numeric;

use crate::layout::curve::elements;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Clip<'frame> {
    parent: Option<Arc<Self>>,
    pub(crate) curve: &'frame Curve,
    pub(crate) transform: Transform,
    pub(crate) path: BezPath,
    boundary: Vec<AABB<[f64; 2]>>,
    fill: Paths<[f64; 2]>,
}

impl<'frame> Clip<'frame> {
    pub(crate) fn descend(parent: Option<Arc<Self>>, group: &'frame GroupItem, transform: Transform) -> Option<Arc<Self>> {
        let project = |point: Point| kurbo_point(point.transform_inf(transform));
        let path = |curve: &Curve| {
            elements(curve, project)
                .scan((project(Point::zero()), false), |(origin, open), entry| {
                    Some(match entry {
                        PathEl::MoveTo(to) => {
                            *origin = to;
                            *open = true;
                            [None, Some(entry)]
                        }
                        PathEl::ClosePath => [None, core::mem::take(open).then_some(entry)],
                        _ => [(!core::mem::replace(open, true)).then_some(PathEl::MoveTo(*origin)), Some(entry)],
                    })
                })
                .flatten()
                .flatten()
                .collect::<BezPath>()
        };
        match group.clip.as_ref().map(|curve| (curve, path(curve))) {
            Some((curve, native)) if !native.is_empty() && native.is_finite() => Some(Arc::new(Self::new(parent, curve, transform, &native))),
            _ => parent,
        }
    }

    fn new(parent: Option<Arc<Self>>, curve: &'frame Curve, transform: Transform, native: &BezPath) -> Self {
        let path: BezPath = native.subpaths().flat_map(|path| iter::chain(path.iter().copied(), (!matches!(path.last(), Some(PathEl::ClosePath))).then_some(PathEl::ClosePath))).collect();
        let control = path.control_box();
        let tolerance = DEFAULT_ACCURACY.max(control.width().max(control.height()) * f64::from(f32::EPSILON));
        let boundary = path
            .segments()
            .map(|segment| {
                let bounds = segment.bounding_box();
                AABB::from_corners([bounds.x0, bounds.y0], [bounds.x1, bounds.y1])
            })
            .collect();
        let contours: Paths<[f64; 2]> = path
            .subpaths()
            .map(|subpath| {
                let mut points = Vec::new();
                flatten(subpath.iter().copied(), tolerance, |element| {
                    points.extend(element.end_point().map(|point| [point.x, point.y]));
                });
                points
            })
            .collect();
        let fill = match &parent {
            Some(parent) => parent.fill.overlay_as::<i64>(&contours, OverlayRule::Intersect, FillRule::NonZero).into_iter().flatten().collect(),
            None => contours,
        };
        Self { parent, curve, transform, path, boundary, fill }
    }

    pub(crate) fn ancestors(&self) -> impl Iterator<Item = &Self> { iter::successors(Some(self), |clip| clip.parent.as_deref()) }
}

pub(crate) struct Coverage {
    pub(crate) quad: [Point; 4],
    pub(crate) visible: Option<Shapes<[f64; 2]>>,
}

impl Coverage {
    pub(crate) fn project(transform: Transform, clip: Option<&Clip<'_>>, rect: Rect) -> Option<Self> {
        let Transform { sx, sy, kx, ky, .. } = transform;
        (rect.min.x < rect.max.x && rect.min.y < rect.max.y && sx * sy != kx * ky).then_some(())?;
        let quad = corners(rect).map(|point| point.transform_inf(transform));
        quad.into_iter().all(Numeric::is_finite).then_some(())?;
        let visible = match clip {
            None => None,
            Some(nearest) => {
                let points = quad.map(coordinates);
                let bounds = AABB::from_points(&points);
                let crossing = nearest.ancestors().try_fold(false, |crossing, ancestor| {
                    let touches = ancestor.boundary.iter().any(|segment| bounds.intersects(segment));
                    (touches || ancestor.path.contains(kurbo_point(quad[0]))).then_some(crossing || touches)
                })?;
                let shapes = crossing.then(|| points.overlay_as::<i64>(&nearest.fill, OverlayRule::Intersect, FillRule::NonZero));
                shapes.as_ref().is_none_or(|fill| !fill.is_empty()).then_some(shapes)?
            }
        };
        Some(Self { quad, visible })
    }

    pub(crate) fn bounds(&self) -> Rect {
        match &self.visible {
            Some(shapes) => {
                let bounds = AABB::from_points(shapes.iter().flatten().flatten());
                let point = |[x, y]: [f64; 2]| Point::new(Abs::pt(x), Abs::pt(y));
                Rect::new(point(bounds.lower()), point(bounds.upper()))
            }
            None => {
                let [first, second, third, fourth] = self.quad;
                Rect::new(first.min(second).min(third).min(fourth), first.max(second).max(third).max(fourth))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECTANGLES]

pub(crate) fn intersect(clip: Rect, ink: Rect) -> Option<Rect> {
    let rect = Rect::new(clip.min.max(ink.min), clip.max.min(ink.max));
    rect.size().all(|&length| length > Abs::zero()).then_some(rect)
}

pub(crate) fn union(left: Rect, right: Rect) -> Rect { Rect::new(left.min.min(right.min), left.max.max(right.max)) }

pub(crate) const fn corners(Rect { min, max }: Rect) -> [Point; 4] { [min, Point::new(max.x, min.y), max, Point::new(min.x, max.y)] }

// --- [COORDINATES]

pub(crate) fn coordinates(point: Point) -> [f64; 2] { [point.x.to_pt(), point.y.to_pt()] }

pub(crate) fn kurbo_point(point: Point) -> kurbo::Point { kurbo::Point::new(point.x.to_pt(), point.y.to_pt()) }
