use std::assert_matches;
use std::io::Cursor;
use std::sync::Arc;

use acadrust::entities::{EntityType, Hatch, Insert, Line, Point as CadPoint, Ray, Spline, Wipeout, WipeoutClipType};
use acadrust::objects::{ObjectType, SortEntitiesTable};
use acadrust::plot_style::{PlotStyleEntry, PlotStyleTable};
use acadrust::tables::{BlockRecord, LineType, LineTypeComplexData, LineTypeElement};
use acadrust::{Color, DwgReadOptions, Vector2, Vector3};
use approx::assert_abs_diff_eq;
use kurbo::{Affine, BezPath, Point, Shape as _};
use nonempty_collections::nev;
use parlance::{FontFamily, FontFamilyName, GenericFamily};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::{Alignment, Cmyk, Color as DrawingColor, Content, Dashes, Descriptor, Element, Family, Linetype, Pattern, Side, Target};
use rasm_dwg::linework::{Projection, drawing, layers};
use rasm_dwg::{CadError, Format, Reading, Refusal, Unit, read, write};
use rstest::rstest;
use strict_num::NormalizedF64;
use typed_floats::tf64::NonNaNFinite;

use crate::{Failure, authoring, mm_doc, mm_unit, placement, projection, rect_region, srgb_pen, stroke_line, tol, visible_layer};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn add_block_with_entity(doc: &mut acadrust::CadDocument, name: &str, mut entity: EntityType) -> Result<(), Failure> {
    let mut record = BlockRecord::new(name);
    let block_handle = doc.allocate_handle();
    record.handle = block_handle;
    doc.block_records.add_or_replace(record);
    entity.common_mut().owner_handle = block_handle;
    doc.add_entity(entity)?;
    Ok(())
}

#[test]
fn wipeout_inside_inserted_block_clips_prior_model_space_entities() -> Result<(), Failure> {
    let mut doc = mm_doc();
    doc.add_entity(EntityType::Line(Line::from_coords(0.0, 5.0, 0.0, 20.0, 5.0, 0.0)))?;
    let block_name = "MASK_BLOCK";
    let wipeout = Wipeout {
        insertion_point: Vector3::new(5.0, 0.0, 0.0),
        u_vector: Vector3::new(10.0, 0.0, 0.0),
        v_vector: Vector3::new(0.0, 10.0, 0.0),
        size: Vector2::new(1.0, 1.0),
        clip_type: WipeoutClipType::Rectangular,
        clip_boundary_vertices: vec![Vector2::new(-0.5, -0.5), Vector2::new(0.5, 0.5)],
        ..Wipeout::new()
    };
    add_block_with_entity(&mut doc, block_name, EntityType::Wipeout(wipeout))?;
    doc.add_entity(EntityType::Insert(Insert::new(block_name, Vector3::ZERO)))?;
    let (_, out) = layers(&mut doc, &projection()?)?;
    let has_clip = out.iter().flat_map(|l| &l.elements).any(|el| matches!(el, Element::Clip { keep: Side::Outside, elements, .. } if !elements.is_empty()));
    assert!(has_clip, "Wipeout inside an Insert block must wrap earlier model-space linework in an outside Clip");
    Ok(())
}

#[test]
fn block_insert_refuses_undefined_block_and_cyclic_insertion() -> Result<(), Failure> {
    let mut missing = mm_doc();
    missing.add_entity(EntityType::Insert(Insert::new("NO_SUCH_BLOCK", Vector3::ZERO)))?;
    assert_matches!(layers(&mut missing, &projection()?), Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Undefined, .. }));

    let mut cyclic = mm_doc();
    add_block_with_entity(&mut cyclic, "LOOP_A", EntityType::Insert(Insert::new("LOOP_A", Vector3::ZERO)))?;
    cyclic.add_entity(EntityType::Insert(Insert::new("LOOP_A", Vector3::ZERO)))?;
    assert_matches!(layers(&mut cyclic, &projection()?), Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Cycle, .. }));
    Ok(())
}

