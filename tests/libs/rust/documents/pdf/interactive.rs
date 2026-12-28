use core::assert_matches;
use core::panic::Location;

use hayro_syntax::PdfVersion;
use kurbo::{Point, Rect};
use nonempty_collections::nev;
use pdf_oxide::annotation_types::{AnnotationSubtype, TextMarkupType};
use pdf_oxide::editor::FormFieldValue;
use pdf_oxide::extractors::forms::FieldValue;
use pdf_oxide::signatures::{DocMdpPermission, DocumentSignatureVerdict, SignOptions, SignTarget, verify_all_signatures};
use pdf_writer::types::{AnnotationFlags, AnnotationType, FieldType};
use pdf_writer::{Finish as _, Name, Pdf, Ref, Str, TextStr};
use rasm_drawing::Visibility;
use rasm_pdf::{Document, PdfError, layers};
use rasm_pdf::editing::{annotations, forms};
use rasm_pdf::editing::forms::{DataFormat, Finish};
use rasm_pdf::editing::signing::{Level, sign};
use rasm_pdf::placement::{Boundary, Fit, Placement};
use rasm_pdf::proofs::Renderer;

use crate::errors::Failure;
use crate::fixtures::{optional_content, raster, raw_pages, raw_pdf, self_signed_credentials};

// --- [FIXTURES] -------------------------------------------------------------------------

fn form() -> Result<Document, Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [billing, shipping, billing_city, shipping_city, first, second, third, font] = core::array::from_fn(|_| ids.bump());
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [200.0, 100.0], [b"", b""], |index, page| match index {
        0 => {
            page.annotations([first]);
        }
        _ => {
            page.annotations([second, third]).crop_box(pdf_writer::Rect::new(10.0, 20.0, 190.0, 90.0)).rotate(90).pair(Name(b"UserUnit"), 2.0);
        }
    })?;
    [(billing, "billing", billing_city), (shipping, "shipping", shipping_city)].into_iter().for_each(|(group, name, city)| {
        let mut field = pdf.form_field(group);
        field.field_type(FieldType::Text).partial_name(TextStr(name)).children([city]);
    });
    [(billing_city, billing, "London", [first, second].as_slice()), (shipping_city, shipping, "Paris", [third].as_slice())].into_iter().for_each(|(city, group, initial, widgets)| {
        let mut field = pdf.form_field(city);
        field.parent(group).partial_name(TextStr("city")).text_value(TextStr(initial)).text_default_value(TextStr(initial)).children(widgets.iter().copied());
    });
    [(first, billing_city, 30.0), (second, billing_city, 30.0), (third, shipping_city, 50.0)].into_iter().for_each(|(object, city, y)| {
        let mut widget = pdf.annotation(object);
        widget.subtype(AnnotationType::Widget).rect(pdf_writer::Rect::new(34.0, y, 74.0, y + 15.0)).pair(Name(b"Parent"), city);
    });
    pdf.type1_font(font).base_font(Name(b"Helvetica"));
    let mut catalog = pdf.catalog(ids.bump());
    let mut form = catalog.pages(tree).form();
    form.fields([billing, shipping]).default_appearance(Str(b"/Helv 12 Tf 0 g"));
    form.default_resources().fonts().pair(Name(b"Helv"), font);
    form.finish();
    catalog.finish();
    Ok(Document::new(pdf.finish(), None)?)
}

// --- [TESTS] ----------------------------------------------------------------------------

#[test]
fn fields_locate_every_widget_from_page_membership_in_display_points() -> Result<(), Failure> {
    let document = form()?;
    let fields = forms::read(&document)?;
    let [billing, shipping] = fields.as_array::<2>().ok_or(Location::caller())?;
    assert_eq!(billing.source.full_name, "billing.city");
    assert_eq!(shipping.source.full_name, "shipping.city");
    assert_eq!(billing.source.default_value, Some(FieldValue::Text("London".to_owned())));
    assert_eq!(
        billing.widgets.iter().map(|widget| (widget.page, widget.area)).collect::<Vec<_>>(),
        [(0, Some(Rect::new(34.0, 55.0, 74.0, 70.0))), (1, Some(Rect::new(20.0, 48.0, 50.0, 128.0)))]
    );
    assert_eq!(shipping.widgets.iter().map(|widget| widget.page).collect::<Vec<_>>(), [1]);
    Ok(())
}

