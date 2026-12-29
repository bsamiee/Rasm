use core::iter;

use color::{AlphaColor, Srgb};
use kurbo::{Affine, BezPath, Point, Rect, Shape, Vec2};
use linesweeper::FillRule;
use nonempty_collections::NEVec;
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::{Linetype, Pen};
use rasm_drawing::{Color, Element, LineworkError, Path, Placement, transform};
use strict_num::NormalizedF64;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::radian;
use uom::si::f64::Angle;
use validated::Validated;

use crate::errors::{DraftingError, Feature, validated};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Graphics {
    pub elements: Vec<Element> = Vec::new(),
    pub masks: Vec<Region> = Vec::new(),
}

impl Graphics {
    pub(crate) fn transformed(self, affine: Affine) -> Result<Self, NEVec<DraftingError>> {
        match affine {
            affine if affine == Affine::IDENTITY => Ok(self),
            affine => {
                let placement = Placement::try_new(affine).map_err(DraftingError::from)?;
                validated(transform(self.elements, placement).map_err(DraftingError::linework))
                    .map2(self.masks.iter().map(|mask| mask.transform(placement).map_err(DraftingError::from)).collect(), |elements, masks| Self { elements, masks })
                    .ok()
            }
        }
    }

    #[must_use]
    pub fn bounds(&self, frame: Affine) -> Rect { self.extent(frame).unwrap_or_default() }

    pub(crate) fn extent(&self, frame: Affine) -> Option<Rect> {
        let paths = self.masks.iter().flat_map(|mask| mask.contours.iter().map(|contour| &contour.path));
        match frame.as_coeffs() {
            [_, 0.0, 0.0, _, _, _] | [0.0, _, _, 0.0, _, _] => paths.map(|path| frame.transform_rect_bbox(path.bounding_box())).reduce(|left, right| left.union(right)),
            _ => paths.flat_map(BezPath::segments).map(|segment| (frame * segment).bounding_box()).reduce(|left, right| left.union(right)),
        }
    }
}

impl FromIterator<Self> for Graphics {
    fn from_iter<I>(iter: I) -> Self
    where I: IntoIterator<Item = Self> {
        let mut items = iter.into_iter();
        let Self { mut elements, mut masks } = items.next().unwrap_or_default();
        items.for_each(|item| {
            elements.extend(item.elements);
            masks.extend(item.masks);
        });
        Self { elements, masks }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn joined(
    elements: impl IntoIterator<Item = Result<Element, DraftingError>>,
    graphics: impl IntoIterator<Item = Result<Graphics, NEVec<DraftingError>>>,
) -> Result<Graphics, NEVec<DraftingError>> {
    iter::once(elements.into_iter().collect::<Validated<Vec<_>, _>>().map(|elements| Graphics { elements, .. })).chain(graphics.into_iter().map(validated)).collect::<Validated<Graphics, _>>().ok()
}

pub(crate) fn colored(color: AlphaColor<Srgb>) -> Result<(Color, NormalizedF64), DraftingError> {
    let (opaque, alpha) = color.split();
    NormalizedF64::new(f64::from(alpha)).map(|opacity| (Color::Srgb(opaque), opacity)).ok_or(DraftingError::Unsupported(Feature::Opacity))
}

pub(crate) fn filled(shape: impl Shape, fill_rule: FillRule, color: Color, opacity: NormalizedF64, tolerance: StrictlyPositiveFinite) -> Result<Element, DraftingError> {
    Region::new(shape, fill_rule, tolerance).map(|region| Element::Fill { region, color, opacity }).map_err(DraftingError::from)
}

pub(crate) fn stroked(shape: BezPath, pen: &Pen, linetype: Option<Linetype>) -> Result<Element, DraftingError> {
    Path::try_new(shape).map(|path| Element::Stroke { path, pen: pen.clone(), linetype }).map_err(|error| LineworkError::from(error).into())
}

pub(crate) fn located(placement: Placement, at: Point, angle: Angle) -> (Point, Vec2) { (*placement * at, directed(*placement, Vec2::from_angle(angle.get::<radian>()))) }

pub(crate) fn directed(affine: Affine, direction: Vec2) -> Vec2 { (affine.with_translation(Vec2::ZERO) * direction.to_point()).to_vec2() }

pub(crate) fn oriented(origin: Point, direction: Vec2) -> Affine { Affine::rotate(direction.atan2()).then_translate(origin.to_vec2()) }

pub(crate) fn readable(direction: Vec2) -> Vec2 {
    let vertical = direction.x.abs() <= direction.y.abs() * (f64::EPSILON * 64.0);
    match direction {
        Vec2 { y, .. } if vertical && y <= 0.0 => direction,
        Vec2 { x, .. } if !vertical && x > 0.0 => direction,
        flipped => -flipped,
    }
}