#[test]
fn sort_entities_table_reorders_draw_sequence() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let h1 = doc.add_entity(EntityType::Line(Line::from_coords(0.0, 0.0, 0.0, 1.0, 0.0, 0.0)))?;
    let h2 = doc.add_entity(EntityType::Line(Line::from_coords(10.0, 0.0, 0.0, 11.0, 0.0, 0.0)))?;
    let mut sort = SortEntitiesTable::new();
    sort.block_owner_handle = doc.header.model_space_block_handle;
    sort.handle = doc.allocate_handle();
    sort.add_entry(h1, acadrust::Handle::new(200));
    sort.add_entry(h2, acadrust::Handle::new(100));
    doc.objects.insert(sort.handle, ObjectType::SortEntitiesTable(sort));
    let (_, out) = layers(&mut doc, &projection()?)?;
    let xs: Vec<f64> = out
        .into_iter()
        .flat_map(|l| l.elements)
        .filter_map(|el| match el {
            Element::Stroke { path, .. } => Some(path.into_inner().bounding_box().x0),
            _ => None,
        })
        .collect();
    assert_eq!(xs, vec![10.0, 0.0], "SortEntitiesTable lower sort handle draws first");
    Ok(())
}

#[rstest]
#[case::cross(2, 2)]
#[case::x_mark(3, 2)]
#[case::tick(4, 1)]
#[case::cross_with_circle_and_square(2 + 32 + 64, 1)]
fn pdmode_and_pdsize_render_point_markers(#[case] mode: i16, #[case] min_segments: usize) -> Result<(), Failure> {
    let mut doc = mm_doc();
    doc.header.point_display_mode = mode;
    doc.header.point_display_size = 4.0;
    let mut pt = CadPoint::new();
    pt.location = Vector3::new(5.0, 5.0, 0.0);
    doc.add_entity(EntityType::Point(pt))?;
    let (_, out) = layers(&mut doc, &projection()?)?;
    let count: usize = out
        .into_iter()
        .flat_map(|l| l.elements)
        .filter_map(|el| match el {
            Element::Stroke { path, .. } => Some(path.into_inner().segments().count()),
            _ => None,
        })
        .sum();
    assert!(count >= min_segments, "mode {mode} yielded {count} segments");
    Ok(())
}

#[test]
fn ctb_and_stb_plot_styles_override_color_lineweight_and_screening() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let mut red_line = Line::from_coords(0.0, 0.0, 0.0, 10.0, 0.0, 0.0);
    red_line.common.color = Color::Index(1);
    doc.add_entity(EntityType::Line(red_line))?;
    if let Some(ObjectType::Layout(layout)) = doc.objects.values_mut().find(|o| matches!(o, ObjectType::Layout(l) if l.block_record == doc.header.model_space_block_handle)) {
        layout.plot_style_sheet = "custom.ctb".to_owned();
    }
    let mut table = PlotStyleTable::identity("custom.ctb");
    table.is_stb = false;
    let mut entry = PlotStyleEntry::default();
    entry.color = Some([0, 0, 0]);
    entry.screening = 50;
    entry.lineweight = 1;
    table.lineweights = vec![0.5];
    table.aci_entries.insert(1, entry);
    let (_, out) = layers(&mut doc, &Projection { tolerance: tol(1e-3)?, plot_styles: vec![table], .. })?;
    let pen = out
        .into_iter()
        .flat_map(|l| l.elements)
        .find_map(|el| match el {
            Element::Stroke { pen, .. } => Some(pen),
            _ => None,
        })
        .ok_or(Failure::Missing("plotted stroke"))?;
    assert_abs_diff_eq!(pen.width.into_inner(), 0.5, epsilon = 1e-6);
    let DrawingColor::Srgb(rgb) = pen.color else { return Err(Failure::Missing("srgb color")) };
    let rgba = rgb.to_rgba8();
    assert!((120..=135).contains(&rgba.r), "50% screening of black against white gives mid-gray, got {rgba:?}");
    Ok(())
}

