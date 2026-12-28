use core::assert_matches;
use core::panic::Location;

use kurbo::{Affine, Rect, Size};
use lopdf::{Object, dictionary};
use pdf_oxide::PdfDocument;
use pdf_writer::{Pdf, Ref};
use rasm_drawing::Visibility;
use rasm_pdf::authoring::author;
use rasm_pdf::editing::content::{Addition, Stacking, compose};
use rasm_pdf::extraction::extract;
use rasm_pdf::layers::{Group, groups, set};
use rasm_pdf::placement::Placement;
use rasm_pdf::proofs::Renderer;
use rasm_pdf::{Document, PdfError};

use crate::errors::Failure;
use crate::fixtures::{base_options, filled_layer, raster, raw_pages, raw_pdf, simple_page};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn composites_around_the_original_content_without_inheriting_its_graphics_state() -> Result<(), Failure> {
    let original = raw_pdf([b"1 0 0 1 25 0 cm 0 0 1 rg 0 0 70 100 re f BT /F1 14 Tf 0 40 Td (Original) Tj ET % original"])?;
    let red = raw_pdf([b"1 0 0 rg 0 0 200 100 re f"])?;
    let source = Placement { source: (&red, 0), .. };
    let output = compose(
        &original,
        [
            (0, Addition { stacking: Stacking::Background, artwork: source, .. }),
            (0, Addition { artwork: Placement { clip: Some(Rect::new(75.0, 0.0, 90.0, 100.0)), ..source }, .. }),
        ],
    )?;

    assert!(output.bytes().starts_with(original.bytes()));
    assert_eq!(extract(&output, [0], PdfDocument::extract_text)?[0].trim(), "Original");
    let before = original.structure()?;
    let after = output.structure()?;
    let page = after.page_iter().next().ok_or(Location::caller())?;
    let streams = before.get_page_contents(page);
    assert!(streams.iter().all(|stream| after.get_page_contents(page).contains(stream) && before.objects.get(stream) == after.objects.get(stream)));
    let xobjects = after.get_dictionary(page)?.get_deref(b"Resources", after)?.as_dict()?.get_deref(b"XObject", after)?.as_dict()?;
    assert_eq!(xobjects.len(), 1);
    let image = Renderer::new(&output, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!([10, 60, 80, 93, 98].map(|x| image.get_pixel(x, 10).0), [[255, 0, 0, 255], [0, 0, 255, 255], [255, 0, 0, 255], [0, 0, 255, 255], [255, 0, 0, 255]]);
    Ok(())
}

#[test]
fn preserves_the_order_and_objects_of_an_indirect_content_array() -> Result<(), Failure> {
    let original = raw_pdf([b"1 0 0 1 25 0 cm 0 0 1 rg"])?;
    let (original, [array, first, second]) = original.rewrite(|structure| {
        let page = structure.page_iter().next().ok_or(lopdf::Error::ObjectIdMismatch)?;
        let first = structure.get_dictionary(page)?.get(b"Contents")?.as_reference()?;
        let second = structure.try_add_object(lopdf::Stream::new(lopdf::Dictionary::new(), b"0 0 70 100 re f 0 0 70 100 re % pending path".to_vec()))?;
        let array = structure.try_add_object(Object::Array(vec![first.into(), Object::Null, second.into()]))?;
        structure.get_dictionary_mut(page)?.set(b"Contents", array);
        Ok([array, first, second])
    })?;
    let red = raw_pdf([b"1 0 0 rg 0 0 200 100 re f"])?;
    let artwork = Placement { source: (&red, 0), clip: Some(Rect::new(75.0, 0.0, 90.0, 100.0)), .. };
    let output = compose(&original, [(0, Addition { artwork, .. })])?;
    let before = original.structure()?;
    let after = output.structure()?;
    let page = after.page_iter().next().ok_or(Location::caller())?;
    assert!(output.bytes().starts_with(original.bytes()));
    assert_eq!([array, first, second].try_map(|id| after.get_object(id))?, [array, first, second].try_map(|id| before.get_object(id))?);
    assert_matches!(after.get_page_contents(page).as_slice(), [_, painted_first, painted_second, _] if (*painted_first, *painted_second) == (first, second));
    let image = Renderer::new(&output, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!([10, 40, 80, 93, 100].map(|x| image.get_pixel(x, 10).0), [[255, 255, 255, 255], [0, 0, 255, 255], [255, 0, 0, 255], [0, 0, 255, 255], [255, 255, 255, 255]]);
    Ok(())
}

#[test]
fn places_in_physical_display_space_without_changing_sibling_resources() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [200.0, 100.0], [b"", b"BT /F1 12 Tf 0 40 Td (Sibling) Tj ET"], |index, page| {
        (index == 0).then(|| {
            page.rotate(90).crop_box(pdf_writer::Rect::new(20.0, 10.0, 160.0, 90.0)).user_unit(2.0);
        });
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    let original = Document::new(pdf.finish(), None)?;
    let source = raw_pdf([b"0 1 0 rg 0 0 200 100 re f"])?;
    let artwork = Placement { source: (&source, 0), transform: Affine::scale(0.25).then_translate((33.0, 41.0).into()), .. };
    let output = compose(&original, [(0, Addition { artwork, .. })])?;
    let images = Renderer::new(&output, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!(images.dimensions(), (160, 280));
    assert_eq!([(32, 50), (35, 50), (82, 50), (84, 50), (50, 66)].map(|(x, y)| images.get_pixel(x, y).0), [[255, 255, 255, 255], [0, 255, 0, 255], [0, 255, 0, 255], [255, 255, 255, 255], [255, 255, 255, 255]]);
    let before = original.structure()?;
    let after = output.structure()?;
    let sibling = after.page_iter().nth(1).ok_or(Location::caller())?;
    assert_eq!(before.objects.get(&sibling), after.objects.get(&sibling));
    assert_eq!(extract(&output, [1], PdfDocument::extract_text)?[0].trim(), "Sibling");
    Ok(())
}

#[test]
fn retains_imported_hidden_groups_and_can_bind_the_placement_to_a_target_group() -> Result<(), Failure> {
    let mut hidden = filled_layer("Inspection".into(), [(Rect::new(0.0, 0.0, 200.0, 100.0), [1.0, 0.0, 0.0])])?;
    hidden.view = Visibility::Hidden;
    let source = author([simple_page(Size::new(200.0, 100.0), vec![hidden])?], base_options()?)?;
    let target_layer = filled_layer("Proofs".into(), [(Rect::new(100.0, 0.0, 200.0, 100.0), [0.0, 0.0, 1.0])])?;
    let target = author([simple_page(Size::new(200.0, 100.0), vec![target_layer])?], base_options()?)?;
    let target_groups = groups(&target)?;
    let (target_group, original) = target_groups.first().ok_or(Location::caller())?;
    let green = raw_pdf([b"0 1 0 rg 0 0 200 100 re f"])?;
    let output = compose(
        &target,
        [
            (0, Addition { artwork: Placement { source: (&green, 0), clip: Some(Rect::new(50.0, 0.0, 100.0, 100.0)), .. }, group: Some(*target_group), .. }),
            (0, Addition { artwork: Placement { source: (&source, 0), .. }, .. }),
        ],
    )?;
    let all = groups(&output)?;
    assert_eq!(all.first(), target_groups.first());
    assert_eq!(all.get(1).map(|(_, group)| (group.name.as_ref(), group.view, group.print)), Some(("Inspection", Visibility::Hidden, Visibility::Visible)));
    let image = Renderer::new(&output, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!([25, 75, 150].map(|x| image.get_pixel(x, 50).0), [[255, 255, 255, 255], [0, 255, 0, 255], [0, 0, 255, 255]]);
    let changed = set(&output, "review", [(*target_group, Group { view: Visibility::Hidden, ..original.clone() })])?;
    let concealed = Renderer::new(&changed, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!([25, 75, 150].map(|x| concealed.get_pixel(x, 50).0), [[255, 255, 255, 255]; 3]);
    Ok(())
}

#[test]
fn empty_batches_are_noops_and_missing_groups_refuse_the_whole_batch() -> Result<(), Failure> {
    let document = raw_pdf([b""])?;
    let source = raw_pdf([b"0 1 0 rg 0 0 200 100 re f"])?;
    assert_eq!(compose(&document, [])?.bytes(), document.bytes());
    let first = Addition { artwork: Placement { source: (&source, 0), .. }, .. };
    let invalid = Addition { group: Some((65536, 0)), ..first };
    assert_matches!(compose(&document, [(0, first), (0, invalid)]), Err(PdfError::Group((65536, 0))));
    Ok(())
}

#[test]
fn resource_names_are_allocated_without_shadowing_existing_form_names() -> Result<(), Failure> {
    let original = raw_pdf([b""])?;
    let (original, (name, form)) = original.rewrite(|structure| {
        let page = structure.page_iter().next().ok_or(lopdf::Error::ObjectIdMismatch)?;
        let mut stream = lopdf::Stream::new(dictionary! { "Type" => "XObject", "Subtype" => "Form", "BBox" => vec![0.into(), 0.into(), 200.into(), 100.into()] }, b"0 0 1 rg 0 0 200 100 re f".to_vec());
        stream.dict.set(b"Resources", lopdf::Dictionary::new());
        let form = structure.try_add_object(stream)?;
        let name = format!("R{}g0", structure.max_id + 1);
        structure.change_page_content(page, format!("/{name} Do").into_bytes())?;
        let root = structure.get_dictionary_mut(page)?;
        root.set(b"Resources", dictionary! { "XObject" => dictionary! { name.as_bytes() => form } });
        Ok((name, form))
    })?;
    let artwork = Placement { source: (&original, 0), transform: Affine::scale(0.25), .. };
    let output = compose(&original, [(0, Addition { artwork, .. })])?;
    let graph = output.structure()?;
    let page = graph.page_iter().next().ok_or(Location::caller())?;
    let resources = graph.get_dictionary(page)?.get_deref(b"Resources", graph)?.as_dict()?;
    let forms = resources.get_deref(b"XObject", graph)?.as_dict()?;
    assert_eq!(forms.get(name.as_bytes()).and_then(Object::as_reference)?, form);
    assert_eq!(forms.len(), 2);
    Ok(())
}
