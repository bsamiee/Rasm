use core::num::NonZero;
use std::assert_matches;
use std::collections::BTreeMap;
use std::sync::Arc;

use acadrust::entities::{EntityType, Line, Viewport};
use acadrust::objects::{KnownXRecordKind, ObjectType, PlotPaperUnits, XRecordValue};
use acadrust::sheet_set::SheetSetDatabase;
use acadrust::tables::{Layer, LineType, LineTypeElement};
use acadrust::{Color, LineWeight, Transparency, Vector3};
use approx::assert_abs_diff_eq;
use kurbo::{Affine, BezPath, PathEl, Point, Rect, Shape as _, Size};
use linesweeper::FillRule;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_drawing::{Element, Region, pages};
use rasm_dwg::layouts::{drawing, pages, set};
use rasm_dwg::{CadError, Refusal};
use rstest::rstest;

use crate::{AUTHORING, Failure, Missing, PROJECTION, TOLERANCE, mm_doc, mm_unit, placement, rect_region, stroke_line, visible_layer};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn layouts_drawing_and_pages_roundtrip_sheet_viewports_and_sheet_set_fields() -> Result<(), Failure> {
    let sheet_size = Size::new(420.0, 297.0);
    let model_layer = visible_layer("WALLS", vec![stroke_line(0.0, 0.0, 100.0, 50.0)?]);
    let border_layer = visible_layer("TITLE", vec![stroke_line(10.0, 10.0, 410.0, 10.0)?]);
    let viewport = pages::Viewport {
        boundary: Some(rect_region(20.0, 20.0, 220.0, 220.0)?),
        placement: placement(Affine::translate((20.0, 20.0)) * Affine::FLIP_Y)?,
        scale: pages::Scale { paper: NonZero::<u32>::MIN, model: const { NonZero::new(2).unwrap() } },
        layers: vec![model_layer],
    };
    let fields = BTreeMap::from([
        (Arc::from("Number"), Arc::from("A-101")),
        (Arc::from("Title"), Arc::from("Ground Floor Plan")),
        (Arc::from("Desc"), Arc::from("Level 01")),
        (Arc::from("Discipline"), Arc::from("Architecture")),
    ]);
    let page = pages::Page { size: sheet_size, unit: mm_unit()?, viewports: vec![viewport], layers: vec![border_layer], fields, .. };
    let input = vec![(Arc::from("Sheet1"), page)];
    let mut doc = drawing(input.clone(), &AUTHORING)?;
    let database = SheetSetDatabase::from_bytes(&set(&doc, "Project Set", "plan.dwg", &input).to_bytes())?;
    let out = pages(&mut doc, &PROJECTION, Some((&database, "plan.dwg")))?;
    assert_eq!(out.len(), 1);
    let (name, got) = &out[0];
    assert_eq!(&**name, "Sheet1");
    assert_abs_diff_eq!(got.size.width, 420.0, epsilon = 1.0e-6);
    assert_abs_diff_eq!(got.size.height, 297.0, epsilon = 1.0e-6);
    assert_eq!(got.viewports.len(), 1);
    assert_eq!(got.viewports[0].scale.paper.get(), 1);
    assert_eq!(got.viewports[0].scale.model.get(), 2);
    assert_eq!(got.fields.get("Number").map(AsRef::as_ref), Some("A-101"));
    assert_eq!(got.fields.get("Title").map(AsRef::as_ref), Some("Ground Floor Plan"));
    assert_eq!(got.fields.get("Desc").map(AsRef::as_ref), Some("Level 01"));
    assert_eq!(got.fields.get("Discipline").map(AsRef::as_ref), Some("Architecture"));
    assert_eq!(got.viewports[0].boundary.as_ref().ok_or(Failure::Missing(Missing::ViewportBoundary))?.bounding_box(), Rect::new(20.0, 20.0, 220.0, 220.0));
    assert_eq!(got.viewports[0].layers[0].name.as_ref(), "WALLS");
    assert_eq!(*got.viewports[0].placement, Affine::translate((20.0, 20.0)) * Affine::FLIP_Y);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(24))]
