use std::assert_matches;
use std::io::Cursor;
use std::sync::Arc;

use acadrust::entities::{EntityType, Hatch, Insert, Line, Ray, Spline, Wipeout, WipeoutClipType};
use acadrust::objects::{ObjectType, SortEntitiesTable};
use acadrust::plot_style::{PlotStyleEntry, PlotStyleTable};
use acadrust::tables::{BlockRecord, Layer, LineType, LineTypeComplexData, LineTypeElement};
use acadrust::{Color, DwgReadOptions, Vector2, Vector3};
use approx::assert_abs_diff_eq;
use kurbo::{Affine, BezPath, Point, Rect, Shape as _};
use nonempty_collections::nev;
use parlance::{FontFamily, FontFamilyName, GenericFamily};
use proptest::strategy::Just;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, prop_oneof, property_test};
use rasm_drawing::{Alignment, Cmyk, Content, Dashes, Descriptor, Element, Family, Linetype, Pattern, Side, Target};
use rasm_dwg::linework::{Projection, drawing, layers};
use rasm_dwg::{CadError, Format, Reading, Refusal, read, write};
use rstest::rstest;
use strict_num::NormalizedF64;
use typed_floats::as_const;
use typed_floats::tf64::NonNaNFinite;
use uom::ConstZero as _;
use uom::si::f64::Angle;

use crate::{AUTHORING, Failure, Missing, PROJECTION, TOLERANCE, mm_doc, mm_unit, placement, rect_region, srgb_pen, visible_layer};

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
#[stacksafe::stacksafe]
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
    doc.add_entity(EntityType::Line(Line::from_coords(7.0, 2.0, 0.0, 13.0, 2.0, 0.0)))?;
    let (_, out) = layers(&mut doc, &PROJECTION)?;
    let elements = out.into_iter().flat_map(|layer| layer.elements).collect::<Vec<_>>();
    let (region, clipped, after) = match elements.as_slice() {
        [Element::Clip { region, keep: Side::Outside, elements: clipped }, Element::Stroke { path: after, .. }] => Ok((region, clipped, after)),
        _ => Err(Failure::Missing(Missing::OutsideClipFollowedByUnmaskedStroke)),
    }?;
    assert_eq!(region.bounding_box(), Rect::new(5.0, 0.0, 15.0, 10.0));
    assert_abs_diff_eq!(region.area(), 100.0, epsilon = 1.0e-6);
    let before = match clipped.as_slice() {
        [Element::Stroke { path: before, .. }] => Ok(before),
        _ => Err(Failure::Missing(Missing::ClippedPrecedingStroke)),
    }?;
    assert_eq!(before.bounding_box(), Rect::new(0.0, 5.0, 20.0, 5.0));
    assert_eq!(after.bounding_box(), Rect::new(7.0, 2.0, 13.0, 2.0));
    Ok(())
}

#[test]
fn block_insert_refuses_undefined_block() -> Result<(), Failure> {
    let mut missing = mm_doc();
    missing.add_entity(EntityType::Insert(Insert::new("NO_SUCH_BLOCK", Vector3::ZERO)))?;
    assert_matches!(layers(&mut missing, &PROJECTION), Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Undefined, .. }));
    Ok(())
}

#[test]
fn block_insert_refuses_cyclic_insertion() -> Result<(), Failure> {
    let mut cyclic = mm_doc();
    add_block_with_entity(&mut cyclic, "LOOP_A", EntityType::Insert(Insert::new("LOOP_A", Vector3::ZERO)))?;
    cyclic.add_entity(EntityType::Insert(Insert::new("LOOP_A", Vector3::ZERO)))?;
    assert_matches!(layers(&mut cyclic, &PROJECTION), Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Cycle, .. }));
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
    let (_, out) = layers(&mut doc, &PROJECTION)?;
    let xs: Vec<f64> = out
        .into_iter()
        .flat_map(|layer| layer.elements)
        .filter_map(|el| match el {
            Element::Stroke { path, .. } => Some(path.into_inner().bounding_box().x0),
            Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
        })
        .collect();
    assert_eq!(xs, vec![10.0, 0.0], "SortEntitiesTable lower sort handle draws first");
    Ok(())
}

