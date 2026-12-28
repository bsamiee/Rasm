use core::assert_matches;
use core::panic::Location;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use color::{OpaqueColor, Srgb};
use hayro_interpret::InterpreterSettings;
use kurbo::{Affine, Point, Rect, Size, Vec2};
use pdf_writer::writers::Page;
use pdf_writer::{Pdf, Ref};
use rasm_drawing::Visibility;
use rasm_drawing::pages::Layer;
use rasm_pdf::authoring::author;
use rasm_pdf::extraction::resources::inventory;
use rasm_pdf::layers::{Event, Group, Session, groups};
use rasm_pdf::proofs::Renderer;
use rasm_pdf::proofs::overlay::{Overlay, Registration, align_points, align_regions, overlay};
use rasm_pdf::{Document, PdfError};

use crate::errors::Failure;
use crate::fixtures::{base_options, filled_layer, raster, raw_pages, rect_fill, simple_page};

// --- [VALUES] --------------------------------------------------------------------------

const INKS: [OpaqueColor<Srgb>; 2] = [OpaqueColor::new([1.0, 0.0, 0.0]), OpaqueColor::new([0.0, 0.0, 1.0])];

// --- [FIXTURES] ------------------------------------------------------------------------

fn source_page(size: [f32; 2], stream: &[u8], configure: impl FnMut(usize, &mut Page<'_>)) -> Result<Document, Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, size, [stream], configure)?;
    pdf.catalog(ids.bump()).pages(tree);
    Ok(Document::new(pdf.finish(), None)?)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [ALIGNMENT]

#[test]
fn control_points_recover_translation_similarity_and_full_affine() -> Result<(), Failure> {
    let controls = [Point::new(10.0, 20.0), Point::new(40.0, 20.0), Point::new(10.0, 50.0), Point::new(120.0, 180.0)];
    let translation = Affine::translate(Vec2::new(-12.0, 7.0));
    let similarity = Affine::rotate(0.6).then_scale(1.4).then_translate(Vec2::new(13.0, -34.0));
    let affine = Affine::new([1.5, -0.4, 0.3, 0.8, -7.0, 24.0]);
    [(translation, 1), (similarity, 2), (affine, 3), (affine, 4)].into_iter().try_for_each(|(expected, count)| {
        let points = controls.map(|point| [point, expected * point]);
        let actual = align_points(&points[..count]).ok_or(Location::caller())?;
        controls.into_iter().for_each(|point| assert_abs_diff_eq!((actual * point).distance(expected * point), 0.0, epsilon = 1.0e-10));
        Ok(())
    })
}

#[test]
fn overdetermined_controls_fit_all_correspondences() -> Result<(), Failure> {
    let points = [[Point::new(0.0, 0.0), Point::new(4.0, -5.0)], [Point::new(40.0, 0.0), Point::new(42.0, -5.0)], [Point::new(0.0, 50.0), Point::new(2.0, 45.0)], [
        Point::new(40.0, 50.0),
        Point::new(44.0, 45.0),
    ]];
    let mapped = align_points(&points).ok_or(Location::caller())? * Point::new(3.0, 7.0);
    assert_abs_diff_eq!(mapped.distance(Point::new(6.0, 2.0)), 0.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn region_alignment_maps_both_axes_and_rejects_degenerate_controls() -> Result<(), Failure> {
    let source = Rect::new(25.0, -8.0, 106.0, 88.0);
    let target = Rect::new(-5.0, 53.0, 17.0, 74.0);
    let map = align_regions([source, target])?;
    let found = map.transform_rect_bbox(source);
    assert_abs_diff_eq!(found.origin().distance(target.origin()), 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(found.width(), target.width(), epsilon = 1.0e-12);
    assert_abs_diff_eq!(found.height(), target.height(), epsilon = 1.0e-12);
    assert_matches!(align_regions([source, Rect::ZERO]), Err(PdfError::Area(bounds)) if bounds == Rect::ZERO);
    assert_eq!(align_points(&[[Point::ORIGIN; 2]; 2]), None);
    let collinear = [Point::new(4.0, 0.0), Point::new(12.0, 2.0), Point::new(20.0, 4.0)];
    assert_eq!(align_points(&collinear.map(|point| [point, point + Vec2::new(4.0, 2.0)])), None);
    let triangle = [Point::ORIGIN, Point::new(1.0, 3.0), Point::new(2.0, 2.0)];
    assert_eq!(align_points(&core::array::from_fn::<_, 3, _>(|index| [triangle[index], collinear[index]])), None);
    Ok(())
}

// --- [TINTED]

#[test]
fn overlay_respects_user_unit_scaling() -> Result<(), Failure> {
    let scaled_doc = source_page([100.0; 2], b"0 0 0 rg 10 50 40 40 re f", |_, page| {
        page.user_unit(2.0);
    })?;
    let overlaid = overlay([&scaled_doc; 2], [Registration { pages: [0; 2], .. }], Overlay::Tinted(INKS))?;
    let (width, height) = overlaid.page(0)?.render_dimensions();
    assert_abs_diff_eq!(width, 200.0, epsilon = 1.0e-4);
    assert_abs_diff_eq!(height, 200.0, epsilon = 1.0e-4);
    let image = Renderer::new(&overlaid, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!(image.dimensions(), (200, 200));
    assert_eq!(image.get_pixel(75, 75).0, [0, 0, 0, 255]);
    assert_eq!(image.get_pixel(110, 75).0, [255, 255, 255, 255]);
    Ok(())
}

#[test]
fn overlay_separates_differences_by_color_and_darkens_matching_geometry() -> Result<(), Failure> {
    let options = base_options()?;
    let common = rect_fill(Rect::new(10.0, 10.0, 40.0, 40.0), [0.0; 3])?;
    let [earlier, later] = [10.0, 55.0].try_map(|y| {
        let distinct = rect_fill(Rect::new(55.0, y, 85.0, y + 30.0), [0.0; 3])?;
        let page = simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("L"), elements: vec![common.clone(), distinct], .. }])?;
        Ok::<_, Failure>(author([page], options)?)
    })?;

    let overlaid = overlay([&earlier, &later], [Registration { pages: [0; 2], .. }], Overlay::Tinted(INKS))?;
    let image = Renderer::new(&overlaid, &raster(72.0)?)?.render(0, None)?.image;

    let overlap = image.get_pixel(25, 25);
    assert!(overlap[0] < 30 && overlap[1] < 30 && overlap[2] < 30, "overlapping red*blue multiplies to dark: {overlap:?}");
    let earlier_only = image.get_pixel(70, 25);
    assert!(earlier_only[0] > 200 && earlier_only[2] < 30, "earlier-only shape renders red: {earlier_only:?}");
    let later_only = image.get_pixel(70, 70);
    assert!(later_only[2] > 200 && later_only[0] < 30, "later-only shape renders blue: {later_only:?}");
    let bare = image.get_pixel(5, 95);
    assert!(bare[0] > 240 && bare[1] > 240 && bare[2] > 240, "untouched paper remains white: {bare:?}");
    Ok(())
}

#[test]
fn registered_overlay_uses_display_crop_rotation_and_the_unioned_canvas() -> Result<(), Failure> {
    let before = source_page([120.0, 100.0], b"0 0 0 rg 20 30 20 20 re f 2 15 6 15 re f", |_, page| {
        page.crop_box(pdf_writer::Rect::new(10.0, 20.0, 110.0, 80.0)).rotate(90).user_unit(2.0);
    })?;
    let after = source_page([90.0, 80.0], b"0 0 0 rg 30 30 20 20 re f 65 10 10 10 re f", |_, _| {})?;
    let map = align_regions([Rect::new(30.0, 30.0, 50.0, 50.0), Rect::new(20.0, 20.0, 60.0, 60.0)])?;
    let registration = Registration { pages: [0; 2], transforms: [Affine::IDENTITY, map], .. };
    let tinted = overlay([&before, &after], [registration], Overlay::Tinted(INKS))?;
    let image = Renderer::new(&tinted, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!(image.dimensions(), (180, 240));
    assert_eq!(image.get_pixel(80, 80).0, [0, 0, 0, 255]);
    assert_eq!(image.get_pixel(140, 130).0, [0, 0, 255, 255]);
    assert_eq!(image.get_pixel(50, 50).0, [255; 4]);
    Ok(())
}

// --- [LAYERS]

#[test]
fn native_overlay_keeps_source_forms_and_independent_revision_visibility() -> Result<(), Failure> {
    let [before, after] = [("Structure", [1.0, 0.0, 0.0]), ("Proposed", [0.0, 0.0, 1.0])].try_map(|(name, rgb)| {
        let inherited = Layer { view: Visibility::Hidden, print: Visibility::Hidden, ..filled_layer("Hidden".into(), [(Rect::new(50.0, 50.0, 60.0, 60.0), [0.0; 3])])? };
        let layers = vec![filled_layer(name.into(), [(Rect::new(20.0, 20.0, 35.0, 35.0), rgb)])?, inherited];
        Ok::<_, Failure>(author([simple_page(Size::new(80.0, 80.0), layers)?], base_options()?)?)
    })?;
    let revisions = ["Prior", "Revision"].map(|name| Group { name: Arc::from(name), print: Visibility::Visible, view: Visibility::Visible });
    let registration = Registration { pages: [0; 2], transforms: [Affine::IDENTITY, Affine::translate(Vec2::new(20.0, 15.0))], area: Some(Rect::new(10.0, 10.0, 85.0, 80.0)) };
    let output = overlay([&before, &after], [registration], Overlay::Layers(revisions.clone()))?;
    let groups = groups(&output)?;
    let (revision, _) = groups.iter().find(|(_, group)| group == &revisions[1]).ok_or(Location::caller())?;
    assert_eq!(groups.iter().filter(|(_, group)| group.name.as_ref() == "Hidden" && group.view == Visibility::Hidden).count(), 2);
    assert_eq!(output.page(0)?.render_dimensions(), (75.0, 70.0));
    assert!(inventory(&output, 0, &InterpreterSettings::default())?.images.is_empty());

    let resolution = raster(72.0)?;
    let image = Renderer::new(&output, &resolution)?.render(0, None)?.image;
    assert_eq!(image.get_pixel(15, 15).0, [255, 0, 0, 255]);
    assert_eq!(image.get_pixel(35, 30).0, [0, 0, 255, 255]);
    assert_eq!(image.get_pixel(45, 45).0, [255; 4]);

    let mut session = Session::new(&output)?.ok_or(Location::caller())?;
    session.show(pdf_oxide::object::ObjectRef::new(revision.0, revision.1), Visibility::Hidden)?;
    let preview = session.preview(Event::View)?;
    let changed = Renderer::new(&preview, &resolution)?.render(0, None)?.image;
    assert_eq!(changed.get_pixel(15, 15).0, [255, 0, 0, 255]);
    assert_eq!(changed.get_pixel(35, 30).0, [255; 4]);
    Ok(())
}