fn multiple_viewports_roundtrip_independent_placements_clips_and_frozen_layers(#[strategy = 20.0_f64..75.0] x: f64, #[strategy = 15.0_f64..60.0] y: f64, #[strategy = 1_u32..6] denominator: u32) {
    let arrangement = || -> Result<_, Failure> {
        let triangular_clip = Region::new(
            BezPath::from_vec(vec![PathEl::MoveTo(Point::new(x + 110.0, y)), PathEl::LineTo(Point::new(x + 210.0, y)), PathEl::LineTo(Point::new(x + 110.0, y + 80.0)), PathEl::ClosePath]),
            FillRule::NonZero,
            TOLERANCE,
        )?;
        let page = pages::Page {
            size: Size::new(300.0, 200.0),
            unit: mm_unit()?,
            viewports: vec![
                pages::Viewport {
                    boundary: Some(rect_region(x, y, x + 100.0, y + 80.0)?),
                    placement: placement(Affine::translate((x, y)) * Affine::FLIP_Y)?,
                    scale: pages::Scale { paper: NonZero::<u32>::MIN, model: NonZero::new(denominator).ok_or(Failure::Missing(Missing::PositiveScale))? },
                    layers: vec![visible_layer("Walls", vec![stroke_line(1.0, 2.0, 11.0, 17.0)?])],
                },
                pages::Viewport {
                    boundary: Some(triangular_clip),
                    placement: placement(Affine::translate((x + 110.0, y)) * Affine::FLIP_Y)?,
                    scale: pages::Scale { paper: NonZero::<u32>::MIN, model: NonZero::<u32>::MIN },
                    layers: vec![visible_layer("Doors", vec![stroke_line(3.0, 5.0, 13.0, 19.0)?])],
                },
            ],
            ..
        };
        let mut doc = drawing(vec![(Arc::from("Composite"), page)], &AUTHORING)?;
        pages(&mut doc, &PROJECTION, None).map_err(Into::into)
    };
    let out = arrangement().map_err(|error| TestCaseError::fail(error.to_string()))?;
    let [(name, page)] = out.as_slice().as_array().ok_or_else(|| TestCaseError::fail("one paper layout"))?;
    prop_assert_eq!(name.as_ref(), "Composite");
    let [first, second] = page.viewports.as_slice().as_array().ok_or_else(|| TestCaseError::fail("two independent viewports"))?;
    [(first, Point::new(x, y), "Walls", denominator, Rect::new(1.0, 2.0, 11.0, 17.0), 8000.0), (second, Point::new(x + 110.0, y), "Doors", 1, Rect::new(3.0, 5.0, 13.0, 19.0), 4000.0)]
        .into_iter()
        .try_for_each(|(viewport, origin, layer, expected, bounds, clip_area)| {
            prop_assert_eq!(viewport.scale.model.get(), expected);
            prop_assert_eq!(viewport.scale.paper.get(), 1);
            let projected = *viewport.placement * Point::ORIGIN;
            prop_assert!(projected.distance(origin) <= 1.0e-6, "view placement {projected:?}, expected {origin:?}");
            let region = viewport.boundary.as_ref().ok_or_else(|| TestCaseError::fail("missing clip"))?;
            prop_assert!((region.area() - clip_area).abs() <= 1.0e-5);
            let [got] = viewport.layers.as_slice().as_array().ok_or_else(|| TestCaseError::fail("frozen layer leaked into viewport"))?;
            prop_assert_eq!(got.name.to_ascii_lowercase(), layer.to_ascii_lowercase());
            let path = match got.elements.as_slice() {
                [Element::Stroke { path, .. }] => Ok(path),
                _ => Err(TestCaseError::fail("missing model geometry")),
            }?;
            prop_assert_eq!(path.bounding_box(), bounds);
            Ok(())
        })?;
}

