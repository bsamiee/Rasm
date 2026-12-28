use core::assert_matches;
use core::panic::Location;

use lopdf::{Object, dictionary};
use nonempty_collections::nev;
use pdf_oxide::optional_content::OcOrderItem;
use pdf_writer::{Name, Pdf, Ref};
use rasm_drawing::Visibility;
use rasm_pdf::editing::assembly::{Part, assemble, split};
use rasm_pdf::layers::{Event, Session};
use rasm_pdf::proofs::Renderer;
use rasm_pdf::{Document, PdfError};

use crate::errors::Failure;
use crate::fixtures::{RAW_SIZE, optional_content, raster, raw_pages};

// --- [FIXTURES] ------------------------------------------------------------------------

fn configured() -> Result<Document, Failure> {
    let mut pdf = Pdf::new();
    pdf.set_version(2, 0);
    let mut ids = Ref::new(1);
    let (oc, [unused, primary, secondary]) = optional_content(&mut pdf, &mut ids, [("Omitted", Visibility::Hidden), ("Variant", Visibility::Visible), ("Variant", Visibility::Hidden)]);
    let (tree, _) = raw_pages(
        &mut pdf,
        &mut ids,
        RAW_SIZE,
        [b"/OC /Omitted BDC 0 0 1 rg 10 50 40 40 re f EMC".as_slice(), b"/OC /Primary BDC 1 0 0 rg 10 50 40 40 re f EMC /OC /Alternate BDC 0 1 0 rg 70 50 40 40 re f EMC".as_slice()],
        |index, page| {
            let mut resources = page.resources();
            let mut properties = resources.insert(Name(b"Properties")).dict();
            match index {
                0 => {
                    properties.pair(Name(b"Omitted"), unused);
                }
                _ => {
                    properties.pair(Name(b"Primary"), primary).pair(Name(b"Alternate"), secondary);
                }
            }
        },
    )?;
    pdf.catalog(ids.bump()).pages(tree).pair(Name(b"OCProperties"), oc);
    let document = Document::new(pdf.finish(), None)?;
    let (configured, ()) = document.rewrite(|structure| {
        let catalogue = structure.get_dictionary_mut((u32::try_from(oc.get()).map_err(lopdf::Error::from)?, 0))?;
        let [omitted, show, alternate] = catalogue.get(b"OCGs")?.as_array()?.as_array::<3>().ok_or(lopdf::Error::ObjectIdMismatch)?.clone();
        let default = catalogue.get_mut(b"D")?.as_dict_mut()?;
        default.set(b"Order", vec![omitted.clone(), show.clone(), alternate.clone()]);
        default.set(b"RBGroups", vec![Object::Array(vec![show.clone(), alternate.clone()])]);
        let config = dictionary! {
            "Name" => lopdf::text_string("Cutover"),
            "ON" => vec![alternate.clone()],
            "OFF" => vec![show.clone(), omitted.clone()],
            "Locked" => vec![alternate.clone(), omitted.clone()],
            "RBGroups" => vec![Object::Array(vec![show.clone(), alternate.clone(), omitted.clone()])],
            "Order" => vec![Object::Array(vec![lopdf::text_string("Compare"), show, alternate, omitted])],
        };
        let inherited = dictionary! { "Name" => lopdf::text_string("Inherited") };
        catalogue.set(b"Configs", vec![Object::Dictionary(config), Object::Dictionary(inherited)]);
        Ok(())
    })?;
    Ok(configured)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn a_nested_visibility_expression_uses_reference_identity_and_leaves_the_source_intact() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    pdf.set_version(2, 0);
    let mut ids = Ref::new(1);
    let (optional, [left, right]) = optional_content(&mut pdf, &mut ids, [("Display", Visibility::Visible); 2]);
    let membership = ids.bump();
    let mut member = pdf.indirect(membership).dict();
    member.pair(Name(b"Type"), Name(b"OCMD")).pair(Name(b"P"), Name(b"AnyOn"));
    member.insert(Name(b"OCGs")).array().items([left, right]);
    let mut expression = member.insert(Name(b"VE")).array();
    expression.item(Name(b"And")).item(left);
    expression.push().array().item(Name(b"Not")).item(right);
    drop(expression);
    drop(member);

    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b"/OC /Variant BDC 1 0 0 rg 10 50 40 40 re f EMC"], |_, page| {
        page.resources().insert(Name(b"Properties")).dict().pair(Name(b"Variant"), membership);
    })?;
    pdf.catalog(ids.bump()).pages(tree).pair(Name(b"OCProperties"), optional);
    let document = Document::new(pdf.finish(), None)?;
    let mut variants = Session::new(&document)?.ok_or(Location::caller())?;
    let [first_id, second_id] = variants.inventory.groups.as_array::<2>().ok_or(Location::caller())?.each_ref().map(|group| group.id);
    let both = variants.preview(Event::View)?;
    variants.show(second_id, Visibility::Hidden)?;
    let first = variants.preview(Event::View)?;
    variants.show(first_id, Visibility::Hidden)?;
    let neither = variants.preview(Event::View)?;
    let raster = raster(72.0)?;
    let sample = |projected| -> Result<_, Failure> {
        let image = Renderer::new(projected, &raster)?.render(0, None)?.image;
        Ok(image.get_pixel(30, 30).0)
    };
    assert_eq!([&both, &first, &neither].try_map(sample)?, [[255; 4], [255, 0, 0, 255], [255; 4]]);

    let original = document.structure()?;
    assert_eq!(original.get_dictionary((u32::try_from(membership.get())?, 0))?.get(b"P")?.as_name()?, b"AnyOn");
    assert!(original.get_dictionary((u32::try_from(membership.get())?, 0))?.has(b"VE"));
    Ok(())
}

