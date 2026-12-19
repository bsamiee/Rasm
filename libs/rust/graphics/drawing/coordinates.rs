use kurbo::Affine;
use nonempty_collections::{NEVec, NonEmptyIterator as _};
use typed_floats::InvalidNumber;
use typed_floats::tf64::NonNaNFinite;
use validated::Validated;

use crate::hatches::Pattern;
use crate::regions::Region;
use crate::strokes::{Alignment, Dash, Dashes, DashesError, Linetype};
use crate::text::{GlyphRun, Text};
use crate::{Element, LineworkError, Path, Placement, Target};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn transform(elements: Vec<Element>, affine: Placement) -> Result<Vec<Element>, NEVec<LineworkError>> { mapped(elements, Some(affine), affine.determinant().abs().sqrt()) }

pub fn rebase(elements: Vec<Element>, viewport: Placement) -> Result<Vec<Element>, NEVec<LineworkError>> { mapped(elements, None, viewport.determinant().abs().sqrt()) }

#[stacksafe::stacksafe]
fn mapped(elements: Vec<Element>, geometry: Option<Placement>, scale: f64) -> Result<Vec<Element>, NEVec<LineworkError>> {
    let paper_scale = scale.recip();
    let retarget = |target| geometry.map_or(Target::Model, |_| target);
    let placed = |placement: Placement, target: Target| {
        Validated::from(match (geometry, target) {
            (None, Target::Model) => Ok(placement),
            (None, Target::Drafting) => Placement::try_new(*placement * Affine::scale(paper_scale)),
            (Some(affine), Target::Model) => Placement::try_new(*affine * *placement),
            (Some(affine), Target::Drafting) => Placement::try_new(*affine * *placement * Affine::scale(paper_scale)),
        })
    };
    let lengthened = |linetype: Linetype| match (geometry, linetype.target) {
        (Some(_), Target::Model) => scaled(linetype, scale),
        (None, Target::Drafting) => scaled(Linetype { target: Target::Model, ..linetype }, paper_scale),
        (Some(_), Target::Drafting) | (None, Target::Model) => Validated::Good(linetype),
    };
    let moved = |region: Region| match geometry {
        Some(affine) => Validated::from(region.transform(affine)),
        None => Validated::Good(region),
    };
    let moved_path = |path: Path| match geometry {
        Some(affine) => Validated::from(Path::try_new(*affine * path.into_inner()).map_err(LineworkError::from)),
        None => Validated::Good(path),
    };
    elements
        .into_iter()
        .map(|element| match element {
            Element::Stroke { path, pen, linetype } =>
                moved_path(path).map2(linetype.map_or(Validated::Good(None), |linetype| lengthened(linetype).map(Some)), |path, linetype| Element::Stroke { path, pen, linetype }),
            Element::Fill { region, color, opacity } => moved(region).map(|region| Element::Fill { region, color, opacity }),
            Element::Hatch { region, pattern, placement, pen } =>
                moved(region).map2(placed(placement, pattern.target), |region, placement| Element::Hatch { region, pattern: Pattern { target: retarget(pattern.target), ..pattern }, placement, pen }),
            Element::Text { text, color, opacity } =>
                placed(text.placement, text.target).map(|placement| Element::Text { text: Text { placement, target: retarget(text.target), ..text }, color, opacity }),
            Element::Glyphs { run, color, opacity } =>
                placed(run.placement, run.target).map(|placement| Element::Glyphs { run: GlyphRun { placement, target: retarget(run.target), ..run }, color, opacity }),
            Element::Placed { content, placement, opacity } => placed(placement, Target::Model).map(|placement| Element::Placed { content, placement, opacity }),
            Element::Clip { region, keep, elements: grouped } =>
                moved(region).map2(mapped(grouped.into_inner(), geometry, scale).map_or_else(Validated::Fail, Validated::Good), |region, inner| Element::Clip { region, keep, elements: inner.into() }),
        })
        .enumerate()
        .map(|(index, element)| element.ok().map_err(LineworkError::element(index)))
        .collect::<Validated<Vec<_>, _>>()
        .ok()
}

fn scaled(Linetype { dashes, alignment, target }: Linetype, scale: f64) -> Validated<Linetype, LineworkError> {
    Validated::from(Dashes::try_new(dashes.nonempty_iter().map(|dash| dash * scale).collect()).map_err(|DashesError::PredicateViolated| LineworkError::Scaled(Dash::Array))).map2(
        Validated::from(
            match alignment {
                Alignment::Start { dash_offset } => NonNaNFinite::new(dash_offset.get() * scale).map(|dash_offset| Alignment::Start { dash_offset }),
                Alignment::Center | Alignment::Corners { .. } => Ok(alignment),
            }
            .map_err(|(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| LineworkError::Scaled(Dash::Offset)),
        ),
        |dashes, alignment| Linetype { dashes, alignment, target },
    )
}
