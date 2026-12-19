use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;

use approx::assert_relative_eq;
use hayro_syntax::object::dict::keys;
use kurbo::{Affine, Point, Rect, Size};
use linesweeper::FillRule;
use lopdf::{Dictionary, Object, dictionary, text_string};
use rasm_drawing::Placement;
use rasm_drawing::pages::{Page, Scale, Viewport};
use rasm_drawing::regions::Region;
use rasm_pdf::authoring::{Options, author};
use rasm_pdf::measurement::{Measure, locate, measures};
use rasm_pdf::{Document, PdfError, Refusal, Subject};
use rstest::rstest;
use uom::si::f64::Length;
use uom::si::length::{Units, foot, meter, point_computer};
use uom::si::ratio::ratio;

use crate::errors::Failure;
use crate::fixtures::{TOLERANCE, base_options, filled_layer, point_unit, raw_pages, serialize};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn with_viewports<const N: usize>(viewports: [Dictionary; N]) -> Result<Document, Failure> {
    let (mut structure, [page]) = raw_pages([b""])?;
    structure.get_dictionary_mut(page)?.set(keys::VP, viewports.map(Object::Dictionary).to_vec());
    serialize(structure)
}

fn format_entry(unit: &str, factor: f64) -> Vec<Object> { vec![dictionary! { keys::U => text_string(unit), keys::C => factor }.into()] }

fn rectilinear(bounds: [impl Into<Object>; 4], mut measure: Dictionary) -> Dictionary {
    measure.set(keys::SUBTYPE, "RL");
    dictionary! { keys::BBOX => bounds.map(Into::<Object>::into).to_vec(), keys::MEASURE => measure }
}

#[rstest]
#[case::metric(None, Length::new::<meter>(1.0))]
#[case::feet(Some(Units::foot), Length::new::<foot>(1.0))]
fn measures_round_trips_authored_viewport_scale_and_model_transform(#[case] selected: Option<Units>, #[case] expected: Length) -> Result<(), Failure> {
    let boundary = Region::new(Rect::new(20.0, 20.0, 120.0, 120.0), FillRule::NonZero, TOLERANCE)?;
    let scale = Scale { paper: NonZero::<u32>::MIN, model: const { NonZero::new(100).unwrap() } };
    let viewport = Viewport {
        boundary: Some(boundary),
        placement: Placement::try_new(Affine::translate((20.0, 20.0)))?,
        scale,
        layers: vec![filled_layer("Plan".into(), [(Rect::new(0.0, 0.0, 1000.0, 1000.0), [0.1; 3])])?],
    };
    let page = Page { size: Size::new(200.0, 200.0), unit: point_unit()?, viewports: vec![viewport], .. };
    let base = base_options()?.clone();
    let doc = author(&[page], &Options { measurement_unit: selected.unwrap_or(base.measurement_unit), ..base })?;

    let found = measures(&doc, 0)?;
    assert_eq!(found.len(), 1);
    let measure = &found[0];
    assert_eq!(measure.ratio.as_deref(), Some("1:100"));
    assert_relative_eq!((measure.unit / expected).get::<ratio>(), 1.0, epsilon = 1.0e-9);
    assert_relative_eq!(measure.area.x0, 20.0, epsilon = 1.0e-4);
    assert_relative_eq!(measure.area.x1, 120.0, epsilon = 1.0e-4);

    let model_origin = measure.model * Point::new(20.0, 20.0);
    assert_relative_eq!(model_origin.x, 0.0, epsilon = 1.0e-4);
    assert_relative_eq!(model_origin.y, 0.0, epsilon = 1.0e-4);

    assert_relative_eq!((measure.model * Point::new(120.0, 20.0)).x, (Length::new::<point_computer>(100.0 * 100.0) / expected).get::<ratio>(), epsilon = 1.0e-4);
    Ok(())
}

#[test]
fn measures_handles_anisotropic_y_scale_axis_flip_and_locate_topmost_overlap() -> Result<(), Failure> {
    let mut back_vp = rectilinear([0.0, 0.0, 200.0, 100.0], dictionary! {
        keys::R => text_string("1:1"),
        keys::X => format_entry("m", 0.5),
        keys::Y => format_entry("mm", 2000.0),
        keys::CYX => Object::from(0.001),
    });
    let mut front_flipped_vp = rectilinear([100.0, 100.0, 20.0, 20.0], dictionary! { keys::X => format_entry("m", 1.0), keys::O => [100.0, 100.0].map(Object::from).to_vec() });
    back_vp.set(keys::NAME, text_string("Back"));
    front_flipped_vp.set(keys::NAME, text_string("Front"));
    let doc = with_viewports([back_vp, front_flipped_vp])?;

    let found = measures(&doc, 0)?;
    assert_eq!(found.len(), 2);

    let back = &found[0];
    assert_eq!(back.name.as_deref(), Some("Back"));
    let back_delta_x = (back.model * Point::new(10.0, 100.0)) - (back.model * Point::new(0.0, 100.0));
    let back_delta_y = (back.model * Point::new(0.0, 90.0)) - (back.model * Point::new(0.0, 100.0));
    assert_relative_eq!(back_delta_x.x, 5.0, epsilon = 1.0e-4);
    assert_relative_eq!(back_delta_y.y, 20.0, epsilon = 1.0e-4);

    let front = &found[1];
    assert_eq!(front.name.as_deref(), Some("Front"));
    let front_delta_x = (front.model * Point::new(40.0, 40.0)) - (front.model * Point::new(30.0, 40.0));
    assert_relative_eq!(front_delta_x.x, -10.0, epsilon = 1.0e-4);

    let hit_overlap: Option<&Measure> = locate(&found, Point::new(50.0, 50.0));
    assert_eq!(hit_overlap.and_then(|measure| measure.name.as_deref()), Some("Front"), "locate picks topmost (last) overlapping viewport");
    let hit_back = locate(&found, Point::new(180.0, 80.0));
    assert_eq!(hit_back.and_then(|measure| measure.name.as_deref()), Some("Back"));
    assert_eq!(locate(&found, Point::new(500.0, 500.0)), None);
    Ok(())
}

#[test]
fn measures_refuses_unknown_unit_string() -> Result<(), Failure> {
    let bad_vp = rectilinear([0.0, 0.0, 100.0, 100.0], dictionary! { keys::X => format_entry("furlongs", 1.0) });
    let doc = with_viewports([bad_vp])?;
    assert_matches!(
        measures(&doc, 0),
        Err(PdfError::Refused(errors)) if matches!(
            errors.first(),
            (Subject::Page(0), PdfError::Named { name, refusal: Refusal::Unit }) if name.as_ref() == "furlongs"
        )
    );
    Ok(())
}

#[test]
fn measures_honors_explicit_cyx_conversion_between_axis_units() -> Result<(), Failure> {
    let measured = rectilinear([0, 0, 200, 100], dictionary! { keys::X => format_entry("m", 0.5), keys::Y => format_entry("ft", 10.0), keys::CYX => 0.305 });
    let document = with_viewports([measured])?;
    let found = measures(&document, 0)?;
    let [measure] = found.as_array::<1>().ok_or(Location::caller())?;
    assert_relative_eq!(measure.unit.get::<meter>(), 1.0, epsilon = 1.0e-9);
    let point = measure.model * Point::new(10.0, 90.0);
    assert_relative_eq!(point.x, 5.0, epsilon = 1.0e-5);
    assert_relative_eq!(point.y, 30.5, epsilon = 1.0e-5);
    Ok(())
}
