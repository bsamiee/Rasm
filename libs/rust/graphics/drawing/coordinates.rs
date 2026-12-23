use kurbo::Affine;
use nonempty_collections::NEVec;
use uom::si::f64::{Length, LinearNumberDensity};
use validated::Validated;

use crate::hatches::Pattern;
use crate::strokes::Linetype;
use crate::text::{GlyphRun, Text};
use crate::{Element, LineworkError, Path, Target};

// --- [TYPES] ---------------------------------------------------------------------------

#[nutype::nutype(validate(predicate = |length: &Length| length.is_normal() && length.is_sign_positive()), derive(Debug, Clone, Copy, PartialEq, PartialOrd, Deref))]
pub struct PositiveLength(Length);

#[nutype::nutype(validate(predicate = |density: &LinearNumberDensity| density.is_normal() && density.is_sign_positive()), derive(Debug, Clone, Copy, PartialEq, Deref))]
pub struct Resolution(LinearNumberDensity);

#[nutype::nutype(validate(with = invertible, error = LineworkError), default = Affine::IDENTITY, derive(Debug, Clone, Copy, PartialEq, Deref, Default))]
pub struct Placement(Affine);

#[derive(Clone, Copy)]
pub(crate) struct Mapping {
    geometry: Option<Placement>,
    scale: f64,
}

impl Mapping {
    pub(crate) fn new(affine: Placement) -> Option<Self> { (*affine != Affine::IDENTITY).then(|| Self { geometry: Some(affine), scale: affine.determinant().abs().sqrt() }) }

    #[stacksafe::stacksafe]
    pub(crate) fn elements(self, elements: Vec<Element>) -> Validated<Vec<Element>, LineworkError> {
        elements.into_iter().enumerate().map(|(index, element)| self.element(element).ok().map_err(LineworkError::element(index))).collect()
    }

    fn element(self, element: Element) -> Validated<Element, LineworkError> {
        let lengthened = |linetype: Linetype| match (self.geometry, linetype.target) {
            (Some(_), Target::Model) => linetype.scaled(self.scale),
            (None, Target::Drafting) => linetype.scaled(self.scale.recip()),
            (Some(_), Target::Drafting) | (None, Target::Model) => Validated::Good(linetype),
        };
        let moved = |region: crate::regions::Region| match self.geometry {
            Some(affine) => Validated::from(region.transform(affine)),
            None => Validated::Good(region),
        };
        let moved_path = |path: Path| match self.geometry {
            Some(affine) => {
                let mut path = path.into_inner();
                path.apply_affine(*affine);
                Validated::from(Path::try_new(path).map_err(LineworkError::from))
            }
            None => Validated::Good(path),
        };
        match element {
            Element::Stroke { path, pen, linetype } =>
                moved_path(path).map2(linetype.map_or(Validated::Good(None), |style| lengthened(style).map(Some)), |path, linetype| Element::Stroke { path, pen, linetype }),
            Element::Fill { region, color, opacity } => moved(region).map(|region| Element::Fill { region, color, opacity }),
            Element::Hatch { region, pattern, placement, pen } =>
                moved(region).map2(self.placed(placement, pattern.target), |region, (placement, target)| Element::Hatch { region, pattern: Pattern { target, ..pattern }, placement, pen }),
            Element::Text { text, color, opacity } => self.placed(text.placement, text.target).map(|(placement, target)| Element::Text { text: Text { placement, target, ..text }, color, opacity }),
            Element::Glyphs { run, color, opacity } => self.placed(run.placement, run.target).map(|(placement, target)| Element::Glyphs { run: GlyphRun { placement, target, ..run }, color, opacity }),
            Element::Placed { content, placement, opacity } => self.placed(placement, Target::Model).map(|(placement, _)| Element::Placed { content, placement, opacity }),
            Element::Clip { region, keep, elements: grouped } => moved(region).map2(self.elements(grouped.into_inner()), |region, inner| Element::Clip { region, keep, elements: inner.into() }),
        }
    }

    fn placed(self, placement: Placement, target: Target) -> Validated<(Placement, Target), LineworkError> {
        let model = self.geometry.map_or(*placement, |affine| *affine * *placement);
        let positioned = match (target, self.geometry) {
            (Target::Drafting, _) => Placement::try_new(model * Affine::scale(self.scale.recip())),
            (Target::Model, Some(_)) => Placement::try_new(model),
            (Target::Model, None) => Ok(placement),
        };
        Validated::from(positioned.map(|position| (position, self.geometry.map_or(Target::Model, |_| target))))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn transform(elements: Vec<Element>, affine: Placement) -> Result<Vec<Element>, NEVec<LineworkError>> {
    match Mapping::new(affine) {
        Some(mapping) => mapping.elements(elements).ok(),
        None => Ok(elements),
    }
}

pub fn rebase(elements: Vec<Element>, viewport: Placement) -> Result<Vec<Element>, NEVec<LineworkError>> {
    Mapping { geometry: None, scale: viewport.determinant().abs().sqrt() }.elements(elements).ok()
}

fn invertible(affine: &Affine) -> Result<(), LineworkError> { (affine.is_finite() && affine.determinant().is_normal() && affine.inverse().is_finite()).ok_or(LineworkError::Placement(*affine)) }
