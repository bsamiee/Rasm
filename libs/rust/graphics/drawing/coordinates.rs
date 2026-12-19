use kurbo::Affine;
use nonempty_collections::NEVec;
use uom::si::f64::{Length, LinearNumberDensity};
use validated::Validated;

use crate::hatches::Pattern;
use crate::regions::Region;
use crate::strokes::Linetype;
use crate::text::{GlyphRun, Text};
use crate::{Element, LineworkError, Path, Target};

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(validate(predicate = |length: &Length| length.is_normal() && length.is_sign_positive()), derive(Debug, Clone, Copy, PartialEq, PartialOrd, Deref))]
pub struct PositiveLength(Length);

#[nutype::nutype(validate(predicate = |density: &LinearNumberDensity| density.is_normal() && density.is_sign_positive()), derive(Debug, Clone, Copy, PartialEq, Deref))]
pub struct Resolution(LinearNumberDensity);

#[nutype::nutype(validate(with = invertible, error = LineworkError), default = Affine::IDENTITY, derive(Debug, Clone, Copy, PartialEq, Deref, Default))]
pub struct Placement(Affine);

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn transform(elements: Vec<Element>, affine: Placement) -> Result<Vec<Element>, NEVec<LineworkError>> {
    match *affine {
        matrix if matrix == Affine::IDENTITY => Ok(elements),
        affine_value => mapped(elements, Some(affine), affine_value.determinant().abs().sqrt()).ok(),
    }
}

pub fn rebase(elements: Vec<Element>, viewport: Placement) -> Result<Vec<Element>, NEVec<LineworkError>> { mapped(elements, None, viewport.determinant().abs().sqrt()).ok() }

#[stacksafe::stacksafe]
fn mapped(elements: Vec<Element>, geometry: Option<Placement>, scale: f64) -> Validated<Vec<Element>, LineworkError> {
    let paper_scale = scale.recip();
    let retarget = |target| geometry.map_or(Target::Model, |_| target);
    let placed = |placement: Placement, target: Target| {
        let model = geometry.map_or(*placement, |affine| *affine * *placement);
        Validated::from(match target {
            Target::Drafting => Placement::try_new(model * Affine::scale(paper_scale)),
            Target::Model => geometry.map_or(Ok(placement), |_| Placement::try_new(model)),
        })
    };
    let lengthened = |linetype: Linetype| match (geometry, linetype.target) {
        (Some(_), Target::Model) => linetype.scaled(scale, Target::Model),
        (None, Target::Drafting) => linetype.scaled(paper_scale, Target::Model),
        (Some(_), Target::Drafting) | (None, Target::Model) => Validated::Good(linetype),
    };
    let moved = |region: Region| match geometry {
        Some(affine) => Validated::from(region.transform(affine)),
        None => Validated::Good(region),
    };
    let moved_path = |path: Path| match geometry {
        Some(affine) => {
            let mut path = path.into_inner();
            path.apply_affine(*affine);
            Validated::from(Path::try_new(path).map_err(LineworkError::from))
        }
        None => Validated::Good(path),
    };
    elements
        .into_iter()
        .map(|element| match element {
            Element::Stroke { path, pen, linetype } =>
                moved_path(path).map2(linetype.map_or(Validated::Good(None), |style| lengthened(style).map(Some)), |path, linetype| Element::Stroke { path, pen, linetype }),
            Element::Fill { region, color, opacity } => moved(region).map(|region| Element::Fill { region, color, opacity }),
            Element::Hatch { region, pattern, placement, pen } =>
                moved(region).map2(placed(placement, pattern.target), |region, placement| Element::Hatch { region, pattern: Pattern { target: retarget(pattern.target), ..pattern }, placement, pen }),
            Element::Text { text, color, opacity } =>
                placed(text.placement, text.target).map(|placement| Element::Text { text: Text { placement, target: retarget(text.target), ..text }, color, opacity }),
            Element::Glyphs { run, color, opacity } =>
                placed(run.placement, run.target).map(|placement| Element::Glyphs { run: GlyphRun { placement, target: retarget(run.target), ..run }, color, opacity }),
            Element::Placed { content, placement, opacity } => placed(placement, Target::Model).map(|placement| Element::Placed { content, placement, opacity }),
            Element::Clip { region, keep, elements: grouped } =>
                moved(region).map2(mapped(grouped.into_inner(), geometry, scale), |region, inner| Element::Clip { region, keep, elements: inner.into() }),
        })
        .enumerate()
        .map(|(index, element)| element.ok().map_err(LineworkError::element(index)))
        .collect()
}

fn invertible(affine: &Affine) -> Result<(), LineworkError> { (affine.is_finite() && affine.determinant().is_normal() && affine.inverse().is_finite()).ok_or(LineworkError::Placement(*affine)) }