#[rstest]
#[case::cross(2, Rect::new(3.0, 3.0, 7.0, 7.0), 8.0)]
#[case::x_mark(3, Rect::new(3.0, 3.0, 7.0, 7.0), 8.0 * 2.0_f64.sqrt())]
#[case::tick(4, Rect::new(5.0, 5.0, 5.0, 7.0), 2.0)]
#[case::cross_with_circle_and_square(2 + 32 + 64, Rect::new(3.0, 3.0, 7.0, 7.0), 4.0_f64.mul_add(core::f64::consts::PI, 24.0))]
fn pdmode_and_pdsize_render_point_markers(#[case] mode: i16, #[case] expected: Rect, #[case] length: f64) -> Result<(), Failure> {
    let mut doc = mm_doc();
    doc.header.point_display_mode = mode;
    doc.header.point_display_size = 4.0;
    let mut pt = acadrust::entities::Point::new();
    pt.location = Vector3::new(5.0, 5.0, 0.0);
    doc.add_entity(EntityType::Point(pt))?;
    let (_, out) = layers(&mut doc, &PROJECTION)?;
    let paths = out
        .into_iter()
        .flat_map(|layer| layer.elements)
        .filter_map(|el| match el {
            Element::Stroke { path, .. } => Some(path.into_inner()),
            Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
        })
        .collect::<Vec<_>>();
    let [path] = paths.as_slice().as_array().ok_or(Failure::Missing(Missing::PointMarker))?;
    assert_abs_diff_eq!(path.bounding_box().x0, expected.x0, epsilon = 1.0e-6);
    assert_abs_diff_eq!(path.bounding_box().x1, expected.x1, epsilon = 1.0e-6);
    assert_abs_diff_eq!(path.bounding_box().y0, expected.y0, epsilon = 1.0e-6);
    assert_abs_diff_eq!(path.bounding_box().y1, expected.y1, epsilon = 1.0e-6);
    assert_abs_diff_eq!(path.perimeter(1.0e-5), length, epsilon = 1.0e-3);
    Ok(())
}

#[rstest]
#[case::ctb("custom.ctb", false, 0.5)]
#[case::stb("custom.stb", true, 0.75)]
fn ctb_and_stb_plot_styles_override_color_lineweight_and_screening(#[case] filename: &str, #[case] named: bool, #[case] expected_width: f64) -> Result<(), Failure> {
    let mut doc = mm_doc();
    let mut red_line = Line::from_coords(0.0, 0.0, 0.0, 10.0, 0.0, 0.0);
    red_line.common.color = Color::Index(1);
    red_line.common.layer = "PENS".to_owned();
    let handle = doc.allocate_handle();
    doc.layers.add_or_replace(Layer { handle, plot_style: "Specific".to_owned(), ..Layer::new("PENS") });
    doc.add_entity(EntityType::Line(red_line))?;
    let layout = doc
        .objects
        .values_mut()
        .find_map(|object| match object {
            ObjectType::Layout(candidate) if candidate.block_record == doc.header.model_space_block_handle => Some(candidate),
            _ => None,
        })
        .ok_or(Failure::Missing(Missing::ModelLayout))?;
    layout.plot_style_sheet = filename.to_owned();
    let mut table = PlotStyleTable::identity(filename);
    table.is_stb = named;
    let entry = PlotStyleEntry { color: Some([0, 0, 0]), screening: 50, lineweight: 1, ..PlotStyleEntry::default() };
    table.lineweights = vec![0.5];
    if named {
        table.scale_factor = 1.5;
        table.apply_factor = true;
        table.named_entries.insert("Specific".to_owned(), entry);
    } else {
        table.aci_entries[1] = entry;
    }
    let (_, out) = layers(&mut doc, &Projection { tolerance: TOLERANCE, plot_styles: vec![table], .. })?;
    let pen = out
        .into_iter()
        .flat_map(|layer| layer.elements)
        .find_map(|el| match el {
            Element::Stroke { pen, .. } => Some(pen),
            Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
        })
        .ok_or(Failure::Missing(Missing::PlottedStroke))?;
    assert_abs_diff_eq!(pen.width.get(), expected_width, epsilon = 1.0e-6);
    let rgb = match pen.color {
        rasm_drawing::Color::Srgb(rgb) => Ok(rgb),
        rasm_drawing::Color::Cmyk(_) | rasm_drawing::Color::Spot { .. } => Err(Failure::Missing(Missing::SrgbColor)),
    }?;
    let rgba = rgb.to_rgba8();
    assert_eq!((rgba.r, rgba.g, rgba.b), (128, 128, 128));
    Ok(())
}

