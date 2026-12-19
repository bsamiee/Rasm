use core::cmp::Ordering;
use core::iter;
use std::sync::Arc;

use geo_types::{Coord, LineString, MultiPolygon, Polygon};
use itertools::Itertools as _;
use kurbo::{BezPath, Join, PathEl, PathSeg, Point, Rect, Shape, Stroke, StrokeOpts, flatten, stroke};
use linesweeper::topology::{BinaryWindingNumber, Contour, ContourIdx, OneOfTwo, Topology};
use linesweeper::{BinaryOp, Error, FillRule};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use crate::paths::finite;
use crate::strokes::MiterLimit;
use crate::{LineworkError, Placement, Side};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Region {
    pub mut(self) contours: Arc<[Contour]>,
}

impl Region {
    pub fn new(shape: impl Shape, fill_rule: FillRule, tolerance: StrictlyPositiveFinite) -> Result<Self, LineworkError> {
        let path = shape.into_path(tolerance.get());
        finite(&path)?;
        let open = |elements: &[PathEl]| !matches!(elements.last(), Some(PathEl::ClosePath));
        let closed = match path {
            path if path.subpaths().any(open) => path.subpaths().flat_map(|elements| iter::chain(elements.iter().copied(), open(elements).then_some(PathEl::ClosePath))).collect(),
            path => path,
        };
        Ok(Self { contours: Topology::from_path(&closed, tolerance.get()).map_err(Error::from)?.contours(|&winding| fill_rule.is_inside(winding)).into_contours().collect() })
    }

    pub fn union<'region>(regions: impl IntoIterator<Item = &'region Self>, tolerance: StrictlyPositiveFinite) -> Result<Self, LineworkError> {
        let paths = regions.into_iter().flat_map(|region| region.contours.iter().map(|contour| (&contour.path, ())));
        let topology = Topology::<i32>::from_paths(paths, tolerance.get()).map_err(Error::from)?;
        Ok(Self { contours: topology.contours(|&winding| FillRule::NonZero.is_inside(winding)).into_contours().collect() })
    }

    pub fn transform(&self, affine: Placement) -> Result<Self, LineworkError> {
        let winding = affine.determinant().total_cmp(&0.0);
        self.contours
            .iter()
            .map(|contour| {
                let moved = *affine * &contour.path;
                let path = match winding {
                    Ordering::Less => moved.reverse_subpaths(),
                    Ordering::Equal | Ordering::Greater => moved,
                };
                finite(&path).map(|()| Contour { path, parent: contour.parent, outer: contour.outer })
            })
            .collect::<Result<Arc<[_]>, _>>()
            .map(|contours| Self { contours })
            .map_err(LineworkError::from)
    }
}

impl Shape for Region {
    type PathElementsIter<'iter> = impl Iterator<Item = PathEl> + 'iter;

    fn path_elements(&self, _tolerance: f64) -> Self::PathElementsIter<'_> { self.contours.iter().flat_map(|contour| contour.path.iter()) }

    fn area(&self) -> f64 { self.contours.iter().map(|contour| contour.path.area()).sum() }

    fn perimeter(&self, accuracy: f64) -> f64 { self.contours.iter().map(|contour| contour.path.perimeter(accuracy)).sum() }

    fn winding(&self, pt: Point) -> i32 { self.contours.iter().map(|contour| contour.path.winding(pt)).sum() }

    fn bounding_box(&self) -> Rect { self.contours.iter().map(|contour| contour.path.bounding_box()).reduce(|left, right| left.union(right)).unwrap_or_default() }