#[test]
fn form_data_round_trips_and_reset_selects_a_full_field_name() -> Result<(), Failure> {
    let document = form()?;
    let filled = forms::fill(&document, [("billing.city", FormFieldValue::Text("Zürich".to_owned())), ("shipping.city", FormFieldValue::Text("Rome".to_owned()))], Finish::Interactive)?;

    [DataFormat::Fdf, DataFormat::Xfdf].into_iter().try_for_each(|format| {
        let data = format.export(&filled, |_| true)?;
        let (imported, report) = format.import(&document, &data, Finish::Interactive)?;
        assert_eq!(report.applied, 2);
        assert_eq!(report.unmatched.len(), 0);
        assert_eq!(forms::read(&imported)?[0].source.value, FieldValue::Text("Zürich".to_owned()));
        let reset = forms::reset(&imported, |field| field.full_name == "billing.city")?;
        assert_eq!(
            forms::read(&reset)?.into_iter().map(|entry| entry.source.value).collect::<Vec<_>>(),
            [FieldValue::Text("London".to_owned()), FieldValue::Text("Rome".to_owned())]
        );
        Ok::<_, Failure>(())
    })
}

#[test]
fn markup_round_trips_quads_in_display_points_on_a_cropped_rotated_page() -> Result<(), Failure> {
    let document = form()?;
    let quad = [Point::new(16.0, 28.0), Point::new(43.0, 27.0), Point::new(42.0, 12.0), Point::new(15.0, 13.0)];
    let markup = annotations::markup(document.page(1)?, TextMarkupType::Highlight, nev![quad])?.with_contents("Révision");
    let (changed, ()) = document.edit(|editor| {
        editor.edit_page(1, |page| {
            page.add_annotation(markup);
            Ok(())
        })
    })?;
    let annotations = annotations::read(&changed, [1])?;
    let highlight = annotations[0].iter().find(|annotation| annotation.source.subtype_enum == AnnotationSubtype::Highlight).ok_or(Location::caller())?;
    assert_eq!(highlight.source.contents.as_deref(), Some("Révision"));
    assert_eq!(highlight.quads().collect::<Vec<_>>(), [quad]);
    assert_eq!(highlight.area(), Some(Rect::new(15.0, 12.0, 43.0, 28.0)));
    Ok(())
}

#[test]
fn flatten_bakes_the_right_value_into_every_widget_of_each_field() -> Result<(), Failure> {
    let document = form()?;
    let flattened = forms::fill(
        &document,
        [("billing.city", FormFieldValue::Text("Billing".to_owned())), ("shipping.city", FormFieldValue::Text("Shipping".to_owned()))],
        Finish::Flattened,
    )?;
    assert!(forms::read(&flattened)?.is_empty());
    let engine = flattened.engine()?;
    assert_eq!(engine.extract_text(0)?.trim(), "Billing");
    let second = engine.extract_text(1)?;
    assert!(second.contains("Billing") && second.contains("Shipping"), "{second:?}");
    Ok(())
}

