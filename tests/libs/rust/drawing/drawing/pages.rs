use core::assert_matches;
use core::num::NonZero;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use color::{OpaqueColor, Srgb};
use kurbo::{Affine, Line, Point, Rect, Shape as _};
use linesweeper::FillRule;
use rasm_drawing::pages::{Layer, Scale, Viewport, affine, paper};
use rasm_drawing::{Color, Element, LineworkError, Path, Pen, Placement, Region, Side, Visibility, Width};
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sample_pen() -> Result<Pen, Failure> { Ok(Pen { width: Width::try_new(0.25)?, color: Color::Srgb(OpaqueColor::<Srgb>::new([0.0, 0.0, 0.0])), .. }) }

#[test]
fn viewport_affine_composes_placement_with_paper_over_model_scale() -> Result<(), Failure> {
    let viewport = Viewport {
        boundary: None,
        placement: Placement::try_new(Affine::translate((10.0, 20.0)))?,
        scale: Scale { paper: NonZero::new(1).ok_or(Failure::Missing("nonzero"))?, model: NonZero::new(100).ok_or(Failure::Missing("nonzero"))? },
        layers: Vec::new(),
    };
    let matrix = affine(&viewport)?;
    let mapped = *matrix * Point::new(500.0, 200.0);
    assert_abs_diff_eq!(mapped.x, 15.0, epsilon = 1e-12);
    assert_abs_diff_eq!(mapped.y, 22.0, epsilon = 1e-12);
    Ok(())
}

#[test]
#[stacksafe::stacksafe]
fn paper_transforms_layers_clips_to_boundary_and_preserves_visibility() -> Result<(), Failure> {
    let tol = StrictlyPositiveFinite::new(1e-4)?;
    let boundary = Region::new(Rect::new(0.0, 0.0, 20.0, 20.0), FillRule::NonZero, tol)?;
    let stroke = Element::Stroke { path: Path::try_new(Line::new((0.0, 0.0), (100.0, 0.0)).to_path(1e-4))?, pen: sample_pen()?, linetype: None };
    let viewport = Viewport {
        boundary: Some(boundary.clone()),
        placement: Placement::try_new(Affine::translate((5.0, 5.0)))?,
        scale: Scale { paper: NonZero::new(1).ok_or(Failure::Missing("nonzero"))?, model: NonZero::new(10).ok_or(Failure::Missing("nonzero"))? },
        layers: vec![Layer { name: Arc::from("walls"), print: Visibility::Visible, view: Visibility::Hidden, elements: vec![stroke] }],
    };
    let placed = paper(viewport)?;
    assert_eq!(placed.len(), 1);
    assert_eq!(placed[0].name.as_ref(), "walls");
    assert_eq!((placed[0].print, placed[0].view), (Visibility::Visible, Visibility::Hidden));
    let [Element::Clip { region, keep, elements }] = placed[0].elements.as_slice() else {
        return Err(Failure::Missing("boundary Clip"));
    };
    assert_eq!(region, &boundary);
    assert_eq!(*keep, Side::Inside);
    let [Element::Stroke { path, .. }] = elements.as_slice() else {
        return Err(Failure::Missing("transformed Stroke"));
    };
    assert_abs_diff_eq!(path.perimeter(1e-4), 10.0, epsilon = 1e-3);
    Ok(())
}

#[test]
fn paper_reports_layer_name_on_element_transform_failure() -> Result<(), Failure> {
    let huge_stroke = Element::Stroke { path: Path::try_new(Line::new((0.0, 0.0), (1e305, 0.0)).to_path(1e-4))?, pen: sample_pen()?, linetype: None };
    let viewport = Viewport {
        boundary: None,
        placement: Placement::try_new(Affine::scale(1e10))?,
        scale: Scale { paper: NonZero::new(10).ok_or(Failure::Missing("nonzero"))?, model: NonZero::new(1).ok_or(Failure::Missing("nonzero"))? },
        layers: vec![Layer { name: Arc::from("overflowing"), elements: vec![huge_stroke], .. }],
    };
    let Err(errors) = paper(viewport) else {
        return Err(Failure::Missing("Layer error"));
    };
    assert_matches!(errors.first(), LineworkError::Layer { name, .. } if name.as_ref() == "overflowing");
    Ok(())
}
