use core::assert_matches;
use core::num::NonZero;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use color::{OpaqueColor, Srgb};
use kurbo::{Affine, Line, ParamCurve as _, Point, Rect, Shape as _};
use linesweeper::FillRule;
use rasm_drawing::pages::{Layer, Scale, Viewport, paper};
use rasm_drawing::{Color, Element, LineworkError, Path, Pen, Placement, Region, Side, Visibility};
use typed_floats::as_const;

use crate::{Failure, Missing, TOLERANCE};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sample_pen() -> Pen { Pen { width: as_const!(PositiveFinite, 0.25), color: Color::Srgb(OpaqueColor::<Srgb>::new([0.0, 0.0, 0.0])), .. } }

#[test]
#[stacksafe::stacksafe]
fn paper_transforms_layers_clips_to_boundary_and_preserves_visibility() -> Result<(), Failure> {
    let boundary = Region::new(Rect::new(0.0, 0.0, 20.0, 20.0), FillRule::NonZero, TOLERANCE)?;
    let stroke = Element::Stroke { path: Path::try_new(Line::new((0.0, 0.0), (100.0, 0.0)).to_path(TOLERANCE.get()))?, pen: sample_pen(), linetype: None };
    let viewport = Viewport {
        boundary: Some(boundary.clone()),
        placement: Placement::try_new(Affine::translate((5.0, 5.0)))?,
        scale: Scale { paper: NonZero::<u32>::MIN, model: const { NonZero::new(10).unwrap() } },
        layers: vec![Layer { name: Arc::from("walls"), print: Visibility::Visible, view: Visibility::Hidden, elements: vec![stroke] }],
    };
    let placed = paper(viewport)?;
    assert_eq!(placed.len(), 1);
    assert_eq!(placed[0].name.as_ref(), "walls");
    assert_eq!((placed[0].print, placed[0].view), (Visibility::Visible, Visibility::Hidden));
    let (region, keep, elements) = match &placed[0].elements {
        [Element::Clip { region, keep, elements }] => Ok((region, keep, elements)),
        _ => Err(Failure::Missing(Missing::BoundaryClip)),
    }?;
    assert_eq!(region, &boundary);
    assert_eq!(*keep, Side::Inside);
    let path = match elements.as_slice() {
        [Element::Stroke { path, .. }] => Ok(path),
        _ => Err(Failure::Missing(Missing::TransformedStroke)),
    }?;
    let [segment] = <[_; 1]>::try_from(path.segments().collect::<Vec<_>>()).map_err(|_| Failure::Missing(Missing::OneTransformedViewportSegment))?;
    assert_abs_diff_eq!([segment.start().distance(Point::new(5.0, 5.0)), segment.end().distance(Point::new(15.0, 5.0))], [0.0; 2], epsilon = 1.0e-3);
    Ok(())
}

#[test]
#[stacksafe::stacksafe]
fn paper_reports_layer_name_on_element_transform_failure() -> Result<(), Failure> {
    let huge_stroke = Element::Stroke { path: Path::try_new(Line::new((0.0, 0.0), (1.0e305, 0.0)).to_path(TOLERANCE.get()))?, pen: sample_pen(), linetype: None };
    let viewport = Viewport {
        boundary: None,
        placement: Placement::try_new(Affine::scale(1.0e10))?,
        scale: Scale { paper: const { NonZero::new(10).unwrap() }, model: NonZero::<u32>::MIN },
        layers: vec![Layer { name: Arc::from("overflowing"), elements: vec![huge_stroke], .. }],
    };
    let refused = paper(viewport).err().ok_or(Failure::Missing(Missing::LayerError))?;
    assert_eq!(refused.len().get(), 1);
    let (name, layer) = match refused.first() {
        LineworkError::Layer { name, errors } => Ok((name, errors)),
        LineworkError::Sweep(_) | LineworkError::Placement(_) | LineworkError::Scaled(_) | LineworkError::Spacing { .. } | LineworkError::Element { .. } =>
            Err(Failure::Missing(Missing::OneLayerError)),
    }?;
    assert_eq!(name.as_ref(), "overflowing");
    assert_eq!(layer.len().get(), 1);
    let inner = match &**layer.first() {
        LineworkError::Element { index: 0, errors } => Ok(errors),
        LineworkError::Sweep(_) | LineworkError::Placement(_) | LineworkError::Scaled(_) | LineworkError::Spacing { .. } | LineworkError::Element { .. } | LineworkError::Layer { .. } =>
            Err(Failure::Missing(Missing::FirstElementError)),
    }?;
    assert_eq!(inner.len().get(), 1);
    assert_matches!(&*inner[0], LineworkError::Sweep(linesweeper::Error::Infinity));
    Ok(())
}