#[test]
fn selective_forms_flattening_keeps_other_widgets_and_prunes_only_empty_fields() -> Result<(), Failure> {
    let document = forms::fill(
        &form()?,
        [("billing.city", FormFieldValue::Text("Billing".to_owned())), ("shipping.city", FormFieldValue::Text("Shipping".to_owned()))],
        Finish::Interactive,
    )?;
    let (one, baked) = forms::flatten(&document, |field, widget| field.full_name == "billing.city" && widget.page == 0)?;
    assert_eq!(baked.len(), 1);
    assert_eq!(forms::read(&one)?[0].widgets.iter().map(|widget| widget.page).collect::<Vec<_>>(), [1]);
    assert_eq!(one.engine()?.extract_text(0)?.trim(), "Billing");

    let (rest, remaining) = forms::flatten(&one, |field, _| field.full_name == "billing.city")?;
    assert_eq!(remaining.len(), 1);
    let fields = forms::read(&rest)?;
    let [shipping] = fields.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(shipping.source.full_name, "shipping.city");
    assert_eq!(shipping.source.value, FieldValue::Text("Shipping".to_owned()));
    assert_eq!(shipping.widgets.len(), 1);
    assert!(rest.engine()?.extract_text(1)?.contains("Shipping"));
    let changed = forms::fill(&rest, [("shipping.city", FormFieldValue::Text("New".to_owned()))], Finish::Interactive)?;
    let text = changed.engine()?.extract_text(1)?;
    assert!(text.contains("Billing") && text.contains("New") && !text.contains("Shipping"), "{text:?}");
    Ok(())
}

#[test]
fn static_xfa_conversion_creates_fillable_acroform_widgets_at_the_requested_page_size() -> Result<(), Failure> {
    let document = raw_pdf([b""])?;
    let (xfa, ()) = document.rewrite(|structure| {
        let template = br#"<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><subform><field name="reviewer"><ui><textEdit/></ui></field></subform></template>"#;
        let id = structure.try_add_object(lopdf::Stream::new(lopdf::Dictionary::new(), template.to_vec()))?;
        structure.catalog_mut()?.set("AcroForm", lopdf::dictionary! { "XFA" => id, "Fields" => Vec::<lopdf::Object>::new() });
        Ok(())
    })?;
    let options = pdf_oxide::xfa::XfaConversionOptions { page_width: 425.0, page_height: 575.0, ..Default::default() };
    let converted = forms::convert_xfa(&xfa, Some(options))?;
    assert_eq!(rasm_pdf::frame(converted.page(0)?).1, kurbo::Size::new(425.0, 575.0));
    let fields = forms::read(&converted)?;
    let [field] = fields.as_array::<1>().ok_or(Location::caller())?;
    let filled = forms::fill(&converted, [(&field.source.full_name, FormFieldValue::Text("Nadia".to_owned()))], Finish::Interactive)?;
    assert_eq!(forms::read(&filled)?[0].source.value, FieldValue::Text("Nadia".to_owned()));
    Ok(())
}