#[test]
fn viewport_xrecords_override_only_the_target_viewport() -> Result<(), Failure> {
    let mut doc = mm_doc();
    doc.header.paper_space_linetype_scaling = false;
    let layer = doc.allocate_handle();
    doc.layers.add_or_replace(Layer { handle: layer, color: Color::from_rgb(1, 2, 3), line_weight: LineWeight::from_value(25), ..Layer::new("Walls") });
    let line_type = doc.allocate_handle();
    doc.line_types.add_or_replace(LineType {
        handle: line_type,
        elements: vec![LineTypeElement { length: 2.0, complex: None }, LineTypeElement { length: -3.0, complex: None }],
        pattern_length: 5.0,
        ..LineType::new("Dash")
    });
    let mut line = Line::from_coords(1.0, 2.0, 0.0, 11.0, 17.0, 0.0);
    line.common.layer = "Walls".to_owned();
    line.common.color = Color::ByLayer;
    line.common.transparency = Transparency::ByLayer;
    line.common.line_weight = LineWeight::ByLayer;
    line.common.linetype = "ByLayer".to_owned();
    doc.add_entity(EntityType::Line(line))?;
    let viewport = |id, x| Viewport { id, ..Viewport::with_size(Vector3::new(x, 50.0, 0.0), 40.0, 40.0) };
    let target = doc.add_entity_to_layout(EntityType::Viewport(Box::new(viewport(2, 50.0))), "Layout1")?;
    doc.add_entity_to_layout(EntityType::Viewport(Box::new(viewport(3, 120.0))), "Layout1")?;
    [
        (KnownXRecordKind::LayerViewportColorOverride, XRecordValue::Int32(0x0014_283C)),
        (KnownXRecordKind::LayerViewportLineweightOverride, XRecordValue::Int32(70)),
        (KnownXRecordKind::LayerViewportAlphaOverride, XRecordValue::Int32(0x0200_0080)),
        (KnownXRecordKind::LayerViewportLinetypeOverride, XRecordValue::Handle(line_type)),
    ]
    .into_iter()
    .for_each(|(kind, value)| assert!(doc.set_layer_viewport_override(layer, kind, target, value)));
    let out = pages(&mut doc, &PROJECTION, None)?;
    let [(_, page)] = out.as_slice().as_array().ok_or(Failure::Missing(Missing::PaperLayout))?;
    let [first, second] = page.viewports.as_slice().as_array().ok_or(Failure::Missing(Missing::TwoViewports))?;
    let (pen, linetype) = match first.layers[0].elements.as_slice() {
        [Element::Stroke { pen, linetype, .. }] => Ok((pen, linetype)),
        _ => Err(Failure::Missing(Missing::OverriddenStroke)),
    }?;
    assert_eq!(pen.color, rasm_drawing::Color::Srgb(color::OpaqueColor::from_rgb8(20, 40, 60)));
    assert_abs_diff_eq!(pen.width.get(), 0.7, epsilon = 1.0e-6);
    assert_abs_diff_eq!(pen.opacity.get(), 128.0 / 255.0, epsilon = 1.0e-6);
    assert_eq!(linetype.as_ref().ok_or(Failure::Missing(Missing::ViewportDash))?.dashes.iter().copied().collect::<Vec<_>>(), vec![2.0, 3.0]);
    let (original_pen, original_linetype) = match second.layers[0].elements.as_slice() {
        [Element::Stroke { pen: original_pen, linetype: original_linetype, .. }] => Ok((original_pen, original_linetype)),
        _ => Err(Failure::Missing(Missing::OriginalStroke)),
    }?;
    assert_eq!(original_pen.color, rasm_drawing::Color::Srgb(color::OpaqueColor::from_rgb8(1, 2, 3)));
    assert_abs_diff_eq!(original_pen.width.get(), 0.25, epsilon = 1.0e-6);
    assert_eq!(original_linetype, &None);
    Ok(())
}