#[test]
fn page_subset_keeps_named_configurations_and_remaps_only_surviving_controls() -> Result<(), Failure> {
    let document = configured()?;
    let split = split(&document, [nev![1_usize]], "Drawing subset")?;
    let selected = split.first().ok_or(Location::caller())?;
    let mut session = Session::new(selected)?.ok_or(Location::caller())?;
    let [show, alternate] = session.inventory.groups.as_array::<2>().ok_or(Location::caller())?.each_ref().map(|group| group.id);
    assert_eq!([show, alternate].map(|group| session.visibility(group)), [Some(Visibility::Visible), Some(Visibility::Hidden)]);

    let config = session.inventory.configs.first().ok_or(Location::caller())?;
    assert_eq!(config.name.as_deref(), Some("Cutover"));
    assert_eq!(config.on, [alternate]);
    assert_eq!(config.off, [show]);
    assert_eq!(config.locked, [alternate]);
    assert_eq!(config.rb_groups, [vec![show, alternate]]);
    assert_matches!(&config.order, deref!([OcOrderItem::Labeled { label: Some(label), items }]) if label == "Compare" && items == &[OcOrderItem::Group(show), OcOrderItem::Group(alternate)]);

    session.select(1)?;
    assert_eq!([show, alternate].map(|group| session.visibility(group)), [Some(Visibility::Hidden), Some(Visibility::Visible)]);
    assert_matches!(session.show(show, Visibility::Visible), Err(PdfError::Engine(pdf_oxide::Error::InvalidOperation(_))));
    let preview = session.preview(Event::View)?;
    let image = Renderer::new(&preview, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!([30, 90].map(|x| image.get_pixel(x, 30).0), [[255; 4], [0, 255, 0, 255]]);
    Ok(())
}

#[test]
fn colliding_alternates_keep_their_own_buttons_and_leave_other_page_choices_alone() -> Result<(), Failure> {
    let part = Part { document: configured()?, pages: Some(nev![1]) };
    let packet = assemble(nev![&part, &part], "Combined")?;
    let mut session = Session::new(&packet)?.ok_or(Location::caller())?;
    let [left, right, upper, lower] = session.inventory.groups.as_array::<4>().ok_or(Location::caller())?.each_ref().map(|group| group.id);
    let [first, _, second, _] = session.inventory.configs.as_array::<4>().ok_or(Location::caller())?;
    assert_ne!(first.name, second.name);
    assert_eq!(session.inventory.default_config.rb_groups, [vec![left, right], vec![upper, lower]]);
    session.select(1)?;
    assert_eq!([left, right, upper, lower].map(|group| session.visibility(group)), [Visibility::Hidden, Visibility::Visible, Visibility::Visible, Visibility::Hidden].map(Some));
    session.select(3)?;
    assert_eq!([left, right, upper, lower].map(|group| session.visibility(group)), [Visibility::Hidden, Visibility::Visible, Visibility::Hidden, Visibility::Visible].map(Some));
    assert_matches!(session.show(upper, Visibility::Visible), Err(PdfError::Engine(pdf_oxide::Error::InvalidOperation(_))));
    Ok(())
}

#[test]
fn merged_controls_distinguish_cleared_lists_from_inheritance_and_scope_automatic_states() -> Result<(), Failure> {
    let source = configured()?;
    let (drawing, ()) = source.rewrite(|structure| {
        let id = structure.catalog()?.get(b"OCProperties")?.as_reference()?;
        let primary = structure.get_dictionary(id)?.get(b"OCGs")?.as_array()?.get(1).ok_or(lopdf::Error::ObjectIdMismatch)?.as_reference()?;
        structure.get_dictionary_mut(primary)?.set(b"Usage", dictionary! { "View" => dictionary! { "ViewState" => "OFF" } });
        let alternatives = structure.get_dictionary_mut(id)?.get_mut(b"Configs")?.as_array_mut()?;
        let [clear, inherit] = alternatives.as_mut_array::<2>().ok_or(lopdf::Error::ObjectIdMismatch)?;
        [b"Order".as_slice(), b"RBGroups"].into_iter().try_for_each(|key| {
            clear.as_dict_mut()?.set(key, Vec::<Object>::new());
            inherit.as_dict_mut()?.set(key, Object::Null);
            Ok::<_, lopdf::Error>(())
        })?;
        Ok(())
    })?;
    let (proof, ()) = source.rewrite(|structure| {
        let id = structure.catalog()?.get(b"OCProperties")?.as_reference()?;
        let props = structure.get_dictionary_mut(id)?;
        let [_, design, screen] = props.get(b"OCGs")?.as_array()?.as_array::<3>().ok_or(lopdf::Error::ObjectIdMismatch)?.each_ref().try_map(Object::as_reference)?;
        let default = props.get_mut(b"D")?.as_dict_mut()?;
        default.set(b"Intent", "Design");
        default.set(b"Order", Vec::<Object>::new());
        default.remove(b"RBGroups");
        default.set(b"AS", vec![Object::Dictionary(dictionary! { "Event" => "View", "Category" => vec![Object::from("View")] })]);
        structure.get_dictionary_mut(design)?.set(b"Intent", "Design");
        [design, screen].into_iter().try_for_each(|group| {
            structure.get_dictionary_mut(group)?.set(b"Usage", dictionary! { "View" => dictionary! { "ViewState" => "OFF" } });
            Ok::<_, lopdf::Error>(())
        })?;
        Ok(())
    })?;
    let [first, second] = [drawing, proof].map(|document| Part { document, pages: Some(nev![1]) });
    let packet = assemble(nev![&first, &second], "Combined")?;
    let mut session = Session::new(&packet)?.ok_or(Location::caller())?;
    let ids @ [left, right, _, _] = session.inventory.groups.as_array::<4>().ok_or(Location::caller())?.each_ref().map(|group| group.id);
    let [cleared, inherited, ..] = session.inventory.configs.as_array::<4>().ok_or(Location::caller())?;
    assert_eq!(cleared.order.len(), 0);
    assert_eq!(cleared.rb_groups.len(), 0);
    assert_eq!(inherited.order, [OcOrderItem::Group(left), OcOrderItem::Group(right)]);
    assert_eq!(inherited.rb_groups, [vec![left, right]]);
    assert_eq!(ids.map(|id| session.visibility(id)), [Visibility::Visible, Visibility::Hidden, Visibility::Hidden, Visibility::Visible].map(Some));
    session.select(1)?;
    assert_eq!(ids.map(|id| session.visibility(id)), [Visibility::Hidden, Visibility::Visible, Visibility::Hidden, Visibility::Visible].map(Some));
    Ok(())
}

#[test]
fn previewing_an_alternate_leaves_other_alternates_with_their_original_controls() -> Result<(), Failure> {
    let document = configured()?;
    let mut session = Session::new(&document)?.ok_or(Location::caller())?;
    session.select(1)?;
    let [cutover, inherited] = session.inventory.configs.as_array::<2>().ok_or(Location::caller())?;
    assert_ne!(inherited.order, cutover.order);
    assert_ne!(inherited.rb_groups, cutover.rb_groups);
    let projected = session.preview(Event::View)?;
    let reopened = Session::new(&projected)?.ok_or(Location::caller())?;
    let projected_controls = reopened.inventory.configs.get(1).ok_or(Location::caller())?;
    assert_eq!(projected_controls.order, inherited.order);
    assert_eq!(projected_controls.rb_groups, inherited.rb_groups);
    Ok(())
}

#[test]
fn scoped_export_usage_turns_off_only_its_group_and_keeps_view_state() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (oc, [exclude, retain]) = optional_content(&mut pdf, &mut ids, [("Review", Visibility::Visible); 2]);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b"/OC /Left BDC 1 0 0 rg 10 50 40 40 re f EMC /OC /Right BDC 0 1 0 rg 70 50 40 40 re f EMC"], |_, page| {
        page.resources().insert(Name(b"Properties")).dict().pair(Name(b"Left"), exclude).pair(Name(b"Right"), retain);
    })?;
    pdf.catalog(ids.bump()).pages(tree).pair(Name(b"OCProperties"), oc);
    let document = Document::new(pdf.finish(), None)?;
    let [oc, exclude, retain] = [oc, exclude, retain].try_map(|id| u32::try_from(id.get()).map(|id| (id, 0)))?;
    let (document, ()) = document.rewrite(|structure| {
        [exclude, retain].into_iter().try_for_each(|id| {
            structure.get_dictionary_mut(id)?.set(b"Usage", dictionary! { "Export" => dictionary! { "ExportState" => Object::from("OFF") } });
            Ok::<_, lopdf::Error>(())
        })?;
        let props = structure.get_dictionary_mut(oc)?;
        let config = props.get_mut(b"D")?.as_dict_mut()?;
        config.set(b"AS", vec![Object::Dictionary(dictionary! { "Event" => Object::from("Export"), "Category" => vec![Object::from("Export")], "OCGs" => vec![Object::Reference(exclude)] })]);
        Ok(())
    })?;
    let session = Session::new(&document)?.ok_or(Location::caller())?;
    let export = session.preview(Event::Export)?;
    let view = session.preview(Event::View)?;
    let raster = raster(72.0)?;
    let sample = |input| -> Result<_, Failure> {
        let image = Renderer::new(input, &raster)?.render(0, None)?.image;
        Ok([30, 90].map(|x| image.get_pixel(x, 30).0))
    };
    assert_eq!(sample(&export)?, [[255; 4], [0, 255, 0, 255]]);
    assert_eq!(sample(&view)?, [[255, 0, 0, 255], [0, 255, 0, 255]]);
    Ok(())
}