#[test]
fn refusals_cover_fitted_gradient_linetype_unsupported_device_color_skew_content_and_clipped() -> Result<(), Failure> {
    let mut doc = mm_doc();
    doc.add_entity(EntityType::Spline(Spline { fit_points: vec![Vector3::ZERO, Vector3::new(1.0, 1.0, 0.0)], ..Spline::new() }))?;
    assert_matches!(layers(&mut doc, &projection()?), Err(e) if matches!(e.first(), CadError::Refused { reason: Refusal::Fitted, .. }));

    let mut grad_doc = mm_doc();
    let mut hatch = Hatch::solid();
    hatch.gradient_color.enabled = true;
    grad_doc.add_entity(EntityType::Hatch(Box::new(hatch)))?;
    assert_matches!(layers(&mut grad_doc, &projection()?), Err(e) if matches!(e.first(), CadError::Refused { reason: Refusal::Gradient, .. }));

    let mut ray_doc = mm_doc();
    ray_doc.add_entity(EntityType::Ray(Ray::new(Vector3::ZERO, Vector3::UNIT_X)))?;
    assert_matches!(layers(&mut ray_doc, &projection()?), Err(e) if matches!(e.first(), CadError::Refused { reason: Refusal::Unsupported, .. }));

    let mut complex_lt_doc = mm_doc();
    let mut lt = LineType::new("COMPLEX");
    lt.handle = complex_lt_doc.allocate_handle();
    lt.elements.push(LineTypeElement {
        length: 1.0,
        complex: Some(LineTypeComplexData { flags: 2, text: Some("GAS".to_owned()), ..Default::default() }),
    });
    complex_lt_doc.line_types.add_or_replace(lt);
    let mut line = Line::from_coords(0.0, 0.0, 0.0, 10.0, 0.0, 0.0);
    line.common.linetype = "COMPLEX".to_owned();
    complex_lt_doc.add_entity(EntityType::Line(line))?;
    assert_matches!(layers(&mut complex_lt_doc, &projection()?), Err(e) if matches!(e.first(), CadError::Refused { reason: Refusal::Linetype, .. }));

    let cmyk_el = Element::Fill { region: rect_region(0.0, 0.0, 5.0, 5.0)?, color: DrawingColor::Cmyk(Cmyk { cyan: 0, magenta: 0, yellow: 0, black: 255 }), opacity: NormalizedF64::ONE };
    assert_matches!(
        drawing(vec![visible_layer("L", vec![cmyk_el])], mm_unit()?, &authoring(Unit::Millimeters)?),
        Err(e) if matches!(e.first(), CadError::Refused { reason: Refusal::DeviceColor, .. })
    );

    let skewed_hatch = Element::Hatch {
        region: rect_region(0.0, 0.0, 10.0, 10.0)?,
        pattern: Pattern { families: nev![Family::try_new(Descriptor { angle: 0.0, origin: Point::ORIGIN, delta: kurbo::Vec2::new(0.0, 1.0), dashes: None }).map_err(|_| Failure::Missing("family"))?], target: Target::Model },
        placement: placement(Affine::scale_non_uniform(2.0, 1.0))?,
        pen: srgb_pen(0, 0, 0, 0.25)?,
    };
    assert_matches!(
        drawing(vec![visible_layer("L", vec![skewed_hatch])], mm_unit()?, &authoring(Unit::Millimeters)?),
        Err(e) if matches!(e.first(), CadError::Refused { reason: Refusal::Skew, .. })
    );

    let placed_el = Element::Placed { content: Content::Svg(Arc::from(b"<svg/>".as_slice())), placement: placement(Affine::IDENTITY)?, .. };
    assert_matches!(
        drawing(vec![visible_layer("L", vec![placed_el])], mm_unit()?, &authoring(Unit::Millimeters)?),
        Err(e) if matches!(e.first(), CadError::Refused { reason: Refusal::Content, .. })
    );

    let clipped_text = Element::Clip {
        region: rect_region(0.0, 0.0, 10.0, 10.0)?,
        keep: Side::Inside,
        elements: vec![Element::Text {
            text: rasm_drawing::Text {
                content: Arc::from("Clipped"),
                family: FontFamily::Single(FontFamilyName::Generic(GenericFamily::SansSerif)),
                size: tol(2.0)?,
                placement: placement(Affine::IDENTITY)?,
                ..
            },
            color: DrawingColor::Srgb(color::OpaqueColor::BLACK),
            opacity: NormalizedF64::ONE,
        }]
        .into(),
    };
    assert_matches!(
        drawing(vec![visible_layer("L", vec![clipped_text])], mm_unit()?, &authoring(Unit::Millimeters)?),
        Err(e) if matches!(e.first(), CadError::Refused { reason: Refusal::Clipped, .. })
    );
    Ok(())
}