#[rstest]
#[case::rot_0(0, 200.0, 100.0, Point::new(20.0, 70.0))]
#[case::rot_90(1, 100.0, 200.0, Point::new(70.0, 180.0))]
#[case::rot_180(2, 200.0, 100.0, Point::new(180.0, 30.0))]
#[case::rot_270(3, 100.0, 200.0, Point::new(30.0, 20.0))]
fn layouts_pages_applies_plot_rotation_to_paper_frame(#[case] rotation: i16, #[case] want_w: f64, #[case] want_h: f64, #[case] want_point: Point) -> Result<(), Failure> {
    let mut doc = mm_doc();
    let paper_block = doc.header.paper_space_block_handle;
    let layout = doc
        .objects
        .values_mut()
        .find_map(|object| match object {
            ObjectType::Layout(candidate) if candidate.block_record == paper_block => Some(candidate),
            _ => None,
        })
        .ok_or(Failure::Missing(Missing::PaperLayout))?;
    layout.paper_width = 200.0;
    layout.paper_height = 100.0;
    layout.plot_margin_left = 0.0;
    layout.plot_margin_bottom = 0.0;
    layout.plot_origin_x = 0.0;
    layout.plot_origin_y = 0.0;
    layout.plot_scale_numerator = 1.0;
    layout.plot_scale_denominator = 1.0;
    layout.plot_paper_units = PlotPaperUnits::Millimeters.to_code();
    layout.plot_rotation = rotation;
    doc.add_entity_to_layout(EntityType::Line(Line::from_coords(20.0, 30.0, 0.0, 25.0, 35.0, 0.0)), "Layout1")?;
    let out = pages(&mut doc, &PROJECTION, None)?;
    assert_eq!(out.len(), 1);
    let page = &out[0].1;
    assert_abs_diff_eq!(page.size.width, want_w, epsilon = 1.0e-6);
    assert_abs_diff_eq!(page.size.height, want_h, epsilon = 1.0e-6);
    let got_point = page
        .layers
        .iter()
        .flat_map(|layer| &layer.elements)
        .find_map(|el| match el {
            Element::Stroke { path, .. } => path.elements().first().and_then(PathEl::end_point),
            Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
        })
        .ok_or(Failure::Missing(Missing::PaperStroke))?;
    assert_abs_diff_eq!(got_point.x, want_point.x, epsilon = 1.0e-6);
    assert_abs_diff_eq!(got_point.y, want_point.y, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn layouts_refuse_pixel_paper_units() -> Result<(), Failure> {
    let mut pixel_doc = mm_doc();
    let paper = pixel_doc.header.paper_space_block_handle;
    let layout = pixel_doc
        .objects
        .values_mut()
        .find_map(|object| match object {
            ObjectType::Layout(candidate) if candidate.block_record == paper => Some(candidate),
            _ => None,
        })
        .ok_or(Failure::Missing(Missing::PaperLayout))?;
    layout.plot_paper_units = PlotPaperUnits::Pixels.to_code();
    assert_matches!(pages(&mut pixel_doc, &PROJECTION, None), Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Units, .. }));
    Ok(())
}

#[test]
fn layouts_refuse_non_plan_viewport() -> Result<(), Failure> {
    let mut tilted_doc = mm_doc();
    let mut vp = Viewport::with_size(Vector3::new(50.0, 50.0, 0.0), 40.0, 40.0);
    vp.id = 2;
    vp.view_direction = Vector3::new(1.0, 0.0, 1.0);
    tilted_doc.add_entity_to_layout(EntityType::Viewport(Box::new(vp)), "Layout1")?;
    assert_matches!(pages(&mut tilted_doc, &PROJECTION, None), Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::View, .. }));
    Ok(())
}

#[test]
fn authoring_refuses_multi_contour_viewport_clip() -> Result<(), Failure> {
    let two_boxes = [(0.0, 0.0, 10.0, 10.0), (20.0, 0.0, 30.0, 10.0)]
        .into_iter()
        .flat_map(|(x0, y0, x1, y1)| {
            [PathEl::MoveTo(Point::new(x0, y0)), PathEl::LineTo(Point::new(x1, y0)), PathEl::LineTo(Point::new(x1, y1)), PathEl::LineTo(Point::new(x0, y1)), PathEl::ClosePath]
        })
        .collect::<BezPath>();
    let multi = Region::new(two_boxes, FillRule::NonZero, TOLERANCE)?;
    let bad_page = pages::Page {
        size: Size::new(100.0, 100.0),
        unit: mm_unit()?,
        viewports: vec![pages::Viewport {
            boundary: Some(multi),
            placement: placement(Affine::IDENTITY)?,
            scale: pages::Scale { paper: NonZero::<u32>::MIN, model: NonZero::<u32>::MIN },
            layers: Vec::new(),
        }],
        layers: Vec::new(),
        fields: BTreeMap::new(),
        ..
    };
    assert_matches!(
        drawing(vec![(Arc::from("Bad"), bad_page)], &AUTHORING),
        Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Boundary, .. })
    );
    Ok(())
}