#[test]
fn custom_checkbox_state_survives_filling_and_is_drawn_when_flattened() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [button, off, on] = core::array::from_fn(|_| ids.bump());
    let (tree, [page]) = raw_pages(&mut pdf, &mut ids, [200.0, 100.0], [b""], |_, page| {
        page.annotations([button]);
    })?;
    let [disabled, enabled] = [Name(b"Off"), Name(b"Approved")];
    let mut checkbox = pdf.form_field(button);
    checkbox.field_type(FieldType::Button).partial_name(TextStr("approval")).pair(Name(b"V"), disabled);
    let mut annotation = checkbox.into_annotation();
    annotation.page(page).rect(pdf_writer::Rect::new(10.0, 10.0, 50.0, 30.0)).appearance_state(disabled);
    annotation.appearance().normal().streams().pair(disabled, off).pair(enabled, on);
    annotation.finish();
    let bounds = pdf_writer::Rect::new(0.0, 0.0, 40.0, 20.0);
    pdf.form_xobject(off, b"1 g 0 0 40 20 re f").bbox(bounds).resources();
    pdf.form_xobject(on, b"1 0 0 rg 0 0 40 20 re f").bbox(bounds).resources();
    pdf.catalog(ids.bump()).pages(tree).form().fields([button]);
    let document = Document::new(pdf.finish(), None)?;
    let values = [("approval", FormFieldValue::Boolean(true))];

    let filled = forms::fill(&document, values.clone(), Finish::Interactive)?;
    let fields = forms::read(&filled)?;
    let field = fields.first().ok_or(Location::caller())?;
    assert_eq!(field.source.value, FieldValue::Name("Approved".to_owned()));
    let widget = field.widgets.first().ok_or(Location::caller())?;
    assert_eq!(widget.state, Some(b"Approved".as_slice()));
    assert_eq!(widget.on_states.iter().copied().collect::<Vec<_>>(), [b"Approved".as_slice()]);

    let area = widget.area.ok_or(Location::caller())?;
    let blue = raw_pdf([b"0 0 1 rg 0 0 200 100 re f"])?;
    let artwork = Placement { source: (&blue, 0), .. }.centered(Boundary::Crop, area, Fit::Stretch)?;
    let revised = annotations::replace_appearance(&filled, 0, widget.object.ok_or(Location::caller())?, None, artwork)?;
    let revision = forms::read(&revised)?;
    assert_eq!(revision[0].source.value, FieldValue::Name("Approved".to_owned()));
    assert_eq!(revision[0].widgets[0].on_states, widget.on_states);
    let baked = forms::flatten(&revised, |_, _| true)?.0;
    let pixels = Renderer::new(&baked, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!(pixels.get_pixel(20, 80).0, [0, 0, 255, 255]);

    let flattened = forms::fill(&document, values, Finish::Flattened)?;
    assert!(forms::read(&flattened)?.is_empty());
    let image = Renderer::new(&flattened, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!(image.get_pixel(20, 80).0, [255, 0, 0, 255]);
    Ok(())
}

#[test]
fn annotations_import_vector_appearances_and_preserve_the_original_revision() -> Result<(), Failure> {
    let document = form()?;
    let artwork = {
        let mut pdf = Pdf::new();
        pdf.set_version(2, 0);
        let mut ids = Ref::new(1);
        let (properties, [hidden]) = optional_content(&mut pdf, &mut ids, [("Draft", Visibility::Hidden)]);
        let (tree, _) = raw_pages(
            &mut pdf,
            &mut ids,
            [200.0, 100.0],
            [b"1 0 0 rg 20 25 40 25 re f /OC /Hidden BDC 0 1 0 rg 20 75 40 12 re f EMC"],
            |_, page| {
                page.crop_box(pdf_writer::Rect::new(10.0, 20.0, 190.0, 90.0)).rotate(90);
                page.resources().insert(Name(b"Properties")).dict().pair(Name(b"Hidden"), hidden);
            },
        )?;
        pdf.catalog(ids.bump()).pages(tree).pair(Name(b"OCProperties"), properties);
        Document::new(pdf.finish(), None)?
    };
    let area = Rect::new(16.0, 20.0, 112.0, 220.0);
    let placement = Placement { source: (&artwork, 0), .. }.centered(Boundary::Crop, area, Fit::Contain)?;
    let (stamped, objects) = annotations::append(
        &document,
        [annotations::Appearance {
            page: 1,
            area,
            artwork: placement,
            attributes: lopdf::dictionary! { "Contents" => lopdf::text_string("Approved") },
        }],
    )?;
    assert!(stamped.bytes().starts_with(document.bytes()));
    assert_eq!(objects.len(), 1);
    assert_eq!(stamped.as_ref().version(), PdfVersion::Pdf20);
    assert_eq!(layers::groups(&stamped)?[0].1.view, Visibility::Hidden);
    assert_eq!(forms::read(&stamped)?[0].widgets.len(), 2);

    let image = Renderer::new(&stamped, &raster(72.0)?)?.render(1, None)?.image;
    assert_eq!(image.get_pixel(32, 50).0, [255, 0, 0, 255]);
    assert_eq!(image.get_pixel(27, 50).0, [255, 255, 255, 255]);
    assert_eq!(image.get_pixel(90, 60).0, [255, 255, 255, 255]);

    let found = annotations::read(&stamped, [1])?;
    let stamp = found[0].iter().find(|annotation| annotation.source.subtype_enum == AnnotationSubtype::Stamp).ok_or(Location::caller())?;
    assert_eq!(stamp.area(), Some(area));
    assert_eq!(stamp.source.contents.as_deref(), Some("Approved"));
    Ok(())
}

#[test]
fn selective_annotations_bake_the_transformed_appearance_and_keep_other_annotations() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [stamp, appearance, note] = core::array::from_fn(|_| ids.bump());
    let (tree, [page]) = raw_pages(&mut pdf, &mut ids, [200.0, 100.0], [b""], |_, page| {
        page.annotations([stamp, note]);
    })?;
    let mut artwork = pdf.form_xobject(appearance, b"1 0 0 rg 0 0 20 10 re f");
    artwork.bbox(pdf_writer::Rect::new(0.0, 0.0, 40.0, 10.0)).matrix([0.0, 1.0, -1.0, 0.0, 10.0, 0.0]);
    artwork.finish();
    let mut mark = pdf.annotation(stamp);
    mark.pair(Name(b"Subtype"), Name(b"Stamp"));
    mark.page(page).rect(pdf_writer::Rect::new(8.0, 20.0, 48.0, 80.0)).contents(TextStr("Approval mark"));
    mark.appearance().normal().stream(appearance);
    mark.finish();
    let mut comment = pdf.annotation(note);
    comment.page(page).subtype(AnnotationType::Text).rect(pdf_writer::Rect::new(90.0, 20.0, 105.0, 35.0)).contents(TextStr("Retain this note"));
    comment.finish();
    pdf.catalog(ids.bump()).pages(tree);
    let document = Document::new(pdf.finish(), None)?;
    let (changed, baked) = annotations::flatten(&document, [0], |annotation| annotation.source.subtype_enum == AnnotationSubtype::Stamp)?;
    assert_eq!(baked, [(u32::try_from(stamp.get())?, 0)]);
    let annotations = annotations::read(&changed, [0])?;
    let [retained] = annotations[0].as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(retained.source.contents.as_deref(), Some("Retain this note"));
    let raster = raster(72.0)?;
    let before = Renderer::new(&document, &raster)?.render(0, None)?.image;
    let after = Renderer::new(&changed, &raster)?.render(0, None)?.image;
    assert_eq!(after.get_pixel(20, 65).0, [255, 0, 0, 255]);
    assert_eq!(after, before);
    Ok(())
}