#[rstest]
#[case::fit_only(EntityType::Spline(Spline { fit_points: vec![Vector3::ZERO, Vector3::new(1.0, 1.0, 0.0)], ..Spline::new() }), Refusal::Fitted)]
#[case::unsupported_ray(EntityType::Ray(Ray::new(Vector3::ZERO, Vector3::UNIT_X)), Refusal::Unsupported)]
fn projected_entities_refuse_unrepresentable_geometry(#[case] entity: EntityType, #[case] expected: Refusal) -> Result<(), Failure> {
    let mut doc = mm_doc();
    let handle = doc.add_entity(entity)?;
    assert_matches!(
        layers(&mut doc, &PROJECTION),
        Err(errors) if matches!(
            errors.first(),
            CadError::Refused { subject: rasm_dwg::Subject::Record { handle: refused, .. }, reason } if *reason == expected && *refused == handle
        )
    );
    Ok(())
}

#[test]
fn gradient_hatches_are_refused() -> Result<(), Failure> {
    let mut grad_doc = mm_doc();
    let mut hatch = Hatch::solid();
    hatch.gradient_color.enabled = true;
    grad_doc.add_entity(EntityType::Hatch(Box::new(hatch)))?;
    assert_matches!(layers(&mut grad_doc, &PROJECTION), Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Gradient, .. }));
    Ok(())
}

#[test]
fn complex_linetypes_are_refused() -> Result<(), Failure> {
    let mut complex_lt_doc = mm_doc();
    let mut lt = LineType::new("COMPLEX");
    lt.handle = complex_lt_doc.allocate_handle();
    lt.elements.push(LineTypeElement { length: 1.0, complex: Some(LineTypeComplexData::default()) });
    complex_lt_doc.line_types.add_or_replace(lt);
    let mut line = Line::from_coords(0.0, 0.0, 0.0, 10.0, 0.0, 0.0);
    line.common.linetype = "COMPLEX".to_owned();
    complex_lt_doc.add_entity(EntityType::Line(line))?;
    assert_matches!(layers(&mut complex_lt_doc, &PROJECTION), Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Linetype, .. }));
    Ok(())
}

#[test]
fn authoring_refuses_device_color() -> Result<(), Failure> {
    let cmyk_el = Element::Fill { region: rect_region(0.0, 0.0, 5.0, 5.0)?, color: rasm_drawing::Color::Cmyk(Cmyk { cyan: 0, magenta: 0, yellow: 0, black: 255 }), opacity: NormalizedF64::ONE };
    assert_matches!(
        drawing(vec![visible_layer("L", vec![cmyk_el])], mm_unit()?, &AUTHORING),
        Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::DeviceColor, .. })
    );
    Ok(())
}

