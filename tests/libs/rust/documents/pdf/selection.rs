use core::panic::Location;

use approx::assert_relative_eq;
use kurbo::{Line, Point, Rect};
use lopdf::{Object, Stream, dictionary, text_string};
use nonempty_collections::nev;
use pdf_oxide::object::ObjectRef;
use rasm_drawing::{PositiveLength, Visibility};
use rasm_pdf::accessibility::{Change, Child, tree};
use rasm_pdf::attachments::{self, Embedding};
use rasm_pdf::editing::assembly::{Part, assemble, split};
use rasm_pdf::extraction::geometry::{Snap, SnapTarget};
use rasm_pdf::extraction::paths;
use rasm_pdf::layers::{Event, Session};
use rasm_pdf::measurement::rectilinear::{Calibration, calibrate, locate, measures};
use rasm_pdf::proofs::Renderer;
use rasm_pdf::{Document, Scope};
use typed_floats::tf64::PositiveFinite;
use uom::si::f64::Length;
use uom::si::length::{Units, meter};

use crate::errors::Failure;
use crate::fixtures::{TOLERANCE, raster, raw_pdf};

// --- [FIXTURES] ------------------------------------------------------------------------

fn drawing(identifier: &str, rise: u8, calibration: Calibration<'_>) -> Result<Document, Failure> {
    let document = raw_pdf([b"/P << /MCID 0 >> BDC BT /F1 10 Tf 30 75 Td (Section) Tj ET EMC /OC /Profile BDC q 1 0 0 1 30 20 cm /Detail Do Q EMC"])?;
    let (drawing, form) = document.rewrite(|pdf| {
        let page = pdf.page_iter().next().ok_or(lopdf::Error::PageNumberNotFound(1))?;
        let layer = pdf.try_add_object(dictionary! { "Type" => "OCG", "Name" => text_string("Profile") })?;
        pdf.catalog_mut()?.set(b"OCProperties", dictionary! {
            "OCGs" => vec![Object::Reference(layer)], "D" => dictionary! { "BaseState" => "ON", "Order" => vec![Object::Reference(layer)] },
        });
        let form = pdf.try_add_object(Stream::new(
            dictionary! {
                "Type" => "XObject", "Subtype" => "Form", "BBox" => [-1, -1, 61, 51].map(Object::from).to_vec(),
                "Resources" => dictionary! {}, "StructParents" => 1,
            },
            format!("/Figure << /MCID 0 >> BDC 2 w 0 0 m 60 0 l 60 {rise} l S EMC").into_bytes(),
        ))?;
        let sheet = pdf.get_dictionary_mut(page)?;
        sheet.set(b"UserUnit", 2);
        sheet.set(b"StructParents", 0);
        let parent = sheet.get(b"Parent")?.as_reference()?;
        let inherited = pdf.get_dictionary_mut(parent)?;
        inherited.set(b"Rotate", 90);
        inherited.set(b"CropBox", [20, 10, 180, 90].map(Object::from).to_vec());
        let resources = inherited.get_mut(b"Resources")?.as_dict_mut()?;
        resources.set(b"XObject", dictionary! { "Detail" => form });
        resources.set(b"Properties", dictionary! { "Profile" => layer });

        let root = pdf.try_new_object_id()?;
        let publication = pdf.try_new_object_id()?;
        let kind = pdf.try_add_object(Object::from("MCR"))?;
        let title = pdf.try_add_object(dictionary! { "Type" => "StructElem", "S" => "P", "P" => publication, "Pg" => page, "K" => 0, "ID" => text_string("section") })?;
        let figure = pdf.try_add_object(dictionary! {
            "Type" => "StructElem", "S" => "Figure", "P" => publication, "Pg" => page, "ID" => text_string(identifier),
            "K" => dictionary! { "Type" => kind, "MCID" => 0, "Stm" => form },
        })?;
        let children = [title, figure].map(Object::Reference);
        pdf.set_object(publication, dictionary! { "Type" => "StructElem", "S" => "Document", "P" => root, "K" => children.to_vec() });
        let [text_owner, form_owner] = children.map(|element| Object::Array(vec![element]));
        pdf.set_object(root, dictionary! {
            "Type" => "StructTreeRoot", "K" => publication, "ParentTreeNextKey" => 2,
            "IDTree" => dictionary! { "Names" => vec![text_string("section"), Object::Reference(title), text_string(identifier), Object::Reference(figure)] },
            "ParentTree" => dictionary! { "Nums" => vec![Object::Integer(0), text_owner, Object::Integer(1), form_owner] },
        });
        pdf.catalog_mut()?.set(b"StructTreeRoot", root);
        Ok(form)
    })?;
    let source = calibrate(&drawing, [(0, calibration)])?;
    Ok(attachments::add(&source, [Embedding {
        filename: "section.pdf",
        bytes: source.bytes().to_vec(),
        names: &["Section"],
        media_type: Some(b"application/pdf"),
        relationship: Some(b"Source"),
        associated_with: &[Scope::Page(0), Scope::Object(form)],
        ..
    }])?)
}