#[test]
fn display_and_press_apply_annotation_flags_to_each_appearance_once() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let appearance = ids.bump();
    pdf.form_xobject(appearance, b"0 g 0 0 10 10 re f").bbox(pdf_writer::Rect::new(0., 0., 10., 10.)).resources();
    let print = AnnotationFlags::PRINT;
    let marks = [
        (10., AnnotationFlags::empty()),
        (30., print | AnnotationFlags::NO_VIEW),
        (50., print | AnnotationFlags::HIDDEN),
        (70., print | AnnotationFlags::NO_ZOOM),
        (90., print | AnnotationFlags::NO_ROTATE),
        (110., print | AnnotationFlags::TOGGLE_NO_VIEW),
        (130., print | AnnotationFlags::INVISIBLE),
    ].map(|(left, flags)| {
        let id = ids.bump();
        let mut mark = pdf.annotation(id);
        mark.subtype(AnnotationType::Square).flags(flags).rect(pdf_writer::Rect::new(left, 20., left + 10., 30.));
        mark.appearance().normal().stream(appearance);
        id
    });
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [160., 50.], [b""], |_, page| {
        page.annotations(core::iter::chain(marks, [marks[0]]));
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    let document = Document::new(pdf.finish(), None)?;
    let (screen, baked) = annotations::flatten(&document, [0], |_| true)?;
    let objects = marks.try_map(|id| u32::try_from(id.get()).map(|number| (number, 0)))?;
    assert_eq!(baked, [objects[0], objects[6]]);
    let retained = annotations::read(&screen, [0])?;
    assert_eq!(retained[0].iter().filter_map(|annotation| annotation.object).collect::<Vec<_>>(), objects[1..6]);
    let options = raster(72.)?;
    let pixels = Renderer::new(&screen, &options)?.render(0, None)?.image;
    assert_eq!(pixels.get_pixel(15, 25).0, [0, 0, 0, 255]);
    [&document, &screen].into_iter().try_for_each(|version| {
        let preview = rasm_pdf::prepress::preview::Preview::new(version)?;
        let sheet = preview.renderer(&options)?.render(0, None)?;
        assert_eq!([15, 35, 55, 75, 95, 115, 135].map(|x| sheet.image.get_pixel(x, 25).0[0]), [255, 0, 255, 0, 0, 0, 0]);
        Ok::<_, Failure>(())
    })?;
    Ok(())
}