#[property_test]
fn linework_drawing_roundtrips_strokes_fills_and_dashed_periods_through_dxf(
    #[strategy = 1.0_f64..100.0] x: f64,
    #[strategy = 1.0_f64..100.0] y: f64,
    #[strategy = 0.5_f64..5.0] dash: f64,
    #[strategy = 0.5_f64..5.0] gap: f64,
    #[strategy = 0.0_f64..10.0] offset: f64,
) {
    let mut bp = BezPath::new();
    bp.move_to((0.0, 0.0));
    bp.line_to((x, y));
    let dashes = Dashes::try_new(nev![dash, gap]).map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
    let stroke = Element::Stroke {
        path: rasm_drawing::Path::try_new(bp).map_err(|e| TestCaseError::fail(format!("{e:?}")))?,
        pen: srgb_pen(10, 20, 30, 0.35).map_err(|e| TestCaseError::fail(e.to_string()))?,
        linetype: Some(Linetype {
            dashes,
            alignment: Alignment::Start { dash_offset: NonNaNFinite::new(offset).map_err(|e| TestCaseError::fail(format!("{e:?}")))? },
            target: Target::Model,
        }),
    };
    let fill = Element::Fill {
        region: rect_region(0.0, 0.0, x, y).map_err(|e| TestCaseError::fail(e.to_string()))?,
        color: DrawingColor::Srgb(color::OpaqueColor::from_rgb8(40, 50, 60)),
        opacity: NormalizedF64::ONE,
    };
    let doc = drawing(vec![visible_layer("A", vec![stroke, fill])], mm_unit().map_err(|e| TestCaseError::fail(e.to_string()))?, &authoring(Unit::Millimeters).map_err(|e| TestCaseError::fail(e.to_string()))?)
        .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
    let mut bytes = Cursor::new(Vec::new());
    write(&doc, Format::Dxf, |_| false, &mut bytes).map_err(|e| TestCaseError::fail(e.to_string()))?;
    let mut reloaded = read(Cursor::new(bytes.into_inner()), Reading { options: DwgReadOptions::default(), .. }).map_err(|e| TestCaseError::fail(e.to_string()))?.document;
    let (_, out) = layers(&mut reloaded, &projection().map_err(|e| TestCaseError::fail(e.to_string()))?).map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
    let elems: Vec<_> = out.into_iter().flat_map(|l| l.elements).collect();
    prop_assert_eq!(elems.len(), 2);
    let (got_stroke, got_fill) = match (&elems[0], &elems[1]) {
        (Element::Stroke { path, linetype, .. }, Element::Fill { region, .. }) => (path, (linetype, region)),
        _ => return Err(TestCaseError::fail("expected stroke then fill")),
    };
    let bb = (**got_stroke).bounding_box();
    prop_assert!((bb.x1 - x).abs() <= 1e-3 && (bb.y1 - y).abs() <= 1e-3);
    let lt = got_fill.0.as_ref().ok_or_else(|| TestCaseError::fail("missing linetype"))?;
    let period: f64 = lt.dashes.iter().sum();
    prop_assert!((period - (dash + gap)).abs() <= 1e-6, "period={} want={}", period, dash + gap);
    prop_assert!((got_fill.1.area() - x * y).abs() <= 1e-2);
    let _ = stroke_line(0.0, 0.0, 1.0, 1.0);
}