fn survey(along: f64, across: f64) -> Result<Calibration<'static>, Failure> {
    let distance = |value| PositiveLength::try_new(Length::new::<meter>(value));
    Ok(Calibration {
        area: Rect::new(10.0, 10.0, 140.0, 150.0),
        reference: Line::new((20.0, 20.0), (20.0, 100.0)),
        distance: distance(along)?,
        transverse: Some((Line::new((20.0, 20.0), (100.0, 20.0)), distance(across)?)),
        unit: Units::meter,
        ..
    })
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn repeated_sections_preserve_tag_owners_source_drawings_and_calibrated_layer_previews() -> Result<(), Failure> {
    let packet = assemble(nev![
        Part { document: drawing("section_A", 40, survey(10.0, 20.0)?)?, pages: Some(nev![0, 0]) },
        Part { document: drawing("section_2", 16, survey(20.0, 40.0)?)?, pages: None },
    ], "Survey")?;
    let structure = packet.structure()?;
    let sheets = structure.page_iter().collect::<Vec<_>>();
    let &[front, repeated, back] = sheets.as_array::<3>().ok_or(Location::caller())?;
    let [section, duplicate, detail] = [front, repeated, back].try_map(|page| {
        structure.get_dictionary(page)?.get_deref(b"Resources", structure)?.as_dict()?.get_deref(b"XObject", structure)?.as_dict()?.get(b"Detail")?.as_reference()
    })?;
    assert_eq!(section, duplicate);
    assert_ne!(section, detail);

    let tags = tree(&packet)?.ok_or(Location::caller())?;
    let content = tags.reading_order().filter_map(|(parent, &child)| match child {
        marked @ Child::Marked { .. } => Some((parent?, marked)),
        Child::Element(_) | Child::Inline(_) | Child::Object { .. } => None,
    }).collect::<Vec<_>>();
    let &[(title, heading), (figure, linework), (caption, label), (profile, outline)] = content.as_array::<4>().ok_or(Location::caller())?;
    assert_eq!(tags.get(profile).ok_or(Location::caller())?.properties.get(b"ID")?.as_str()?, b"section_2");
    let marked = |page, stream| Child::Marked { page: Some(page), stream, stream_owner: None, mcid: 0 };
    assert_eq!([heading, linework, label, outline], [marked(front, None), marked(front, Some(section)), marked(back, None), marked(back, Some(detail))]);
    let edited = tags.revise([
        Change::Transfer { from: (figure, 0), to: (title, 1) },
        Change::Transfer { from: (caption, 0), to: (profile, 0) },
    ])?;
    let revised = tree(&edited)?.ok_or(Location::caller())?;
    assert_eq!(revised.get(title).ok_or(Location::caller())?.children, [heading, linework]);
    assert_eq!(revised.get(profile).ok_or(Location::caller())?.children, [label, outline]);

    let edited = calibrate(&edited, [(1, survey(30.0, 40.0)?)])?;
    let parts = split(&edited, [nev![2, 1, 0]], "Survey")?;
    let [document] = parts.as_array::<1>().ok_or(Location::caller())?;
    let pages = paths(document, [0, 1, 2], None, TOLERANCE)?;
    let [last, copy, first] = pages.as_array::<3>().ok_or(Location::caller())?;
    let tolerance = PositiveFinite::new(2.0)?;
    let distances = [(last, 52.0), (copy, 100.0), (first, 100.0)].try_map(|(page, end)| {
        let index = page.snap_index()?;
        let [start, finish] = [Point::new(21.0, 19.0), Point::new(end - 1.0, 141.0)].try_map(|cursor| {
            index.nearest(cursor, tolerance, SnapTarget::Vertex).map(Snap::point).ok_or(Location::caller())
        })?;
        let viewports = measures(document, page.index)?;
        let viewport = locate(&viewports, start).ok_or(Location::caller())?;
        Ok::<_, Failure>(viewport.distance(Line::new(start, finish)).get::<meter>())
    })?;
    assert_relative_eq!(distances, [34.0, 45.0_f64.hypot(40.0), 25.0], epsilon = 1.0e-8);

    let pdf = document.structure()?;
    let files = attachments::read(document)?;
    let raster = raster(72.0)?;
    let mut renderer = Renderer::new(document, &raster)?;
    let proofs = [last, copy, first].try_map(|sheet| {
        let page = Scope::Page(sheet.index).resolve(document)?;
        let resources = pdf.get_dictionary(page)?.get_deref(b"Resources", pdf)?.as_dict()?;
        let form = resources.get_deref(b"XObject", pdf)?.as_dict()?.get(b"Detail")?.as_reference()?;
        let (id, generation) = resources.get_deref(b"Properties", pdf)?.as_dict()?.get(b"Profile")?.as_reference()?;
        let belongs = |object| attachments::Location::Associated { object, path: Vec::new(), property: b"AF" };
        let source = files.iter().find(|file| {
            file.relationship == Some(b"Source") && file.locations.contains(&belongs(page)) && file.locations.contains(&belongs(form))
        }).ok_or(Location::caller())?;
        let original = Document::new(source.files.first().bytes()?.into_owned(), None)?;
        let drawing = Renderer::new(&original, &raster)?.render(0, None)?.image;
        let current = renderer.render(sheet.index, None)?.image;
        Ok::<_, Failure>((source.id.ok_or(Location::caller())?, ObjectRef::new(id, generation), current, drawing))
    })?;
    assert_eq!(proofs.each_ref().map(|(_, _, current, _)| current), proofs.each_ref().map(|(_, _, _, original)| original));
    let [(foreign, other), repeated_source, original @ (local, layer)] = proofs.map(|(file, group, ..)| (file, group));
    assert_eq!(repeated_source, original);
    assert_ne!(foreign, local);
    let mut session = Session::new(document)?.ok_or(Location::caller())?;
    session.show(layer, Visibility::Hidden)?;
    assert_eq!(session.visibility(other), Some(Visibility::Visible));
    let preview = session.preview(Event::View)?;
    let mut viewer = Renderer::new(&preview, &raster)?;
    assert_eq!([0, 1, 2].try_map(|index| viewer.render(index, None).map(|page| page.image.get_pixel(20, 80).0))?, [[0, 0, 0, 255], [255; 4], [255; 4]]);
    Ok(())
}
