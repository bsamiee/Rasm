use core::num::NonZero;
use core::panic::Location;

use hayro_interpret::{InterpreterSettings, RenderContent};
use kurbo::{Point, Rect};
use lopdf::{Object, dictionary, text_string};
use rasm_drawing::Visibility;
use rasm_pdf::Document;
use rasm_pdf::layers::Session;
use rasm_pdf::prepress::preview::{Inks, Preview};
use rasm_pdf::proofs::Raster;

use crate::errors::Failure;
use crate::fixtures::{raster, raw_pdf};

// --- [FIXTURES] -------------------------------------------------------------------------

fn variants() -> Result<Document, Failure> {
    let input = raw_pdf([b"/OC /Artwork BDC 1 0 0 0 k 10 10 70 80 re f EMC /OC /Finish BDC /Varnish cs 1 scn 110 10 70 80 re f EMC"])?;
    Ok(input.rewrite(|graph| {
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
        graph.get_dictionary_mut(page)?.set(b"Resources", dictionary! {
            "Properties" => dictionary! { "Artwork" => artwork, "Finish" => finish },
            "ColorSpace" => dictionary! { "Varnish" => spot },
        });
        Ok(())
    })?.0)
}

// --- [TESTS] ----------------------------------------------------------------------------

#[test]
fn press_projection_pairs_alternate_proof_with_native_plate_display_and_sampling() -> Result<(), Failure> {
    let document = variants()?;
    let mut session = Session::new(&document)?.ok_or(Location::caller())?;
    let finish = session.inventory.groups.get(1).ok_or(Location::caller())?.id;
    session.select(1)?;
    assert_eq!(session.visibility(finish), Some(Visibility::Hidden));
    let press = Preview::from_session(&session)?;
    let options = Raster { interpreter: Some(InterpreterSettings { render_content: RenderContent::ANNOTATIONS, ..InterpreterSettings::default() }), ..raster(72.0)? };
    let cropped = press.renderer(&options)?.render(0, Some(Rect::new(100., 10., 160., 70.)))?;
    assert_eq!(cropped.pixels_to_page * Point::new(30.5, 30.5), Point::new(130.5, 40.5));
    assert_eq!(cropped.image.get_pixel(30, 30).0, [0, 0, 0, 255]);

    let dpi = NonZero::new(72).ok_or(Location::caller())?;
    let page = press.plates([0], dpi)?.next().ok_or(Location::caller())??;
    let chosen = Inks::new(&page, Some(&["Varnish", "Absent"]));
    let measured = |point| chosen.samples(point).map(Iterator::collect::<Vec<_>>);
    assert_eq!(measured(Point::new(130.5, 40.5)), Some(vec![("Varnish", 255)]));
    assert_eq!(measured(Point::new(30.5, 40.5)), Some(vec![("Varnish", 0)]));
    assert!(measured(Point::new(200., 0.)).is_none());
    assert_eq!(chosen.plates().map(|plate| plate.ink_name.as_str()).collect::<Vec<_>>(), vec!["Varnish"]);
    assert!(chosen.image("Cyan")?.is_none());
    let image = chosen.image("Varnish")?.ok_or(Location::caller())?;
    assert_eq!([30, 130].map(|x| image.get_pixel(x, 40).0), [[255], [0]]);
    assert_eq!(session.visibility(finish), Some(Visibility::Hidden));
    Ok(())
}

#[test]
fn a_targeted_native_plate_keeps_missing_ink_blank_and_an_empty_selection_empty() -> Result<(), Failure> {
    let document = raw_pdf([b"1 0 0 0 k 0 0 200 100 re f"])?;
    let press = Preview::new(&document)?;
    let dpi = NonZero::new(72).ok_or(Location::caller())?;
    let at = Point::new(10.5, 10.5);
    let absent = press.plate(0, "Unused", dpi)?;
    let inks = Inks::new(&absent, None);
    assert_eq!(inks.samples(at).ok_or(Location::caller())?.collect::<Vec<_>>(), vec![("Unused", 0)]);
    assert!(inks.image("Unused")?.ok_or(Location::caller())?.into_raw().into_iter().all(|sample| sample == u8::MAX));

    let cyan = press.plate(0, "Cyan", dpi)?;
    assert_eq!(Inks::new(&cyan, None).samples(at).ok_or(Location::caller())?.collect::<Vec<_>>(), vec![("Cyan", 255)]);
    let none = Inks::new(&cyan, Some(&[]));
    assert_eq!(none.samples(at).ok_or(Location::caller())?.count(), 0);
    assert!(none.image("Cyan")?.is_none());
    Ok(())
}
