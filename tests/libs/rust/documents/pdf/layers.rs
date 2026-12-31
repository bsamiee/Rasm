use core::assert_matches;
use core::panic::Location;
use std::collections::BTreeSet;
use std::sync::Arc;

use krilla::configure::Archival;
use kurbo::{Rect, Shape as _, Size};
use lopdf::{Dictionary, Object, dictionary, text_string};
use nonempty_collections::nev;
use pdf_oxide::annotations::LinkAction;
use pdf_oxide::compliance::PdfXLevel;
use pdf_oxide::optional_content::OcOrderItem;
use rasm_drawing::Visibility;
use rasm_drawing::pages::Layer;
use rasm_pdf::authoring::author;
use rasm_pdf::authoring::standards::{Press, Standards};
use rasm_pdf::extraction::paths;
use rasm_pdf::layers::{Event, Group, Session, add, groups, set};
use rasm_pdf::proofs::Renderer;
use rasm_pdf::{Document, PdfError, Refusal};
use rstest::rstest;

use crate::errors::Failure;
use crate::fixtures::{TOLERANCE, base_options, cmyk_intent, filled_layer, page_image, raster, simple_page};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [AUTHORING]

#[rstest]
#[case::first(0)]
#[case::middle(1)]
fn empty_layer_does_not_shift_content_associations(#[case] insertion: usize) -> Result<(), Failure> {
    let mut layers = vec![filled_layer("Walls".into(), [(Rect::new(10.0, 12.0, 50.0, 39.0), [0.2, 0.5, 0.2])])?, filled_layer("Doors".into(), [(Rect::new(70.0, 60.0, 92.0, 87.0), [0.8, 0.1, 0.5])])?];
    layers.insert(insertion, Layer { name: Arc::from("Empty"), elements: Vec::new(), .. });
    let pdf = author(nev![simple_page(Size::new(100.0, 100.0), layers)?], base_options()?)?;

    let groups = groups(&pdf)?;
    let found = groups.iter().map(|(_, group)| group.name.clone()).collect::<BTreeSet<_>>();
    assert_eq!(found, ["Walls", "Doors", "Empty"].into_iter().map(Arc::<str>::from).collect::<BTreeSet<_>>());

    let extracted = paths(&pdf, [0], None, TOLERANCE)?;
    let page = extracted.first().ok_or(Location::caller())?;
    let actual = page
        .marks
        .iter()
        .map(|mark| {
            let layer = mark.layer.ok_or(Location::caller())?;
            let group = groups.iter().find(|&&((id, generation), _)| id == layer.obj_number && i32::from(generation) == layer.gen_number).ok_or(Location::caller())?;
            Ok::<_, Failure>((group.1.name.as_ref(), mark.display_path().bounding_box()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(actual, vec![("Walls", Rect::new(10.0, 12.0, 50.0, 39.0)), ("Doors", Rect::new(70.0, 60.0, 92.0, 87.0))]);
    Ok(())
}

#[rstest]
#[case::shown(Visibility::Visible, Visibility::Visible)]
#[case::screen_only(Visibility::Hidden, Visibility::Visible)]
#[case::print_only(Visibility::Visible, Visibility::Hidden)]
#[case::hidden(Visibility::Hidden, Visibility::Hidden)]
fn layer_visibility_writes_default_configuration_and_usage(#[case] print: Visibility, #[case] view: Visibility) -> Result<(), Failure> {
    let walls = Layer { print, view, ..filled_layer("Walls".into(), [(Rect::new(5.0, 5.0, 40.0, 40.0), [0.1; 3])])? };
    let page = simple_page(Size::new(100.0, 100.0), vec![walls])?;
    let pdf = author(nev![page], base_options()?)?;
    let parsed = lopdf::Document::load_mem(pdf.bytes())?;
    let properties = parsed.catalog()?.get_deref(b"OCProperties", &parsed)?.as_dict()?;
    let ids = properties.get_deref(b"OCGs", &parsed)?.as_array()?;
    assert_eq!(ids.len(), 1);
    let id = ids[0].as_reference()?;

    let config = properties.get_deref(b"D", &parsed)?.as_dict()?;
    let (on, off) = match view {
        Visibility::Visible => (ids.as_slice(), &[][..]),
        Visibility::Hidden => (&[][..], ids.as_slice()),
    };
    assert_eq!(config.get_deref(b"ON", &parsed)?.as_array()?.as_slice(), on);
    assert_eq!(config.get_deref(b"OFF", &parsed)?.as_array()?.as_slice(), off);
    assert_eq!(config.has(b"AS"), print != view);

    let usage = parsed.get_dictionary(id)?.get_deref(b"Usage", &parsed)?.as_dict()?;
    let expected = |visibility| match visibility {
        Visibility::Visible => b"ON".as_slice(),
        Visibility::Hidden => b"OFF".as_slice(),
    };
    assert_eq!(usage.get_deref(b"Print", &parsed)?.as_dict()?.get(b"PrintState")?.as_name()?, expected(print));
    assert_eq!(usage.get_deref(b"View", &parsed)?.as_dict()?.get(b"ViewState")?.as_name()?, expected(view));
    assert_eq!(groups(&pdf)?, vec![(id, Group { name: Arc::from("Walls"), print, view })]);
    Ok(())
}

#[test]
fn pdfa2b_forbids_disagreeing_print_and_view_usage() -> Result<(), Failure> {
    let layer = Layer { print: Visibility::Hidden, view: Visibility::Visible, ..filled_layer("Split".into(), [(Rect::new(5.0, 5.0, 20.0, 20.0), [0.0; 3])])? };
    let page = simple_page(Size::new(100.0, 100.0), vec![layer])?;
    let options = rasm_pdf::authoring::Options { standards: Standards { archival: Some(Archival::A2_B), .. }, ..base_options()?.clone() };
    assert_matches!(author(nev![page], &options), Err(PdfError::Named { name, refusal: Refusal::Usage }) if name.as_ref() == "Split");
    Ok(())
}

#[rstest]
#[case::x4(PdfXLevel::X4)]
#[case::x6(PdfXLevel::X6)]
fn press_variants_have_named_configurations_without_automatic_usage(#[case] level: PdfXLevel) -> Result<(), Failure> {
    let options = rasm_pdf::authoring::Options { standards: Standards { press: Some(Press::new(level, cmyk_intent()?)?), .. }, ..base_options()?.clone() };
    let layer = filled_layer("Packaging".into(), [(Rect::new(5.0, 5.0, 20.0, 20.0), [0.0; 3])])?;
    let page = || simple_page(Size::new(100.0, 100.0), vec![layer.clone()]);
    let result = author([page()?], &options)?;
    let graph = result.structure()?;
    let configuration: &Dictionary = graph.catalog()?.get_deref(b"OCProperties", graph)?.as_dict()?.get_deref(b"D", graph)?.as_dict()?;
    assert!(!configuration.has(b"AS"));
    assert_ne!(configuration.get(b"Name")?.as_str()?, b"");
    let source = groups(&result)?.into_iter().next().ok_or(Location::caller())?;
    let split = (source.0, Group { print: Visibility::Hidden, ..source.1 });
    assert_matches!(set(&result, "proof", [split]), Err(PdfError::Named { refusal: Refusal::Usage, .. }));
    Ok(())
}

// --- [EDITING]

#[test]
fn updating_one_layer_preserves_other_group_and_refuses_unknown_id() -> Result<(), Failure> {
    let walls = filled_layer("Walls".into(), [(Rect::new(5.0, 5.0, 40.0, 40.0), [0.1; 3])])?;
    let guides = Layer { print: Visibility::Hidden, ..filled_layer("Guides".into(), [(Rect::new(60.0, 20.0, 90.0, 90.0), [0.1, 0.3, 0.7])])? };
    let page = simple_page(Size::new(100.0, 100.0), vec![walls, guides])?;
    let doc = author(nev![page], base_options()?)?;
    let found = groups(&doc)?;
    let [(walls_id, _), (guides_id, _)] = found.as_array::<2>().ok_or(Location::caller())?;
    let updated = Group { name: Arc::from("Construction"), print: Visibility::Visible, view: Visibility::Hidden };
    let changed = set(&doc, "rasm-test", [(*walls_id, updated.clone())])?;
    assert_eq!(groups(&changed)?, vec![(*walls_id, updated), (*guides_id, Group { name: Arc::from("Guides"), print: Visibility::Hidden, view: Visibility::Visible })]);
    assert_eq!(doc.structure()?.get_dictionary(*guides_id)?, changed.structure()?.get_dictionary(*guides_id)?);

    assert_matches!(set(&doc, "rasm-test", [((9999, 0), Group { name: Arc::from("Ghost"), print: Visibility::Visible, view: Visibility::Visible })]), Err(PdfError::Group((9999, 0))));
    Ok(())
}

#[test]
fn adding_equal_names_allocates_independent_groups_in_one_revision() -> Result<(), Failure> {
    let base = filled_layer("Base art".into(), [(Rect::new(5.0, 5.0, 40.0, 40.0), [0.1; 3])])?;
    let source = author([simple_page(Size::new(100.0, 100.0), vec![base])?], base_options()?)?;
    let existing = groups(&source)?;
    let mark = Group { name: Arc::from("Notes"), view: Visibility::Visible, print: Visibility::Hidden };
    let (edited, added) = add(&source, [mark.clone(), mark.clone()])?;
    assert!(edited.bytes().starts_with(source.bytes()));
    let [first, second] = added.as_array::<2>().ok_or(Location::caller())?;
    assert_ne!(first, second);
    assert_eq!(groups(&edited)?, [existing.as_slice(), &[(*first, mark.clone()), (*second, mark)]].concat());
    assert_eq!(groups(&source)?, existing);
    Ok(())
}

#[test]
fn editing_default_visibility_keeps_other_usage_and_alternate_controls() -> Result<(), Failure> {
    let layers = [("Frame", 0.0), ("Labels", 60.0)].into_iter().map(|(name, x)| filled_layer(name.into(), [(Rect::new(x, 0.0, x + 40.0, 40.0), [0.1; 3])])).collect::<Result<_, _>>()?;
    let source = author([simple_page(Size::new(100.0, 100.0), layers)?], base_options()?)?;
    let [first, second] = groups(&source)?.try_into().map_err(|_| Location::caller())?;
    let (source, ()) = source.rewrite(|structure| {
        let mut properties = structure.catalog()?.get_deref(b"OCProperties", structure)?.as_dict()?.clone();
        let mut defaults = properties.get_deref(b"D", structure)?.as_dict()?.clone();
        let alternate = dictionary! { "Name" => text_string("Alternate"), "BaseState" => "OFF", "ON" => vec![Object::Reference(second.0)] };
        let view = dictionary! { "Event" => "View", "Category" => vec![Object::from("View"), Object::from("Zoom")] };
        let export = dictionary! { "Event" => "Export", "Category" => vec![Object::from("Export")] };
        defaults.set(b"AS", vec![Object::Dictionary(view), Object::Dictionary(export)]);
        properties.set(b"D", defaults);
        properties.set(b"Configs", vec![Object::Dictionary(alternate)]);
        structure.catalog_mut()?.set(b"OCProperties", properties);
        Ok(())
    })?;
    let edited = set(&source, "Review", [(first.0, Group { view: Visibility::Hidden, print: Visibility::Hidden, ..first.1 })])?;
    let prior = source.structure()?;
    let changed = edited.structure()?;
    let configured = |graph: &lopdf::Document| -> Result<_, lopdf::Error> {
        let property = graph.catalog()?.get_deref(b"OCProperties", graph)?.as_dict()?;
        Ok((property.get_deref(b"Configs", graph)?.clone(), property.get_deref(b"D", graph)?.as_dict()?.get_deref(b"AS", graph)?.as_array()?.clone()))
    };
    let (prior_alternates, prior_usage) = configured(prior)?;
    let (alternates, usage) = configured(changed)?;
    let [zoom, view, export] = usage.as_array::<3>().ok_or(Location::caller())?;
    assert_eq!(alternates, prior_alternates);
    assert_eq!(zoom.as_dict()?.get(b"Category")?.as_array()?, &[Object::from("Zoom")]);
    assert_eq!(view.as_dict()?.get(b"OCGs")?.as_array()?, &[Object::Reference(second.0)]);
    assert_eq!(*export, prior_usage[1]);
    assert_eq!(prior.get_dictionary(second.0)?, changed.get_dictionary(second.0)?);
    Ok(())
}

// --- [SESSIONS]

#[test]
fn distinct_equal_labels_follow_their_own_order_and_visibility() -> Result<(), Failure> {
    let layers = [filled_layer("Variant".into(), [(Rect::new(0.0, 0.0, 40.0, 40.0), [1.0, 0.0, 0.0])])?, filled_layer("Variant".into(), [(Rect::new(50.0, 0.0, 90.0, 40.0), [0.0, 1.0, 0.0])])?];
    let page = || simple_page(Size::new(100.0, 100.0), layers.to_vec());
    let document = author([page()?, page()?], base_options()?)?;
    let mut session = Session::new(&document)?.ok_or(Location::caller())?;
    let [left, right] = session.inventory.groups.as_array::<2>().ok_or(Location::caller())?.each_ref().map(|group| group.id);
    assert_ne!(left, right);
    session.show(right, Visibility::Hidden)?;
    let projected = session.preview(Event::View)?;
    let raster = raster(72.0)?;
    let mut rendered = Renderer::new(&projected, &raster)?;
    [0, 1].into_iter().try_for_each(|index| {
        let image = rendered.render(index, None)?.image;
        assert_eq!([20, 70].map(|x| image.get_pixel(x, 20).0), [[255, 0, 0, 255], [255, 255, 255, 255]]);
        Ok(())
    })
}

#[test]
fn alternate_config_inherits_only_missing_lists_and_keeps_radio_and_locked_state() -> Result<(), Failure> {
    let layers = [("First", 0.0), ("Second", 25.0), ("Fixed", 50.0), ("Other", 75.0)]
        .into_iter()
        .map(|(name, x)| filled_layer(name.into(), [(Rect::new(x, 0.0, x + 24.0, 40.0), [0.1; 3])]))
        .collect::<Result<_, _>>()?;
    let target = author([simple_page(Size::new(100.0, 100.0), layers)?], base_options()?)?;
    let (document, ()) = target.rewrite(|structure| {
        let mut properties = structure.catalog()?.get_deref(b"OCProperties", structure)?.as_dict()?.clone();
        let mut defaults = properties.get_deref(b"D", structure)?.as_dict()?.clone();
        let [first, second, fixed, other] = properties.get_deref(b"OCGs", structure)?.as_array()?.as_array::<4>().ok_or(lopdf::Error::ObjectIdMismatch)?.clone();
        defaults.set(b"Order", vec![Object::Array(vec![text_string("Variants"), first.clone(), second.clone()]), fixed.clone(), other.clone()]);
        defaults.set(b"ON", vec![first.clone(), fixed.clone()]);
        defaults.set(b"OFF", vec![second.clone(), other.clone()]);
        defaults.set(b"RBGroups", vec![Object::Array(vec![first, second]), Object::Array(vec![fixed.clone(), other])]);
        defaults.set(b"Locked", vec![fixed.clone()]);
        let selected = dictionary! { "Name" => text_string("Keep current"), "BaseState" => Object::Name(b"Unchanged".to_vec()), "Locked" => vec![fixed] };
        let empty = dictionary! {
            "Name" => text_string("No layer controls"),
            "BaseState" => Object::Name(b"Unchanged".to_vec()),
            "Order" => Vec::<Object>::new(),
            "RBGroups" => Vec::<Object>::new(),
        };
        properties.set(b"D", defaults);
        properties.set(b"Configs", vec![Object::Dictionary(selected), Object::Dictionary(empty)]);
        structure.catalog_mut()?.set(b"OCProperties", properties);
        Ok(())
    })?;

    let mut session = Session::new(&document)?.ok_or(Location::caller())?;
    let [first, second, fixed, other] = session.inventory.groups.as_array::<4>().ok_or(Location::caller())?.each_ref().map(|group| group.id);
    assert_matches!(session.inventory.configs[0].order.first(), Some(OcOrderItem::Labeled { label: Some(label), items }) if label == "Variants" && items.len() == 2);
    assert_eq!(session.inventory.configs[0].rb_groups, session.inventory.default_config.rb_groups);
    assert!(session.inventory.configs[1].order.is_empty() && session.inventory.configs[1].rb_groups.is_empty());
    session.show(second, Visibility::Visible)?;
    session.select(1)?;
    assert_eq!([first, second].map(|group| session.visibility(group)), [Some(Visibility::Hidden), Some(Visibility::Visible)]);
    assert_matches!(session.show(other, Visibility::Visible), Err(PdfError::Engine(pdf_oxide::Error::InvalidOperation(_))));
    assert_eq!([fixed, other].map(|group| session.visibility(group)), [Some(Visibility::Visible), Some(Visibility::Hidden)]);
    assert_matches!(session.select(100), Err(PdfError::Engine(pdf_oxide::Error::InvalidOperation(_))));
    assert_eq!(session.selected, 1);
    session.show(second, Visibility::Hidden)?;
    assert_eq!(session.visibility(first), Some(Visibility::Hidden));
    session.select(2)?;
    session.show(other, Visibility::Visible)?;
    assert_eq!(session.visibility(fixed), Some(Visibility::Visible));

    let projected = session.preview(Event::View)?;
    assert!(projected.bytes().starts_with(document.bytes()));
    let configs = |input: &Document| {
        let graph = input.structure()?;
        graph.catalog()?.get_deref(b"OCProperties", graph)?.as_dict()?.get_deref(b"Configs", graph).cloned().map_err(PdfError::from)
    };
    assert_eq!(configs(&document)?, configs(&projected)?);

    let invalid = LinkAction::SetOcgState { state: vec![("ON".to_owned(), vec![second]), ("Invalid".to_owned(), vec![first])], preserve_rb: true };
    assert_matches!(session.action(&invalid), Err(PdfError::Engine(pdf_oxide::Error::InvalidOperation(_))));
    assert_eq!(session.visibility(second), Some(Visibility::Hidden));
    assert!(session.action(&LinkAction::SetOcgState { state: vec![("ON".to_owned(), vec![first, second])], preserve_rb: false })?);
    assert_eq!([first, second].map(|id| session.visibility(id)), [Some(Visibility::Visible); 2]);
    session.select(1)?;
    assert!(session.action(&LinkAction::SetOcgState { state: vec![("Toggle".to_owned(), vec![other, other, second]), ("ON".to_owned(), vec![other])], preserve_rb: true })?);
    assert_eq!([fixed, other].map(|id| session.visibility(id)), [Some(Visibility::Hidden), Some(Visibility::Visible)]);
    let saved = session.save_as("North revision")?;
    assert!(saved.bytes().starts_with(document.bytes()));
    let mut reopened = Session::new(&saved)?.ok_or(Location::caller())?;
    assert_eq!(reopened.inventory.configs.len(), 3);
    assert_eq!(reopened.inventory.configs[2].name.as_deref(), Some("North revision"));
    assert_eq!(reopened.visibility(fixed), Some(Visibility::Visible));
    reopened.select(3)?;
    assert_eq!([fixed, other].map(|id| reopened.visibility(id)), [Some(Visibility::Hidden), Some(Visibility::Visible)]);
    let replaced = reopened.save_as("North revision")?;
    assert_eq!(replaced.bytes(), saved.bytes());
    Ok(())
}

#[test]
fn print_preview_applies_usage_without_changing_live_layer_choices() -> Result<(), Failure> {
    let layer = Layer { print: Visibility::Hidden, ..filled_layer("Screen registration".into(), [(Rect::new(0.0, 0.0, 40.0, 40.0), [1.0, 0.0, 0.0])])? };
    let document = author([simple_page(Size::new(100.0, 100.0), vec![layer])?], base_options()?)?;
    let session = Session::new(&document)?.ok_or(Location::caller())?;
    let id = session.inventory.groups.first().ok_or(Location::caller())?.id;
    let output = session.preview(Event::Print)?;
    let image = page_image(&output, 0)?;
    assert_eq!(image.get_pixel(20, 20).0, [255, 255, 255, 255]);
    assert_eq!(session.visibility(id), Some(Visibility::Visible));
    Ok(())
}
