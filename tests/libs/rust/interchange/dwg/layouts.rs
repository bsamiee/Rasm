use std::assert_matches;
use std::collections::BTreeMap;
use std::num::NonZero;
use std::sync::Arc;

use acadrust::entities::{EntityType, Line, Viewport};
use acadrust::objects::{ObjectType, PlotPaperUnits};
use acadrust::Vector3;
use approx::assert_abs_diff_eq;
use kurbo::{Affine, BezPath, Point, Size};
use linesweeper::FillRule;
use rasm_drawing::{Element, Region, pages};
use rasm_dwg::layouts::{drawing, pages as read_pages, set};
use rasm_dwg::{CadError, Refusal, Unit};
use rstest::rstest;

use crate::{Failure, authoring, mm_doc, mm_unit, placement, projection, rect_region, stroke_line, tol, visible_layer};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn layouts_drawing_and_pages_roundtrip_sheet_viewports_and_sheet_set_fields() -> Result<(), Failure> {
    let sheet_size = Size::new(420.0, 297.0);
    let model_layer = visible_layer("WALLS", vec![stroke_line(0.0, 0.0, 100.0, 50.0)?]);
    let border_layer = visible_layer("TITLE", vec![stroke_line(10.0, 10.0, 410.0, 10.0)?]);
    let viewport = pages::Viewport {
        boundary: Some(rect_region(20.0, 20.0, 220.0, 220.0)?),
        placement: placement(Affine::translate((20.0, 20.0)))?,
        scale: pages::Scale { paper: NonZero::new(1).ok_or(Failure::Missing("nz"))?, model: NonZero::new(2).ok_or(Failure::Missing("nz"))? },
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
    let mut doc = drawing(input.clone(), &authoring(Unit::Millimeters)?)?;
    let database = set(&doc, "Project Set", "plan.dwg", &input);
    let out = read_pages(&mut doc, &projection()?, Some((&database, "plan.dwg")))?;
    assert_eq!(out.len(), 1);
    let (name, got) = &out[0];
    assert_eq!(&**name, "Sheet1");
    assert_abs_diff_eq!(got.size.width, 420.0, epsilon = 1e-6);
    assert_abs_diff_eq!(got.size.height, 297.0, epsilon = 1e-6);
    assert_eq!(got.viewports.len(), 1);
    assert_eq!(got.viewports[0].scale.paper.get(), 1);
    assert_eq!(got.viewports[0].scale.model.get(), 2);
    assert_eq!(got.fields.get("Number").map(|s| &**s), Some("A-101"));
    assert_eq!(got.fields.get("Title").map(|s| &**s), Some("Ground Floor Plan"));
    assert_eq!(got.fields.get("Discipline").map(|s| &**s), Some("Architecture"));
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
    if let Some(ObjectType::Layout(layout)) = doc.objects.values_mut().find(|o| matches!(o, ObjectType::Layout(l) if l.block_record == paper_block)) {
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
    }
    doc.add_entity_to_layout(EntityType::Line(Line::from_coords(20.0, 30.0, 0.0, 20.0, 30.0, 0.0)), "Layout1")?;
    let out = read_pages(&mut doc, &projection()?, None)?;
    assert_eq!(out.len(), 1);
    let page = &out[0].1;
    assert_abs_diff_eq!(page.size.width, want_w, epsilon = 1e-6);
    assert_abs_diff_eq!(page.size.height, want_h, epsilon = 1e-6);
    let got_point = page
        .layers
        .iter()
        .flat_map(|l| &l.elements)
        .find_map(|el| match el {
            Element::Stroke { path, .. } => path.elements().first().and_then(|e| e.end_point()),
            _ => None,
        })
        .ok_or(Failure::Missing("paper stroke"))?;
    assert_abs_diff_eq!(got_point.x, want_point.x, epsilon = 1e-6);
    assert_abs_diff_eq!(got_point.y, want_point.y, epsilon = 1e-6);
    Ok(())
}

#[test]
fn layouts_refuses_pixel_paper_units_non_plan_viewport_and_multi_contour_clip() -> Result<(), Failure> {
    let mut pixel_doc = mm_doc();
    let paper = pixel_doc.header.paper_space_block_handle;
    if let Some(ObjectType::Layout(layout)) = pixel_doc.objects.values_mut().find(|o| matches!(o, ObjectType::Layout(l) if l.block_record == paper)) {
        layout.plot_paper_units = PlotPaperUnits::Pixels.to_code();
    }
    assert_matches!(read_pages(&mut pixel_doc, &projection()?, None), Err(e) if matches!(e.first(), CadError::Refused { reason: Refusal::Units, .. }));

    let mut tilted_doc = mm_doc();
    let mut vp = Viewport::with_size(Vector3::new(50.0, 50.0, 0.0), 40.0, 40.0);
    vp.id = 2;
    vp.view_direction = Vector3::new(1.0, 0.0, 1.0);
    tilted_doc.add_entity_to_layout(EntityType::Viewport(Box::new(vp)), "Layout1")?;
    assert_matches!(read_pages(&mut tilted_doc, &projection()?, None), Err(e) if matches!(e.first(), CadError::Refused { reason: Refusal::View, .. }));

    let mut two_boxes = BezPath::new();
    for (x0, y0, x1, y1) in [(0.0, 0.0, 10.0, 10.0), (20.0, 0.0, 30.0, 10.0)] {
        two_boxes.move_to((x0, y0));
        two_boxes.line_to((x1, y0));
        two_boxes.line_to((x1, y1));
        two_boxes.line_to((x0, y1));
        two_boxes.close_path();
    }
    let multi = Region::new(two_boxes, FillRule::NonZero, tol(1e-3)?)?;
    let bad_page = pages::Page {
        size: Size::new(100.0, 100.0),
        unit: mm_unit()?,
        viewports: vec![pages::Viewport {
            boundary: Some(multi),
            placement: placement(Affine::IDENTITY)?,
            scale: pages::Scale { paper: NonZero::new(1).ok_or(Failure::Missing("nz"))?, model: NonZero::new(1).ok_or(Failure::Missing("nz"))? },
            layers: Vec::new(),
        }],
        layers: Vec::new(),
        fields: BTreeMap::new(),
        ..
    };
    assert_matches!(
        drawing(vec![(Arc::from("Bad"), bad_page)], &authoring(Unit::Millimeters)?),
        Err(e) if matches!(e.first(), CadError::Refused { reason: Refusal::Boundary, .. })
    );
    Ok(())
}
