use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use hayro_interpret::{InterpreterSettings, RenderContent};
use kurbo::{Point, Rect};
use lopdf::{Object, Stream, dictionary, text_string};
use pdf_oxide::signatures::{DocMdpPermission, DocumentSignatureVerdict, SignOptions, SignTarget, verify_all_signatures};
use pdf_writer::types::{AnnotationFlags, AnnotationType};
use pdf_writer::{Finish as _, Name, Pdf, Ref};
use rasm_drawing::Visibility;
use rasm_pdf::editing::annotations;
use rasm_pdf::editing::signing::{Level, sign};
use rasm_pdf::layers::Session;
use rasm_pdf::prepress::preview::{Inks, Preview};
use rasm_pdf::prepress::separations::Output;
use rasm_pdf::proofs::Raster;
use rasm_pdf::{Document, PdfError};
use uom::si::area::square_inch;

use crate::errors::Failure;
use crate::fixtures::{raster, raw_pages, raw_pdf, self_signed_credentials};

// --- [FIXTURES] ------------------------------------------------------------------------

fn variants() -> Result<Document, Failure> {
    let input = raw_pdf([b"/OC /Artwork BDC 1 0 0 0 k 10 10 70 80 re f EMC /OC /Finish BDC /Varnish cs 1 scn 110 10 70 80 re f EMC"])?;
    Ok(input
        .rewrite(|graph| {
            let artwork = graph.try_add_object(dictionary! { "Type" => "OCG", "Name" => text_string("Artwork") })?;
            let finish = graph.try_add_object(dictionary! {
                "Type" => "OCG",
                "Name" => text_string("Finish"),
                "Usage" => dictionary! { "View" => dictionary! { "ViewState" => "OFF" }, "Print" => dictionary! { "PrintState" => "ON" } },
            })?;
            let usage = ["View", "Print"].map(|event| Object::from(dictionary! { "Event" => event, "Category" => vec![Object::from(event)], "OCGs" => vec![Object::from(finish)] }));
            let default = dictionary! { "BaseState" => "ON", "OFF" => vec![Object::from(finish)] };
            let alternate = dictionary! { "Name" => text_string("Finish proof"), "BaseState" => "ON", "OFF" => vec![Object::from(artwork)], "AS" => usage.to_vec() };
            graph.catalog_mut()?.set(b"OCProperties", dictionary! { "OCGs" => vec![Object::from(artwork), Object::from(finish)], "D" => default, "Configs" => vec![Object::from(alternate)] });
            let function = dictionary! { "FunctionType" => 2, "Domain" => vec![Object::from(0), Object::from(1)], "C0" => vec![Object::from(1)], "C1" => vec![Object::from(0)], "N" => 1 };
            let spot = vec![Object::from("Separation"), Object::from("Varnish"), Object::from("DeviceGray"), Object::from(function)];
            let page = graph.get_pages().into_values().next().ok_or(lopdf::Error::ObjectIdMismatch)?;
            let stamp = graph.try_add_object(Stream::new(
                dictionary! {
                    "BBox" => [0, 0, 10, 10].map(Object::from).to_vec(),
                    "Resources" => dictionary! { "ColorSpace" => dictionary! { "Varnish" => spot.clone() } },
                },
                b"/Varnish cs 1 scn 0 0 10 10 re f".to_vec(),
            ))?;
            let marks = [(artwork, 20), (finish, 60)].map(|(group, bottom)| {
                Object::from(dictionary! {
                    "Subtype" => "Stamp", "OC" => group, "F" => AnnotationFlags::PRINT.bits(),
                    "Rect" => [90, bottom, 100, bottom + 10].map(Object::from).to_vec(), "AP" => dictionary! { "N" => stamp },
                })
            });
            graph.get_dictionary_mut(page)?.set(b"Annots", marks.to_vec());
            graph.get_dictionary_mut(page)?.set(b"Resources", dictionary! {
                "Properties" => dictionary! { "Artwork" => artwork, "Finish" => finish },
                "ColorSpace" => dictionary! { "Varnish" => spot },
            });
            Ok(())
        })?
        .0)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn press_projection_pairs_alternate_proof_with_native_plate_display_and_sampling() -> Result<(), Failure> {
    let document = variants()?;
    let mut session = Session::new(&document)?.ok_or(Location::caller())?;
    let finish = session.inventory.groups.get(1).ok_or(Location::caller())?.id;
    session.select(1)?;
    assert_eq!(session.visibility(finish), Some(Visibility::Hidden));
    let press = Preview::from_session(&session)?;
    let options = Raster { interpreter: Some(InterpreterSettings { render_content: RenderContent::ANNOTATIONS, ..InterpreterSettings::default() }), ..raster(72.0)? };
    let cropped = press.renderer(&options)?.render(0, Some(Rect::new(100.0, 10.0, 160.0, 70.0)))?;
    assert_eq!(cropped.pixels_to_page * Point::new(30.5, 30.5), Point::new(130.5, 40.5));
    assert_eq!(cropped.image.get_pixel(30, 30).0, [0, 0, 0, 255]);

    let page = Output::All.page(press.as_ref(), 0, const { NonZero::new(72).unwrap() })?;
    let chosen = Inks::new(&page, Some(&["Varnish", "Absent"]));
    let measured = |point| chosen.samples(point).map(Iterator::collect::<Vec<_>>);
    assert_eq!(measured(Point::new(130.5, 40.5)), Some(vec![("Varnish", 255)]));
    assert_eq!(measured(Point::new(30.5, 40.5)), Some(vec![("Varnish", 0)]));
    let marks = press.renderer(&options)?.render(0, Some(Rect::new(90.0, 30.0, 100.0, 80.0)))?;
    assert_eq!([5, 45].map(|row| marks.image.get_pixel(5, row).0), [[0, 0, 0, 255], [255; 4]]);
    assert_eq!([35.5, 75.5].map(|y| measured(Point::new(95.5, y))), [Some(vec![("Varnish", 255)]), Some(vec![("Varnish", 0)])]);
    assert!(measured(Point::new(200.0, 0.0)).is_none());
    assert_eq!(chosen.plates().map(|plate| plate.ink_name.as_str()).collect::<Vec<_>>(), vec!["Varnish"]);
    assert!(chosen.image("Cyan")?.is_none());
    let image = chosen.image("Varnish")?.ok_or(Location::caller())?;
    assert_eq!([30, 130].map(|x| image.get_pixel(x, 40).0), [[255], [0]]);
    assert_eq!(session.visibility(finish), Some(Visibility::Hidden));
    Ok(())
}

#[test]
fn certified_sheet_prints_the_selected_normal_appearance_at_its_physical_position() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [on, off, ink] = core::array::from_fn(|_| ids.bump());
    let bounds = pdf_writer::Rect::new(0.0, 0.0, 4.0, 2.0);
    pdf.form_xobject(off, b"").bbox(bounds).resources();
    pdf.form_xobject(on, b"/Ink cs 1 scn 0 0 2 2 re f").bbox(bounds).matrix([0.0, 1.0, -1.0, 0.0, 2.0, 0.0]).resources().color_spaces().pair(Name(b"Ink"), ink);
    let mut color = pdf.color_space(ink).separation(Name(b"Foil"));
    color.alternate_color_space().device_gray();
    color.tint_exponential().domain([0.0, 1.0]).c0([1.0]).c1([0.0]).n(1.0);
    color.finish();
    let marks = [
        (10.0, AnnotationFlags::PRINT | AnnotationFlags::NO_VIEW | AnnotationFlags::NO_ROTATE),
        (30.0, AnnotationFlags::PRINT),
        (50.0, AnnotationFlags::PRINT | AnnotationFlags::HIDDEN),
        (70.0, AnnotationFlags::empty()),
    ]
    .map(|(x, flags)| {
        let id = ids.bump();
        let mut mark = pdf.annotation(id);
        mark.subtype(AnnotationType::Square).flags(flags).rect(pdf_writer::Rect::new(x, 20.0, x + 10.0, 25.0)).appearance_state(Name(b"Marked"));
        mark.appearance().normal().streams().pair(Name(b"Off"), off).pair(Name(b"Marked"), on);
        id
    });
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [100.0, 50.0], [b""], |_, page| {
        page.annotations(marks).rotate(90).pair(Name(b"UserUnit"), 2.0);
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    let target = Level::Target(SignTarget::new().certified(DocMdpPermission::NoChanges));
    let document = sign(&Document::new(pdf.finish(), None)?, &self_signed_credentials()?, SignOptions::default(), &target)?;
    let preview = Preview::new(&document)?;
    let dpi = const { NonZero::new(72).unwrap() };
    let proof = preview.renderer(&raster(72.0)?)?.render(0, None)?;
    let plates = Output::All.page(preview.as_ref(), 0, dpi)?;
    let foil = Output::Ink("Foil").page(preview.as_ref(), 0, dpi)?;
    let cells = [(60, 27), (60, 22), (42, 30), (42, 70), (42, 110), (42, 150)];
    let black = [0, 0, 0, 255];
    assert_eq!(cells.map(|(x, y)| proof.image.get_pixel(x, y).0), [black, [255; 4], [255; 4], black, [255; 4], [255; 4]]);
    [&plates, &foil].into_iter().try_for_each(|page| {
        let inks = Inks::new(page, Some(&["Foil"]));
        let tint = cells.map(|(x, y)| inks.samples(Point::new(f64::from(x) + 0.5, f64::from(y) + 0.5))?.next().map(|(_, tint)| tint));
        assert_eq!(tint, [Some(255), Some(0), Some(0), Some(255), Some(0), Some(0)]);
        let area = page.ink_areas(page.size.to_rect()).find(|(name, _)| *name == "Foil").ok_or(Location::caller())?.1;
        assert_abs_diff_eq!(area.get::<square_inch>() * 72.0_f64.powi(2), 200.0, epsilon = 1.0e-9);
        Ok::<_, Failure>(())
    })?;
    assert_matches!(annotations::flatten(&document, [0], |_| true), Err(PdfError::Signed(_)));
    assert_eq!(verify_all_signatures(&document.engine()?)?, DocumentSignatureVerdict::Intact);
    Ok(())
}

#[test]
fn a_targeted_native_plate_keeps_missing_ink_blank_and_an_empty_selection_empty() -> Result<(), Failure> {
    let document = raw_pdf([b"1 0 0 0 k 0 0 200 100 re f"])?;
    let press = Preview::new(&document)?;
    let dpi = const { NonZero::new(72).unwrap() };
    let at = Point::new(10.5, 10.5);
    let absent = Output::Ink("Unused").page(press.as_ref(), 0, dpi)?;
    let inks = Inks::new(&absent, None);
    assert_eq!(inks.samples(at).ok_or(Location::caller())?.collect::<Vec<_>>(), vec![("Unused", 0)]);
    assert!(inks.image("Unused")?.ok_or(Location::caller())?.into_raw().into_iter().all(|sample| sample == u8::MAX));

    let cyan = Output::Ink("Cyan").page(press.as_ref(), 0, dpi)?;
    assert_eq!(Inks::new(&cyan, None).samples(at).ok_or(Location::caller())?.collect::<Vec<_>>(), vec![("Cyan", 255)]);
    let none = Inks::new(&cyan, Some(&[]));
    assert_eq!(none.samples(at).ok_or(Location::caller())?.count(), 0);
    assert_eq!((none.coverage().len(), none.over_limit(1.0).count()), (0, 0));
    assert!(none.image("Cyan")?.is_none());
    Ok(())
}
