use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use kurbo::{Affine, ParamCurve as _, Point, Rect};
use linesweeper::FillRule;
use rasm_drawing::pages::{Layer, Scale, Viewport, paper};
use rasm_drawing::regions::Region;
use rasm_drawing::{Element, LineworkError, Placement, Side, Visibility};

use crate::{Failure, TOLERANCE, line_path, pen};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
#[stacksafe::stacksafe]
fn paper_transforms_layers_clips_to_boundary_and_preserves_visibility() -> Result<(), Failure> {
    let boundary = Region::new(Rect::new(0.0, 0.0, 20.0, 20.0), FillRule::NonZero, TOLERANCE)?;
    let stroke = Element::Stroke { path: line_path((0.0, 0.0), (100.0, 0.0))?, pen: pen([0.0; 3]), linetype: None };
    let viewport = Viewport {
        boundary: Some(boundary.clone()),
        placement: Placement::try_new(Affine::translate((5.0, 5.0)))?,
        scale: Scale { paper: NonZero::<u32>::MIN, model: const { NonZero::new(10).unwrap() } },
        layers: vec![Layer { name: Arc::from("walls"), print: Visibility::Visible, view: Visibility::Hidden, elements: vec![stroke] }],
    };
    let placed = paper(viewport)?;
    let [layer] = placed.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!((layer.name.as_ref(), layer.print, layer.view), ("walls", Visibility::Visible, Visibility::Hidden));
    let (region, path) = match &layer.elements {
        [Element::Clip { region, keep: Side::Inside, elements }] if let [Element::Stroke { path, .. }] = elements.as_slice() => Ok((region, path)),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
    assert_eq!(region, &boundary);
    let [segment] = path.segments().collect_array().ok_or(Location::caller())?;
    assert_abs_diff_eq!([segment.start().distance(Point::new(5.0, 5.0)), segment.end().distance(Point::new(15.0, 5.0))], [0.0; 2], epsilon = 1.0e-3);
    Ok(())
}

#[test]
#[stacksafe::stacksafe]
fn paper_reports_layer_name_on_element_transform_failure() -> Result<(), Failure> {
    let huge_stroke = Element::Stroke { path: line_path((0.0, 0.0), (1.0e305, 0.0))?, pen: pen([0.0; 3]), linetype: None };
    let viewport = Viewport {
        boundary: None,
        placement: Placement::try_new(Affine::scale(1.0e10))?,
        scale: Scale { paper: const { NonZero::new(10).unwrap() }, model: NonZero::<u32>::MIN },
        layers: vec![Layer { name: Arc::from("overflowing"), elements: vec![huge_stroke], .. }],
    };
    let refused = paper(viewport).err().ok_or(Location::caller())?;
    let (name, layer) = match refused.as_ref() {
        deref!([LineworkError::Layer { name, errors }]) => Ok((name, errors)),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
    assert_eq!(name.as_ref(), "overflowing");
    let inner = match layer.as_ref() {
        deref!([error]) if let LineworkError::Element { index: 0, errors } = &**error => Ok(errors),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
    assert_matches!(inner.as_ref().as_slice(), [error] if matches!(&**error, LineworkError::Sweep(linesweeper::Error::Infinity)));
    Ok(())
}
