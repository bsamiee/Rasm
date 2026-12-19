use core::assert_matches;
use core::panic::Location;
use std::collections::BTreeSet;
use std::sync::Arc;

use krilla::configure::Archival;
use kurbo::{Rect, Shape as _, Size};
use nonempty_collections::nev;
use rasm_drawing::pages::Layer;
use rasm_drawing::{Element, Visibility};
use rasm_pdf::authoring::author;
use rasm_pdf::authoring::standards::Standards;
use rasm_pdf::extraction::paths;
use rasm_pdf::layers::{Group, groups, set};
use rasm_pdf::{PdfError, Refusal};
use rstest::rstest;

use crate::errors::Failure;
use crate::fixtures::{TOLERANCE, base_options, rect_fill, simple_page};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::shown(Visibility::Visible, Visibility::Visible, false)]
#[case::screen_only(Visibility::Hidden, Visibility::Visible, true)]
#[case::print_only(Visibility::Visible, Visibility::Hidden, true)]
#[case::hidden(Visibility::Hidden, Visibility::Hidden, false)]
fn layer_visibility_writes_default_configuration_and_usage(#[case] print: Visibility, #[case] view: Visibility, #[case] distinct: bool) -> Result<(), Failure> {
    let page = simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("Walls"), print, view, elements: vec![rect_fill(Rect::new(5.0, 5.0, 40.0, 40.0), [0.1, 0.1, 0.1])?], .. }])?;
    let pdf = author(nev![page], &base_options()?)?;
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
    assert_eq!(config.has(b"AS"), distinct);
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
fn updating_one_layer_preserves_other_group_and_refuses_unknown_id() -> Result<(), Failure> {
    let page = simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("Walls"), elements: vec![rect_fill(Rect::new(5.0, 5.0, 40.0, 40.0), [0.1, 0.1, 0.1])?], .. }, Layer {
        name: Arc::from("Guides"),
        print: Visibility::Hidden,
        elements: vec![rect_fill(Rect::new(60.0, 20.0, 90.0, 90.0), [0.1, 0.3, 0.7])?],
        ..
    }])?;
    let doc = author(nev![page], &base_options()?)?;
    let found = groups(&doc)?;
    let [(walls, _), (guides, _)] = found.as_array::<2>().ok_or(Location::caller())?;
    let updated = Group { name: Arc::from("Construction"), print: Visibility::Visible, view: Visibility::Hidden };
    let changed = set(&doc, "rasm-test", [(*walls, updated.clone())])?;
    assert_eq!(groups(&changed)?, vec![(*walls, updated), (*guides, Group { name: Arc::from("Guides"), print: Visibility::Hidden, view: Visibility::Visible })]);

    assert_matches!(set(&doc, "rasm-test", [((9999, 0), Group { name: Arc::from("Ghost"), print: Visibility::Visible, view: Visibility::Visible })]), Err(PdfError::Group((9999, 0))));
    Ok(())
}

#[test]
fn pdfa2b_forbids_disagreeing_print_and_view_usage() -> Result<(), Failure> {
    let page = simple_page(Size::new(100.0, 100.0), vec![Layer {
        name: Arc::from("Split"),
        print: Visibility::Hidden,
        view: Visibility::Visible,
        elements: vec![rect_fill(Rect::new(5.0, 5.0, 20.0, 20.0), [0.0, 0.0, 0.0])?],
        ..
    }])?;
    let options = rasm_pdf::authoring::Options { standards: Standards { archival: Some(Archival::A2_B), .. }, ..base_options()? };
    assert_matches!(author(nev![page], &options), Err(PdfError::Named { name, refusal: Refusal::Usage }) if name.as_ref() == "Split");
    Ok(())
}

#[rstest]
#[case::first(0)]
#[case::middle(1)]
fn empty_layer_does_not_shift_content_associations(#[case] insertion: usize) -> Result<(), Failure> {
    let mut layers = vec![Layer { name: Arc::from("Walls"), elements: vec![rect_fill(Rect::new(10.0, 12.0, 50.0, 39.0), [0.2, 0.5, 0.2])?], .. }, Layer {
        name: Arc::from("Doors"),
        elements: vec![rect_fill(Rect::new(70.0, 60.0, 92.0, 87.0), [0.8, 0.1, 0.5])?],
        ..
    }];
    layers.insert(insertion, Layer { name: Arc::from("Empty"), elements: Vec::new(), .. });
    let pdf = author(nev![simple_page(Size::new(100.0, 100.0), layers)?], &base_options()?)?;
    let found = groups(&pdf)?.into_iter().map(|(_, group)| group.name).collect::<BTreeSet<_>>();
    assert_eq!(found, ["Walls", "Doors", "Empty"].into_iter().map(Arc::<str>::from).collect::<BTreeSet<_>>());
    let extracted = paths(&pdf, [0], None, TOLERANCE)?;
    let page = extracted.first().ok_or(Location::caller())?;
    let actual = page
        .layers
        .iter()
        .flat_map(|layer| {
            layer.elements.iter().filter_map(|element| match element {
                Element::Fill { region, .. } => Some((layer.name.as_ref(), region.bounding_box())),
                Element::Stroke { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
            })
        })
        .collect::<Vec<_>>();
    assert_eq!(actual, vec![("Walls", Rect::new(10.0, 12.0, 50.0, 39.0)), ("Doors", Rect::new(70.0, 60.0, 92.0, 87.0))]);
    assert_eq!(page.elements, vec![]);
    Ok(())
}
