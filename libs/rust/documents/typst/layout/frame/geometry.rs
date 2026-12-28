use core::iter;
use std::sync::Arc;

use i_overlay::core::fill_rule::FillRule;
use i_overlay::core::overlay_rule::OverlayRule;
use i_overlay::float::single::SingleFloatOverlay;
use i_overlay::i_shape::base::data::{Paths, Shapes};
use kurbo::{BezPath, DEFAULT_ACCURACY, PathEl, Shape as _, flatten};
use rstar::{AABB, Envelope as _};
use typst::layout::{Abs, GroupItem, Point, Rect, Transform};
use typst::visualize::Curve;
use typst_utils::Numeric;

use crate::layout::curve::elements;

// --- [CLIPPING] ------------------------------------------------------------------------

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
    pub(crate) fn descend(parent: &Option<Arc<Self>>, group: &'frame GroupItem, transform: Transform) -> Option<Arc<Self>> {
        group.clip.as_ref().and_then(|curve| Self::new(parent.clone(), curve, transform)).map(Arc::new).or_else(|| parent.clone())
    }

    pub(crate) fn ancestors(&self) -> impl Iterator<Item = &Self> {
        iter::successors(Some(self), |clip| clip.parent.as_deref())
    }

    fn new(parent: Option<Arc<Self>>, curve: &'frame Curve, transform: Transform) -> Option<Self> {
        let point = |point: Point| kurbo_point(point.transform_inf(transform));
        let native: BezPath = elements(curve, point).scan((point(Point::zero()), false), |(origin, open), entry| {
            Some(match entry {
                PathEl::MoveTo(to) => {
                    *origin = to;
                    *open = true;
                    [None, Some(entry)]
                }
                PathEl::ClosePath => [None, core::mem::take(open).then_some(entry)],
                _ => [(!core::mem::replace(open, true)).then_some(PathEl::MoveTo(*origin)), Some(entry)],
            })
        }).flatten().flatten().collect();
        (!native.is_empty() && native.is_finite()).then_some(())?;
        let path: BezPath = native.subpaths().flat_map(|path| {
            iter::chain(path.iter().copied(), (!matches!(path.last(), Some(PathEl::ClosePath))).then_some(PathEl::ClosePath))
        }).collect();
        let control = path.control_box();
        let tolerance = DEFAULT_ACCURACY.max(control.width().max(control.height()) * f64::from(f32::EPSILON));
        let boundary = path.segments().map(|segment| {
            let bounds = segment.bounding_box();
            AABB::from_corners([bounds.x0, bounds.y0], [bounds.x1, bounds.y1])
        }).collect();
        let contours: Paths<[f64; 2]> = path.subpaths().map(|subpath| {
            let mut points = Vec::new();
            flatten(subpath.iter().copied(), tolerance, |element| {
                points.extend(element.end_point().map(|point| [point.x, point.y]));
            });
            points
        }).collect();
        let fill = match &parent {
            Some(parent) => parent.fill.overlay_as::<i64>(&contours, OverlayRule::Intersect, FillRule::NonZero).into_iter().flatten().collect(),
            None => contours,
        };
        Some(Self { parent, curve, transform, path, boundary, fill })
    }
}

// --- [COVERAGE] ------------------------------------------------------------------------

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
                let crossing = nearest.ancestors().try_fold(false, |crossing, clip| {
                    let touches = clip.boundary.iter().any(|segment| bounds.intersects(segment));
                    (touches || clip.path.contains(kurbo_point(quad[0]))).then_some(crossing || touches)
                })?;
                match crossing {
                    true => {
                        let shapes = points.overlay_as::<i64>(&nearest.fill, OverlayRule::Intersect, FillRule::NonZero);
                        (!shapes.is_empty()).then_some(())?;
                        Some(shapes)
                    }
                    false => None,
                }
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
                let [a, b, c, d] = self.quad;
                Rect::new(a.min(b).min(c).min(d), a.max(b).max(c).max(d))
            }
        }
    }
}

pub(crate) fn corners(Rect { min, max }: Rect) -> [Point; 4] { [min, Point::new(max.x, min.y), max, Point::new(min.x, max.y)] }

pub(crate) fn coordinates(point: Point) -> [f64; 2] { [point.x.to_pt(), point.y.to_pt()] }

pub(crate) fn kurbo_point(point: Point) -> kurbo::Point { kurbo::Point::new(point.x.to_pt(), point.y.to_pt()) }