#[test]
fn authoring_refuses_skewed_hatch_pattern() -> Result<(), Failure> {
    let skewed_hatch = Element::Hatch {
        region: rect_region(0.0, 0.0, 10.0, 10.0)?,
        pattern: Pattern { families: nev![Family::try_new(Descriptor { angle: Angle::ZERO, origin: Point::ORIGIN, delta: kurbo::Vec2::new(0.0, 1.0), dashes: None })?], target: Target::Model },
        placement: placement(Affine::scale_non_uniform(2.0, 1.0))?,
        pen: srgb_pen(0, 0, 0, as_const!(PositiveFinite, 0.25)),
    };
    assert_matches!(
        drawing(vec![visible_layer("L", vec![skewed_hatch])], mm_unit()?, &AUTHORING),
        Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Skew, .. })
    );
    Ok(())
}

#[test]
fn authoring_refuses_placed_external_content() -> Result<(), Failure> {
    let placed_el = Element::Placed { content: Content::Svg(Arc::from(b"<svg/>".as_slice())), placement: placement(Affine::IDENTITY)?, .. };
    assert_matches!(
        drawing(vec![visible_layer("L", vec![placed_el])], mm_unit()?, &AUTHORING),
        Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Content, .. })
    );
    Ok(())
}

#[test]
fn authoring_refuses_clipped_text() -> Result<(), Failure> {
    let clipped_text = Element::Clip {
        region: rect_region(0.0, 0.0, 10.0, 10.0)?,
        keep: Side::Inside,
        elements: vec![Element::Text {
            text: rasm_drawing::Text {
                content: Arc::from("Clipped"),
                family: FontFamily::Single(FontFamilyName::Generic(GenericFamily::SansSerif)),
                size: as_const!(StrictlyPositiveFinite, 2.0),
                placement: placement(Affine::IDENTITY)?,
                ..
            },
            color: rasm_drawing::Color::Srgb(color::OpaqueColor::BLACK),
            opacity: NormalizedF64::ONE,
        }]
        .into(),
    };
    assert_matches!(
        drawing(vec![visible_layer("L", vec![clipped_text])], mm_unit()?, &AUTHORING),
        Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Clipped, .. })
    );
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(48))]
fn linework_drawing_roundtrips_strokes_fills_hatch_text_and_dashed_periods(
    #[strategy = 1.0_f64..100.0] x: f64,
    #[strategy = 1.0_f64..100.0] y: f64,
    #[strategy = 0.5_f64..5.0] dash: f64,
    #[strategy = 0.5_f64..5.0] gap: f64,
    #[strategy = 0.0_f64..10.0] offset: f64,
    #[strategy = prop_oneof![Just(Format::Dxf), Just(Format::BinaryDxf), Just(Format::Dwg)]] format: Format,
) {
    let mut bp = BezPath::new();
    bp.move_to((0.0, 0.0));
    bp.line_to((x, y));
    let dashes = Dashes::try_new(nev![dash, gap]).map_err(|errors| TestCaseError::fail(format!("{errors:?}")))?;
    let stroke = Element::Stroke {
        path: rasm_drawing::Path::try_new(bp).map_err(|errors| TestCaseError::fail(format!("{errors:?}")))?,
        pen: srgb_pen(10, 20, 30, as_const!(PositiveFinite, 0.35)),
        linetype: Some(Linetype {
            dashes,
            alignment: Alignment::Start { dash_offset: NonNaNFinite::new(offset).map_err(|errors| TestCaseError::fail(format!("{errors:?}")))? },
            target: Target::Model,
        }),
    };
    let original_fill = Element::Fill {
        region: rect_region(0.0, 0.0, x, y).map_err(|error| TestCaseError::fail(error.to_string()))?,
        color: rasm_drawing::Color::Srgb(color::OpaqueColor::from_rgb8(40, 50, 60)),
        opacity: NormalizedF64::ONE,
    };
    let original_hatch = Element::Hatch {
        region: rect_region(0.0, 0.0, x, y).map_err(|error| TestCaseError::fail(error.to_string()))?,
        pattern: Pattern {
            families: nev![
                Family::try_new(Descriptor { angle: Angle::ZERO, origin: Point::new(1.0, 2.0), delta: kurbo::Vec2::new(0.0, 2.5), dashes: None })
                    .map_err(|errors| TestCaseError::fail(format!("{errors:?}")))?
            ],
            target: Target::Model,
        },
        placement: placement(Affine::IDENTITY).map_err(|error| TestCaseError::fail(error.to_string()))?,
        pen: srgb_pen(50, 60, 70, as_const!(PositiveFinite, 0.35)),
    };
    let original_text = Element::Text {
        text: rasm_drawing::Text {
            content: Arc::from("Grid A"),
            size: as_const!(StrictlyPositiveFinite, 3.0),
            family: FontFamily::Single(FontFamilyName::Generic(GenericFamily::SansSerif)),
            placement: placement(Affine::translate((x, y)) * Affine::FLIP_Y).map_err(|error| TestCaseError::fail(error.to_string()))?,
            ..
        },
        color: rasm_drawing::Color::Srgb(color::OpaqueColor::from_rgb8(80, 90, 100)),
        opacity: NormalizedF64::ONE,
    };
    let doc = drawing(vec![visible_layer("A", vec![stroke, original_fill, original_hatch, original_text])], mm_unit().map_err(|error| TestCaseError::fail(error.to_string()))?, &AUTHORING)
        .map_err(|errors| TestCaseError::fail(format!("{errors:?}")))?;
    let mut bytes = Cursor::new(Vec::new());
    write(&doc, format, |_| false, &mut bytes).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let mut reloaded = read(Cursor::new(bytes.into_inner()), Reading { options: DwgReadOptions::default(), .. }).map_err(|error| TestCaseError::fail(error.to_string()))?.document;
    let (_, out) = layers(&mut reloaded, &PROJECTION).map_err(|errors| TestCaseError::fail(format!("{errors:?}")))?;
    let elems: Vec<_> = out.into_iter().flat_map(|layer| layer.elements).collect();
    let (path, linetype, pen, fill, hatch, pattern, text) = match elems.as_slice() {
        [Element::Stroke { path, linetype, pen }, Element::Fill { region: fill, .. }, Element::Hatch { region: hatch, pattern, .. }, Element::Text { text, .. }] =>
            Ok((path, linetype, pen, fill, hatch, pattern, text)),
        _ => Err(TestCaseError::fail(format!("{format} lost or reordered the stroke, fill, hatch or text"))),
    }?;
    let bb = path.bounding_box();
    prop_assert!((bb.x1 - x).abs() <= 1.0e-3 && (bb.y1 - y).abs() <= 1.0e-3);
    prop_assert!(bb.x0.abs() <= 1.0e-3 && bb.y0.abs() <= 1.0e-3);
    prop_assert!((pen.width.get() - 0.35).abs() <= 1.0e-6);
    prop_assert_eq!(&pen.color, &rasm_drawing::Color::Srgb(color::OpaqueColor::from_rgb8(10, 20, 30)));
    let lt = linetype.as_ref().ok_or_else(|| TestCaseError::fail("missing linetype"))?;
    let period: f64 = lt.dashes.iter().sum();
    prop_assert!((period - (dash + gap)).abs() <= 1.0e-6, "period={} want={}", period, dash + gap);
    let expected_area = x * y;
    prop_assert!((fill.area() - expected_area).abs() <= 1.0e-2);
    prop_assert!((hatch.area() - expected_area).abs() <= 1.0e-2);
    prop_assert_eq!(pattern.families.len().get(), 1);
    let family = pattern.families.first();
    prop_assert!((family.delta.y - 2.5).abs() <= 1.0e-6);
    prop_assert_eq!(family.origin, Point::new(1.0, 2.0));
    prop_assert_eq!(&*text.content, "Grid A");
    prop_assert_eq!(*text.placement * Point::ORIGIN, Point::new(x, y));
    prop_assert!((text.size.get() - 3.0).abs() <= 1.0e-6);
}