#[test]
fn a_shared_widget_stays_attached_until_its_last_page_is_flattened() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [field, appearance] = core::array::from_fn(|_| ids.bump());
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [200., 100.], [b"", b""], |_, page| {
        page.annotations([field, field]);
    })?;
    let rect = pdf_writer::Rect::new(0., 0., 40., 20.);
    pdf.form_xobject(appearance, b"0 g 0 0 40 20 re f").bbox(rect).resources();
    let mut city = pdf.form_field(field);
    city.field_type(FieldType::Text).partial_name(TextStr("city")).text_value(TextStr("Milan"));
    city.into_annotation().rect(rect).appearance().normal().stream(appearance);
    pdf.catalog(ids.bump()).pages(tree).form().fields([field]);
    let document = Document::new(pdf.finish(), None)?;
    let (first, painted) = forms::flatten(&document, |_, widget| widget.page == 0)?;
    assert_eq!(painted, [(u32::try_from(field.get())?, 0)]);
    let fields = forms::read(&first)?;
    let [remaining] = fields.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(remaining.source.value, FieldValue::Text("Milan".to_owned()));
    assert_eq!(remaining.widgets.iter().map(|widget| widget.page).collect::<Vec<_>>(), [1]);
    let (both, last) = forms::flatten(&first, |_, _| true)?;
    assert_eq!(last, painted);
    assert_eq!(forms::read(&both)?.len(), 0);
    Ok(())
}

#[test]
fn certified_revisions_allow_field_filling_at_p2_and_vector_annotations_at_p3() -> Result<(), Failure> {
    let document = form()?;
    let credentials = self_signed_credentials()?;
    let certified = |permission| sign(&document, &credentials, SignOptions::default(), &Level::Target(SignTarget::new().certified(permission)));
    let artwork = raw_pdf([b"0 g 0 0 20 20 re f"])?;
    let area = Rect::new(12.0, 12.0, 52.0, 32.0);
    let annotation = annotations::Appearance {
        page: 0,
        area,
        artwork: Placement { source: (&artwork, 0), .. }.centered(Boundary::Crop, area, Fit::Stretch)?,
        attributes: lopdf::Dictionary::new(),
    };

    let form_fill = certified(DocMdpPermission::FormFill)?;
    assert_matches!(annotations::append(&form_fill, [annotation.clone()]), Err(PdfError::Engine(pdf_oxide::Error::InvalidOperation(_))));
    let filled = forms::fill(&form_fill, [("billing.city", FormFieldValue::Text("Dublin".to_owned()))], Finish::Interactive)?;
    assert!(filled.bytes().starts_with(form_fill.bytes()));
    assert_eq!(forms::read(&filled)?[0].source.value, FieldValue::Text("Dublin".to_owned()));
    assert_eq!(verify_all_signatures(&filled.engine()?)?, DocumentSignatureVerdict::Modified);

    let annotations_allowed = certified(DocMdpPermission::FormFillAndAnnotate)?;
    let (annotated, added) = annotations::append(&annotations_allowed, [annotation])?;
    assert!(annotated.bytes().starts_with(annotations_allowed.bytes()));
    assert_eq!(added.len(), 1);
    assert_eq!(verify_all_signatures(&annotated.engine()?)?, DocumentSignatureVerdict::Modified);
    Ok(())
}