    fn as_rect(&self) -> Option<Rect> {
        let path = match &self.contours {
            [Contour { path, outer: true, .. }] => Some(path),
            [Contour { outer: false, .. }] | [] | [_, _, ..] => None,
        }?;
        let bounds = path.bounding_box();
        let sides = [
            Rect::new(bounds.x0, bounds.y0, bounds.x1, bounds.y0),
            Rect::new(bounds.x1, bounds.y0, bounds.x1, bounds.y1),
            Rect::new(bounds.x0, bounds.y1, bounds.x1, bounds.y1),
            Rect::new(bounds.x0, bounds.y0, bounds.x0, bounds.y1),
        ];
        let direction = |p0: Point, p1: Point| {
            let span = Rect::from_points(p0, p1);
            iter::zip(&sides, [p1.x > p0.x, p1.y > p0.y, p1.x < p0.x, p1.y < p0.y]).find_map(|(side, forward)| side.contains_rect(span).then_some(forward))
        };
        let (_, corners) = path.segments().try_fold((None, 0_usize), |(winding, corners), segment| match segment {
            PathSeg::Line(kurbo::Line { p0, p1 }) if p0 == p1 => Some((winding, corners)),
            PathSeg::Line(kurbo::Line { p0, p1 }) => {
                let next = direction(p0, p1)?;
                winding.is_none_or(|held| held == next).then_some((Some(next), corners + usize::from(p0 == bounds.origin())))
            }
            PathSeg::Quad(_) | PathSeg::Cubic(_) => None,
        })?;
        (bounds.width() > 0.0 && bounds.height() > 0.0 && corners == 1).then_some(bounds)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn boolean<'tools>(target: &Region, tools: impl IntoIterator<Item = &'tools Region>, op: BinaryOp, tolerance: StrictlyPositiveFinite) -> Result<Region, LineworkError> {
    let paths = iter::chain(target.contours.iter().map(|contour| (&contour.path, OneOfTwo::A)), tools.into_iter().flat_map(|tool| tool.contours.iter().map(|contour| (&contour.path, OneOfTwo::B))));
    let topology = Topology::<BinaryWindingNumber>::from_paths(paths, tolerance.get()).map_err(Error::from)?;
    let inside = |winding: &BinaryWindingNumber| {
        let [left, right] = [winding.shape_a, winding.shape_b].map(|winding| FillRule::NonZero.is_inside(winding));
        match op {
            BinaryOp::Union => left || right,
            BinaryOp::Intersection => left && right,
            BinaryOp::Difference => left && !right,
            BinaryOp::Xor => left != right,
        }
    };
    Ok(Region { contours: topology.contours(inside).into_contours().collect() })
}

pub fn offset(region: &Region, distance: PositiveFinite, side: Side, join: Join, miter_limit: MiterLimit, tolerance: StrictlyPositiveFinite) -> Result<Region, LineworkError> {
    let band = Region::new(
        stroke(region.path_elements(0.0), &Stroke::new(2.0_f64 * distance.get()).with_join(join).with_miter_limit(miter_limit.into_inner()), &StrokeOpts::default(), tolerance.get()),
        FillRule::NonZero,
        tolerance,
    )?;
    boolean(
        region,
        [&band],
        match side {
            Side::Outside => BinaryOp::Union,
            Side::Inside => BinaryOp::Difference,
        },
        tolerance,
    )
}

pub(crate) fn coord(point: Point) -> Coord<f64> { Coord::from(<(f64, f64)>::from(point)) }

pub(crate) fn flattened(elements: impl IntoIterator<Item = PathEl>, tolerance: StrictlyPositiveFinite) -> LineString<f64> {
    let mut line = LineString::new(Vec::new());
    flatten(elements, tolerance.get(), |element| match element {
        PathEl::MoveTo(point) | PathEl::LineTo(point) | PathEl::QuadTo(_, point) | PathEl::CurveTo(_, _, point) => line.0.push(coord(point)),
        PathEl::ClosePath => line.close(),
    });
    line
}

pub(crate) fn polygons(region: &Region, tolerance: StrictlyPositiveFinite) -> MultiPolygon<f64> {
    let ring = |path: &BezPath| flattened(path.iter(), tolerance);
    let holes = region
        .contours
        .iter()
        .filter_map(|contour| match contour {
            Contour { path, parent: Some(ContourIdx(parent)), outer: false } => Some((*parent, path)),
            Contour { .. } => None,
        })
        .into_group_map();
    region
        .contours
        .iter()
        .enumerate()
        .filter(|(_, contour)| contour.outer)
        .map(|(index, contour)| Polygon::new(ring(&contour.path), holes.get(&index).into_iter().flatten().map(|path| ring(path)).collect()))
        .collect()
}
