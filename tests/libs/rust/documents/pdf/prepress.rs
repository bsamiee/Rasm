use core::{assert_matches, num::NonZero};
use core::panic::Location;

use kurbo::{Affine, Axis, Point, Rect, Size, Vec2};
use lopdf::{Dictionary, Object, ObjectId, Stream, dictionary, text_string};
use moxcms::RenderingIntent;
use nonempty_collections::nev;
use pdf_writer::{Pdf, Ref};
use rasm_drawing::Visibility;
use rasm_pdf::{Document, PdfError};
use rasm_pdf::authoring::author;
use rasm_pdf::conformance::{OutputIntent, claims};
use rasm_pdf::layers::groups;
use rasm_pdf::placement::{Boundary, Fit, Placement};
use rasm_pdf::prepress::{Fold, Grid, Intent, Leaf, Sheet, booklet, crop_marks, impose};
use rasm_pdf::proofs::Renderer;
use typed_floats::as_const;

use crate::errors::Failure;
use crate::fixtures::{base_options, cmyk_intent, filled_layer, raster, raw_pages, raw_pdf, simple_page};

// --- [FIXTURES] ------------------------------------------------------------------------

fn forms(structure: &lopdf::Document, page: ObjectId) -> Result<Vec<ObjectId>, lopdf::Error> {
    let resources = structure.get_dictionary(page)?.get_deref(b"Resources", structure)?.as_dict()?;
    resources.get_deref(b"XObject", structure)?.as_dict()?.iter().map(|(_, reference)| reference.as_reference()).collect()
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn fits_a_centered_grid_at_actual_size() -> Result<(), Failure> {
    let area = Rect::new(10.0, 20.0, 250.0, 100.0);
    let grid = Grid::fit(area, Size::new(70.0, 30.0), Vec2::new(8.0, 5.0))?;
    let cells = grid.cells().collect::<Vec<_>>();
    assert_eq!([grid.columns.get(), grid.rows.get()], [3, 2]);
    assert_eq!(
        cells,
        [
            Rect::new(17.0, 27.5, 87.0, 57.5),
            Rect::new(95.0, 27.5, 165.0, 57.5),
            Rect::new(173.0, 27.5, 243.0, 57.5),
            Rect::new(17.0, 62.5, 87.0, 92.5),
            Rect::new(95.0, 62.5, 165.0, 92.5),
            Rect::new(173.0, 62.5, 243.0, 92.5),
        ],
    );
    Ok(())
}

#[test]
fn actual_size_preserves_fractional_stock_at_an_offset_origin() -> Result<(), Failure> {
    let size = Size::new(12.125, 7.6);
    let grid = Grid::fit(Rect::new(12.75, 18.5, 64., 37.), size, Vec2::new(0.7, 1.3))?;
    assert_eq!((grid.columns.get(), grid.rows.get(), grid.cell), (4, 2, size));
    assert!(grid.fold(&[Fold::RightOverLeft, Fold::LeftOverRight, Fold::TopOverBottom], Axis::Vertical).is_some());
    assert!(grid.fold(&[Fold::RightOverLeft, Fold::TopOverBottom, Fold::BottomOverTop], Axis::Vertical).is_none());
    Ok(())
}

#[test]
fn pads_the_last_booklet_signature_and_resets_leaf_depth() {
    let leaves = booklet(10..20, const { NonZero::new(2).unwrap() }).collect::<Vec<_>>();
    assert_eq!(
        leaves,
        [
            Leaf { front: [Some(17), Some(10)], back: [Some(11), Some(16)], depth: 0 },
            Leaf { front: [Some(15), Some(12)], back: [Some(13), Some(14)], depth: 1 },
            Leaf { front: [None, Some(18)], back: [Some(19), None], depth: 0 },
        ],
    );
}

#[test]
fn follows_explicit_half_folds_with_a_mirrored_back_face() -> Result<(), Failure> {
    let grid = Grid::new(Size::new(400.0, 400.0).to_rect(), const { [NonZero::new(2).unwrap(), NonZero::new(4).unwrap()] }, Vec2::ZERO)?;
    let directions = [Fold::TopOverBottom, Fold::TopOverBottom, Fold::LeftOverRight];
    let [front, back] = grid.fold(&directions, Axis::Horizontal).ok_or(Location::caller())?;
    let [front, back] = [front, back].map(|face| face.map(|panel| (panel.page + 1, panel.transform.as_coeffs()[0])).collect::<Vec<_>>());
    assert_eq!(front, [(3, -1.0), (14, -1.0), (6, 1.0), (11, 1.0), (7, -1.0), (10, -1.0), (2, 1.0), (15, 1.0)]);
    assert_eq!(back, [(13, -1.0), (4, -1.0), (12, 1.0), (5, 1.0), (9, -1.0), (8, -1.0), (16, 1.0), (1, 1.0)]);
    let [_, tumble] = grid.fold(&directions, Axis::Vertical).ok_or(Location::caller())?;
    let turned = tumble.map(|panel| (panel.page + 1, panel.transform.as_coeffs()[0])).collect::<Vec<_>>();
    assert_eq!(turned, back.into_iter().rev().map(|(page, rotation)| (page, -rotation)).collect::<Vec<_>>());
    assert!(grid.fold(&[Fold::TopOverBottom, Fold::LeftOverRight], Axis::Horizontal).is_none());
    Ok(())
}

#[test]
fn honors_the_direction_of_each_fold() -> Result<(), Failure> {
    let grid = Grid::new(
        Size::new(200.0, 200.0).to_rect(),
        [const { NonZero::new(2).unwrap() }; 2],
        Vec2::ZERO,
    )?;
    let [front, back] = grid.fold(&[Fold::RightOverLeft, Fold::BottomOverTop], Axis::Horizontal).ok_or(Location::caller())?;
    assert_eq!([front, back].map(|face| face.map(|panel| panel.page + 1).collect::<Vec<_>>()), [[7, 6, 2, 3], [5, 8, 4, 1]]);
    Ok(())
}

#[test]
fn grid_keeps_blank_cells_and_clips_filled_cells_independently() -> Result<(), Failure> {
    let document = raw_pdf([b"1 0 0 rg 0 0 200 100 re f"])?;
    let size = Size::new(270.0, 80.0);
    let grid = Grid::new(size.to_rect(), [const { NonZero::new(3).unwrap() }, NonZero::<usize>::MIN], Vec2::new(15.0, 0.0))?;
    let placement = Placement { source: (&document, 0), .. };
    let sheets = grid.arrange([Some(placement), None, Some(placement), None], Fit::Cover)?;
    assert_eq!(sheets.iter().map(Vec::len).collect::<Vec<_>>(), [2, 0]);
    let output = impose(&nev![Sheet { size, placements: sheets[0].clone(), .. }, Sheet { size, .. }])?;
    let image = Renderer::new(&output, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!([5, 90, 135, 175, 265].map(|x| image.get_pixel(x, 40).0), [[255, 0, 0, 255], [255, 255, 255, 255], [255, 255, 255, 255], [255, 255, 255, 255], [255, 0, 0, 255]]);
    Ok(())
}

#[test]
fn reuses_forms_and_keeps_sources_distinct() -> Result<(), Failure> {
    let red = raw_pdf([b"1 0 0 rg 0 0 200 100 re f"])?;
    let blue = raw_pdf([b"0 0 1 rg 0 0 200 100 re f"])?;
    let repeated = red.clone();
    let first = Placement { source: (&red, 0), .. };
    let output = impose(&nev![
        Sheet {
            size: Size::new(600.0, 100.0),
            placements: vec![
                first,
                Placement { source: (&blue, 0), transform: Affine::translate((200.0, 0.0)), ..first },
                Placement { source: (&repeated, 0), transform: Affine::translate((400.0, 0.0)), ..first },
            ],
            ..
        },
        Sheet { size: Size::new(600.0, 100.0), placements: vec![first], .. }
    ])?;
    assert_eq!(output.page_count(), 2);
    let structure = output.structure()?;
    let mut pages = structure.page_iter();
    let pair = forms(structure, pages.next().ok_or(Location::caller())?)?;
    let single = forms(structure, pages.next().ok_or(Location::caller())?)?;
    let [red_form, blue_form] = pair.as_array::<2>().ok_or(Location::caller())?;
    assert_ne!(red_form, blue_form);
    assert_eq!(single, [*red_form]);
    let subtypes = pair.iter().map(|&id| structure.get_object(id)?.as_stream()?.dict.get_deref(b"Subtype", structure)?.as_name()).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(subtypes, [b"Form".as_slice(); 2]);
    let image = Renderer::new(&output, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!([100, 300, 500].map(|x| image.get_pixel(x, 50).0), [[255, 0, 0, 255], [0, 0, 255, 255], [255, 0, 0, 255]]);
    Ok(())
}

#[test]
fn clips_to_bleed_outside_crop_after_rotation_and_user_units() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [180.0, 100.0], [b"1 0 0 rg 0 0 180 100 re f"], |_, page| {
        page.rotate(90)
            .user_unit(2.0)
            .crop_box(pdf_writer::Rect::new(45.0, 20.0, 135.0, 80.0))
            .trim_box(pdf_writer::Rect::new(50.0, 25.0, 130.0, 75.0))
            .bleed_box(pdf_writer::Rect::new(35.0, 10.0, 145.0, 90.0));
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    let source = Document::new(pdf.finish(), None)?;
    let sheet = Size::new(200.0, 240.0);
    let placement = Placement { source: (&source, 0), boundary: Boundary::Bleed, .. }.centered(Boundary::Trim, sheet.to_rect(), Fit::ActualSize)?;
    assert_eq!(placement.transform * Point::new(60.0, 90.0), Point::new(100.0, 120.0));
    let output = impose(&nev![Sheet { size: sheet, placements: vec![placement], .. }])?;
    let image = Renderer::new(&output, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!(
        [(19, 50), (21, 50), (50, 9), (50, 11), (179, 50), (181, 50)].map(|(x, y)| image.get_pixel(x, y).0),
        [[255, 255, 255, 255], [255, 0, 0, 255], [255, 255, 255, 255], [255, 0, 0, 255], [255, 0, 0, 255], [255, 255, 255, 255]],
    );
    Ok(())
}

#[test]
fn preserves_source_group_color_space_and_print_visibility() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [200.0, 100.0], [b"0 0 1 0 k 0 0 200 100 re f"], |_, page| {
        page.group().transparency().isolated(true).color_space().device_cmyk();
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    let document = Document::new(pdf.finish(), None)?;
    let mut layer = filled_layer("Registration guide".into(), [(Rect::new(2.0, 2.0, 8.0, 8.0), [1.0, 0.0, 0.0])])?;
    layer.view = Visibility::Hidden;
    let size = Size::new(200.0, 100.0);
    let authored = author(nev![simple_page(size, vec![layer])?], base_options()?)?;
    let output = impose(&nev![Sheet {
        size,
        placements: vec![Placement { source: (&document, 0), .. }, Placement { source: (&authored, 0), .. }],
        ..
    }])?;
    let parsed = output.structure()?;
    let page = parsed.page_iter().next().ok_or(Location::caller())?;
    let source = forms(parsed, page)?.into_iter().next().ok_or(Location::caller())?;
    let group = parsed.get_object(source)?.as_stream()?.dict.get_deref(b"Group", parsed)?.as_dict()?;
    assert_eq!(group.get_deref(b"CS", parsed)?.as_name()?, b"DeviceCMYK");
    assert!(group.get_deref(b"I", parsed)?.as_bool()?);
    let inherited = groups(&output)?.into_iter().map(|(_, group)| (group.print, group.view)).collect::<Vec<_>>();
    assert_eq!(inherited, [(Visibility::Visible, Visibility::Hidden)]);
    Ok(())
}

#[test]
fn writes_sheet_boxes_and_registration_marks() -> Result<(), Failure> {
    let size = Size::new(200.0, 100.0);
    let trim = Rect::new(20.0, 15.0, 180.0, 70.0);
    let bleed = Rect::new(17.0, 11.0, 185.0, 75.0);
    let lines = crop_marks(trim, as_const!(PositiveFinite, 5.0), as_const!(StrictlyPositiveFinite, 10.0));
    assert_eq!((lines[0].p0, lines[0].p1), (Point::new(15.0, 15.0), Point::new(5.0, 15.0)));
    let output = impose(&nev![Sheet {
        size,
        trim: Some(trim),
        bleed: Some(bleed),
        marks: Some((as_const!(StrictlyPositiveFinite, 0.5), lines.to_vec())),
        ..
    }])?;
    assert_eq!([Boundary::Trim.on(&output, 0)?, Boundary::Bleed.on(&output, 0)?], [trim, bleed]);
    let structure = output.structure()?;
    let dictionaries = structure.get_dictionary(structure.get_pages()[&1])?;
    let process = dictionaries.get_deref(b"Resources", structure)?.as_dict()?.get_deref(b"ColorSpace", structure)?.as_dict()?;
    let channel = process.get_deref(b"Registration", structure)?.as_array()?;
    assert_eq!([channel[0].as_name()?, channel[1].as_name()?, channel[2].as_name()?], [b"Separation".as_slice(), b"All".as_slice(), b"DeviceCMYK".as_slice()]);
    Ok(())
}

#[test]
fn shares_an_intent_across_matching_profiles_and_discards_the_source_claim() -> Result<(), Failure> {
    let profile = cmyk_intent()?;
    let first = press_pages(&profile, "Source stock")?;
    let second = press_pages(&profile, "Equivalent stock")?;
    assert_eq!(claims(&first)?.count(), 1);
    let output = impose(&nev![Sheet {
        size: Size::new(400.0, 100.0),
        placements: vec![
            Placement { source: (&first, 1), .. },
            Placement { source: (&second, 0), transform: Affine::translate((200.0, 0.0)), .. },
        ],
        ..
    }])?;
    let structure = output.structure()?;
    let intents = structure.catalog()?.get_deref(b"OutputIntents", structure)?.as_array()?;
    assert_eq!(intents.len(), 1);
    let dict = structure.dereference(&intents[0])?.1.as_dict()?;
    let embedded = dict.get_deref(b"DestOutputProfile", structure)?.as_stream()?.get_plain_content()?;
    assert_eq!(embedded, profile.data.as_ref());
    assert_eq!(claims(&output)?.count(), 0);
    Ok(())
}

#[test]
fn keeps_distinct_page_intents_attached_to_the_reordered_sides() -> Result<(), Failure> {
    let stock = cmyk_intent()?;
    let coated = different_profile(&stock)?;
    let document = press_pages(&stock, "Stock")?.rewrite(|structure| {
        let second = structure.get_pages()[&2];
        let coated = intent_dictionary(structure, &coated, "Coated")?;
        structure.get_dictionary_mut(second)?.set("OutputIntents", vec![Object::Dictionary(coated)]);
        structure.version = "2.0".to_owned();
        Ok(())
    })?.0;
    let size = Size::new(200.0, 100.0);
    let output = impose(&nev![
        Sheet { size, placements: vec![Placement { source: (&document, 1), .. }], .. },
        Sheet { size, placements: vec![Placement { source: (&document, 0), .. }], .. },
        Sheet { size, .. },
    ])?;
    let structure = output.structure()?;
    assert_eq!(structure.version, "2.0");
    assert!(!structure.catalog()?.has(b"OutputIntents"));
    let mut pages = structure.page_iter();
    let colors = [coated, stock].map(|profile| {
        let sheet = structure.get_dictionary(pages.next().ok_or(Location::caller())?)?;
        let intents = sheet.get_deref(b"OutputIntents", structure)?.as_array()?;
        let embedded = structure.dereference(&intents[0])?.1.as_dict()?.get_deref(b"DestOutputProfile", structure)?.as_stream()?.get_plain_content()?;
        assert_eq!(embedded, profile.data.as_ref());
        Ok::<_, Failure>(())
    });
    colors.into_iter().collect::<Result<(), _>>()?;
    assert!(!structure.get_dictionary(pages.next().ok_or(Location::caller())?)?.has(b"OutputIntents"));
    Ok(())
}

#[test]
fn same_side_conflicts_require_an_explicit_policy() -> Result<(), Failure> {
    let stock = cmyk_intent()?;
    let coated = different_profile(&stock)?;
    let first = press_pages(&stock, "First")?;
    let second = press_pages(&coated, "Second")?;
    let unknown = raw_pdf([b"0 0 1 0 k 0 0 200 100 re f"])?;
    let sheet = |other, intent| Sheet {
        size: Size::new(400.0, 100.0),
        placements: vec![Placement { source: (&first, 0), .. }, Placement { source: (other, 0), transform: Affine::translate((200.0, 0.0)), .. }],
        intent,
        ..
    };
    assert_matches!(impose(&nev![sheet(&second, Intent::Preserve)]), Err(PdfError::OutputIntentConflict { sheet: 0 }));
    assert_matches!(impose(&nev![sheet(&unknown, Intent::Preserve)]), Err(PdfError::OutputIntentConflict { sheet: 0 }));
    let output = impose(&nev![sheet(&second, Intent::Assign(&stock))])?;
    let structure = output.structure()?;
    let selected = structure.catalog()?.get_deref(b"OutputIntents", structure)?.as_array()?;
    let profile = structure.dereference(&selected[0])?.1.as_dict()?.get_deref(b"DestOutputProfile", structure)?.as_stream()?.get_plain_content()?;
    assert_eq!(profile, stock.data.as_ref());
    assert_eq!(claims(&output)?.count(), 0);
    let omitted = impose(&nev![sheet(&second, Intent::Omit)])?;
    assert!(!omitted.structure()?.catalog()?.has(b"OutputIntents"));
    Ok(())
}

#[test]
fn retains_an_external_output_profile_reference_without_resolving_it() -> Result<(), Failure> {
    let profile_name = text_string("Custom four-color output");
    let document = raw_pdf([b"0 0 1 0 k 0 0 200 100 re f"])?.rewrite(|structure| {
        let location = dictionary! { "FS" => "URL", "F" => Object::string_literal("https://example.invalid/profile.icc") };
        let profile = structure.try_add_object(dictionary! { "ProfileName" => profile_name.clone(), "URLs" => vec![Object::Dictionary(location)] })?;
        let native = dictionary! { "S" => "GTS_PDFX", "OutputConditionIdentifier" => text_string("Custom"), "DestOutputProfileRef" => profile };
        structure.catalog_mut()?.set("OutputIntents", vec![Object::Dictionary(native)]);
        structure.version = "2.0".to_owned();
        Ok(())
    })?.0;
    let output = impose(&nev![Sheet { size: Size::new(200.0, 100.0), placements: vec![Placement { source: (&document, 0), .. }], .. }])?;
    let structure = output.structure()?;
    let intents = structure.catalog()?.get_deref(b"OutputIntents", structure)?.as_array()?;
    let profile = structure.dereference(&intents[0])?.1.as_dict()?.get_deref(b"DestOutputProfileRef", structure)?.as_dict()?;
    assert_eq!(profile.get(b"ProfileName")?, &profile_name);
    assert_eq!(claims(&output)?.count(), 0);
    Ok(())
}

// --- [FIXTURES] -------------------------------------------------------------------------

fn different_profile(reference: &OutputIntent) -> Result<OutputIntent, Failure> {
    let mut profile = reference.profile.as_ref().clone();
    profile.rendering_intent = RenderingIntent::Perceptual;
    Ok(OutputIntent::new(profile.encode()?.into())?)
}

fn press_pages(profile: &OutputIntent, name: &str) -> Result<Document, Failure> {
    let content = b"0 0 1 0 k 0 0 200 100 re f".as_slice();
    let printed = raw_pdf([content; 2])?.rewrite(|structure| {
        let intent = intent_dictionary(structure, profile, name)?;
        let info = structure.try_add_object(dictionary! { "GTS_PDFXVersion" => text_string("PDF/X-3:2002") })?;
        structure.catalog_mut()?.set("OutputIntents", vec![Object::Dictionary(intent)]);
        structure.trailer.set("Info", info);
        Ok(())
    })?;
    Ok(printed.0)
}

fn intent_dictionary(structure: &mut lopdf::Document, profile: &OutputIntent, name: &str) -> Result<Dictionary, lopdf::Error> {
    let mut encoded = Stream::new(dictionary! { "N" => 4 }, profile.data.to_vec());
    encoded.compress()?;
    let id = structure.try_add_object(encoded)?;
    Ok(dictionary! {
        "Type" => "OutputIntent",
        "S" => "GTS_PDFX",
        "OutputConditionIdentifier" => text_string("Custom"),
        "OutputCondition" => text_string(name),
        "Info" => text_string(name),
        "DestOutputProfile" => id,
    })
}
