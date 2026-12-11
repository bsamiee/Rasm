use core::assert_matches;
use core::num::NonZero;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use color::{OpaqueColor, Srgb};
use kurbo::{Affine, Line, ParamCurve as _, Point, Rect, Shape as _};
use linesweeper::FillRule;
use rasm_drawing::pages::{Layer, Scale, Viewport, paper};
use rasm_drawing::{Color, Element, LineworkError, Path, Pen, Placement, Region, Side, Visibility, Width};
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sample_pen() -> Result<Pen, Failure> { Ok(Pen { width: Width::try_new(0.25)?, color: Color::Srgb(OpaqueColor::<Srgb>::new([0.0, 0.0, 0.0])), .. }) }

#[test]
#[stacksafe::stacksafe]
fn paper_transforms_layers_clips_to_boundary_and_preserves_visibility() -> Result<(), Failure> {
    let tol = StrictlyPositiveFinite::new(1.0e-4)?;
    let boundary = Region::new(Rect::new(0.0, 0.0, 20.0, 20.0), FillRule::NonZero, tol)?;
    let stroke = Element::Stroke { path: Path::try_new(Line::new((0.0, 0.0), (100.0, 0.0)).to_path(1.0e-4))?, pen: sample_pen()?, linetype: None };
    let viewport = Viewport {
        boundary: Some(boundary.clone()),
        placement: Placement::try_new(Affine::translate((5.0, 5.0)))?,
        scale: Scale { paper: NonZero::new(1).ok_or(Failure::Missing(Missing::NonZero))?, model: NonZero::new(10).ok_or(Failure::Missing(Missing::NonZero))? },
        layers: vec![Layer { name: Arc::from("walls"), print: Visibility::Visible, view: Visibility::Hidden, elements: vec![stroke] }],
    };
    let placed = paper(viewport)?;
    assert_eq!(placed.len(), 1);
    assert_eq!(placed[0].name.as_ref(), "walls");
    assert_eq!((placed[0].print, placed[0].view), (Visibility::Visible, Visibility::Hidden));
    let [Element::Clip { region, keep, elements }] = &placed[0].elements else {
        return Err(Failure::Missing(Missing::BoundaryClip));
    };
    assert_eq!(region, &boundary);
    assert_eq!(*keep, Side::Inside);
    let [Element::Stroke { path, .. }] = elements.as_slice() else {
        return Err(Failure::Missing(Missing::TransformedStroke));
    };
    let segments = path.segments().collect::<Vec<_>>();
    let [segment] = &segments else {
        return Err(Failure::Missing(Missing::OneTransformedViewportSegment));
    };
    assert_abs_diff_eq!([segment.start().distance(Point::new(5.0, 5.0)), segment.end().distance(Point::new(15.0, 5.0))], [0.0; 2], epsilon = 1.0e-3);
    Ok(())
}

#[test]
#[stacksafe::stacksafe]
fn paper_reports_layer_name_on_element_transform_failure() -> Result<(), Failure> {
    let huge_stroke = Element::Stroke { path: Path::try_new(Line::new((0.0, 0.0), (1.0e305, 0.0)).to_path(1.0e-4))?, pen: sample_pen()?, linetype: None };
    let viewport = Viewport {
        boundary: None,
        placement: Placement::try_new(Affine::scale(1.0e10))?,
        scale: Scale { paper: NonZero::new(10).ok_or(Failure::Missing(Missing::NonZero))?, model: NonZero::new(1).ok_or(Failure::Missing(Missing::NonZero))? },
        layers: vec![Layer { name: Arc::from("overflowing"), elements: vec![huge_stroke], .. }],
    };
    let Err(errors) = paper(viewport) else {
        return Err(Failure::Missing(Missing::LayerError));
    };
    assert_eq!(errors.len().get(), 1);
    let LineworkError::Layer { name, errors: layer } = errors.first() else {
        return Err(Failure::Missing(Missing::OneLayerError));
    };
    assert_eq!(name.as_ref(), "overflowing");
    assert_eq!(layer.len().get(), 1);
    let source = layer.first();
    let LineworkError::Element { index: 0, errors: inner } = &**source else {
        return Err(Failure::Missing(Missing::FirstElementError));
    };
    assert_eq!(inner.len().get(), 1);
    assert_matches!(&*inner[0], LineworkError::Sweep(linesweeper::Error::Infinity));
    Ok(())
}
