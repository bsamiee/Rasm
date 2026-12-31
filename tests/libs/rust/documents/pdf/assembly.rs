use core::panic::Location;
use core::{assert_matches, iter};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use hayro_syntax::object::dict::keys::{ACRO_FORM, ANNOTS, DEST, FIELDS, K, NUMS, PARENT_TREE, PARENT_TREE_NEXT_KEY, STRUCT_PARENTS, STRUCT_TREE_ROOT};
use kurbo::{Rect, Size};
use lopdf::{Dictionary, Object, dictionary, text_string};
use nonempty_collections::{NEVec, nev};
use pdf_writer::types::{AnnotationType, FieldType, Quadding, StructRole};
use pdf_writer::writers::{Form, StructTreeRoot};
use pdf_writer::{Finish as _, Name, Pdf, Ref, Str, TextStr};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert_eq, property_test};
use rasm_drawing::Visibility;
use rasm_drawing::pages::{Destination, Layer, Link, Page};
use rasm_pdf::attachments::{self, Embedding};
use rasm_pdf::authoring::author;
use rasm_pdf::editing::assembly::{Part, assemble, split};
use rasm_pdf::layers::groups;
use rasm_pdf::proofs::Renderer;
use rasm_pdf::{Document, PdfError, Subject, conformance, metadata};
use xmp_writer::XmpWriter;

use crate::errors::Failure;
use crate::fixtures::{RAW_SIZE, base_options, filled_layer, optional_content, raster, raw_pages, raw_pdf, simple_page, text_widget};

// --- [FIXTURES] ------------------------------------------------------------------------

fn colored_doc(colors: impl IntoIterator<Item = [f32; 3]>, layer_name: &str, visibility: Visibility) -> Result<Document, Failure> {
    let name: Arc<str> = Arc::from(layer_name);
    let pages = colors
        .into_iter()
        .map(|rgb| {
            let layer = Layer { print: visibility, view: visibility, ..filled_layer(name.clone(), [(Rect::new(10.0, 10.0, 70.0, 70.0), rgb)])? };
            simple_page(Size::new(100.0, 100.0), vec![layer])
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(author(NEVec::try_from_vec(pages).ok_or(Location::caller())?, base_options()?)?)
}

fn tagged_document(size: [f32; 2], paint: &[u8], layer: Option<&str>, field: &str, kids: impl FnOnce(&mut StructTreeRoot<'_>, Ref)) -> Result<Document, Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let widget = ids.bump();
    let group = layer.map(|label| optional_content(&mut pdf, &mut ids, [(label, Visibility::Visible)]));
    let content = [b"/P << /MCID 0 >> BDC\n".as_slice(), paint, b"\nEMC"].concat();
    let (tree, [page]) = raw_pages(&mut pdf, &mut ids, size, [&content], |_, page| {
        page.annotations([widget]).struct_parents(0);
        group.iter().for_each(|&(_, [id])| {
            page.resources().insert(Name(b"Properties")).dict().pair(Name(b"Layer"), id);
        });
    })?;

    let [root, child, parents, form] = core::array::from_fn(|_| ids.bump());
    let mut element = pdf.struct_element(child);
    element.kind(StructRole::P).parent(root).page(page).pair(Name(K), 0);
    element.finish();
    let mut tree_root = pdf.indirect(root).start::<StructTreeRoot<'_>>();
    kids(&mut tree_root, child);
    tree_root.pair(Name(PARENT_TREE), parents);
    tree_root.parent_tree_next_key(1);
    tree_root.finish();
    let mut parent_dict = pdf.indirect(parents).dict();
    let mut numbers = parent_dict.insert(Name(NUMS)).array();
    numbers.item(0).push().array().item(child);
    numbers.finish();
    parent_dict.finish();

    text_widget(&mut pdf, widget, page, field, "initial", pdf_writer::Rect::new(10.0, 10.0, 80.0, 30.0));
    pdf.indirect(form).start::<Form<'_>>().fields([widget]).pair(Name(b"NeedAppearances"), true);

    let mut catalog = pdf.catalog(ids.bump());
    catalog.pages(tree).pair(Name(STRUCT_TREE_ROOT), root).pair(Name(ACRO_FORM), form);
    group.iter().for_each(|(properties, _)| {
        catalog.pair(Name(b"OCProperties"), *properties);
    });
    catalog.finish();
    Ok(Document::new(pdf.finish(), None)?)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [NAVIGATION]

#[test]
fn assemble_resolves_legacy_named_link_to_selected_page() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [link, destinations] = core::array::from_fn(|_| ids.bump());
    let (tree, [_, target]) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b"", b""], |index, page| {
        [Some(link), None][index].iter().copied().for_each(|link| {
            page.annotations([link]);
        });
    })?;
    let home = Name(b"Home");
    pdf.destinations(destinations).insert(home).page(target).fit();
    pdf.annotation(link).subtype(AnnotationType::Link).rect(pdf_writer::Rect::new(0.0, 0.0, 20.0, 20.0)).pair(Name(DEST), home);
    pdf.catalog(ids.bump()).pages(tree).destinations(destinations);
    let with_named = Document::new(pdf.finish(), None)?;
    let reassembled = assemble(nev![Part { document: with_named, pages: Some(nev![1, 0]) }], "rasm-test")?;
    let check = reassembled.structure()?;
    let reordered = check.page_iter().collect::<Vec<_>>();
    let [destination, source] = reordered.as_array::<2>().ok_or(Location::caller())?;
    let check_annots = check.get_page_annotations(*source)?;
    let [rewritten] = check_annots.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(rewritten.get(DEST)?.as_array()?, &[Object::Reference(*destination), Object::from("Fit")]);
    Ok(())
}

#[test]
fn split_remaps_additional_actions_on_the_catalog_and_each_page_copy() -> Result<(), Failure> {
    let source = raw_pdf([b"", b""])?;
    let local = |page| vec![Object::Reference(page), Object::from("Fit")];
    let uri = dictionary! { "S" => "URI", "URI" => text_string("https://example.com/reference") };
    let (original, ()) = source.rewrite(|input| {
        let sheets = input.page_iter().collect::<Vec<_>>();
        let &[excluded, kept] = sheets.as_array::<2>().ok_or(lopdf::Error::PageNumberNotFound(2))?;
        let named = input.try_add_object(dictionary! { "S" => "GoTo", "D" => "Kept" })?;
        let mut outside = dictionary! { "S" => "GoTo", "D" => local(excluded) };
        input.get_dictionary_mut(kept)?.set(b"AA", dictionary! { "O" => named, "C" => outside.clone() });
        outside.set(b"Next", uri.clone());
        let root = input.catalog_mut()?;
        root.set(b"Dests", dictionary! { "Kept" => local(kept) });
        root.set(b"AA", dictionary! { "WC" => outside, "WS" => named });
        Ok(())
    })?;
    let parts = split(&original, [nev![1, 1]], "rasm-test")?;
    let [result] = parts.as_array::<1>().ok_or(Location::caller())?;
    let structure = result.structure()?;
    let pages = structure.page_iter().collect::<Vec<_>>();
    let target = *pages.first().ok_or(Location::caller())?;
    let catalog = structure.catalog()?.get_deref(b"AA", structure)?.as_dict()?;
    assert_eq!(catalog.get_deref(b"WC", structure)?.as_dict()?, &uri);
    assert_eq!(catalog.get_deref(b"WS", structure)?.as_dict()?.get(b"D")?.as_array()?, &local(target));
    let shared = catalog.get(b"WS")?.as_reference()?;
    pages.into_iter().try_for_each(|page| {
        let actions = structure.get_dictionary(page)?.get_deref(b"AA", structure)?.as_dict()?;
        assert!(!actions.has(b"C"));
        assert_eq!(actions.get(b"O")?.as_reference()?, shared);
        assert_eq!(actions.get_deref(b"O", structure)?.as_dict()?.get(b"D")?.as_array()?, &local(target));
        Ok(())
    })
}

#[test]
fn assemble_refuses_a_name_tree_with_an_unpaired_key() -> Result<(), Failure> {
    let original = raw_pdf([b""])?;
    let mut structure = original.structure()?.clone();
    let names = vec![text_string("Missing target")];
    structure.catalog_mut()?.set(b"Names", dictionary! { "Dests" => dictionary! { "Names" => names } });
    let mut bytes = Vec::new();
    structure.save_to(&mut bytes)?;
    let document = Document::new(bytes, None)?;
    assert_matches!(assemble(nev![Part { document, pages: None }], "rasm-test"), Err(PdfError::Structure(lopdf::Error::Parse(lopdf::ParseError::EndOfInput))));
    Ok(())
}

#[test]
fn assemble_relocates_named_destinations_in_indirect_name_tree_arrays() -> Result<(), Failure> {
    let original = raw_pdf([b"", b""])?;
    let names = ["Detail", "資料"].map(text_string);
    let (document, ()) = original.rewrite(|source| {
        let pages = source.page_iter().collect::<Vec<_>>();
        let entries = iter::zip(&names, pages)
            .map(|(name, page)| {
                let key = source.try_add_object(name.clone())?;
                let target = source.try_add_object(vec![Object::Reference(page), Object::from("Fit")])?;
                Ok::<_, lopdf::Error>([Object::Reference(key), Object::Reference(target)])
            })
            .collect::<Result<Vec<_>, _>>()?;
        let values = source.try_add_object(entries.into_iter().flatten().collect::<Vec<_>>())?;
        let leaf = source.try_add_object(dictionary! { "Names" => values, "Limits" => names.to_vec() })?;
        let children = source.try_add_object(vec![Object::Reference(leaf)])?;
        source.catalog_mut()?.set(b"Names", dictionary! { "Dests" => dictionary! { "Kids" => children } });
        Ok(())
    })?;
    let merged = assemble(nev![Part { document, pages: Some(nev![1, 0]) }], "review")?;
    let source = merged.structure()?;
    let pages = source.page_iter().collect::<Vec<_>>();
    assert_eq!(pages.len(), names.len());
    let pairs = source.catalog()?.get_deref(b"Names", source)?.as_dict()?.get_deref(b"Dests", source)?.as_dict()?.get(b"Names")?.as_array()?;
    assert_eq!(pairs.len(), 4);
    iter::zip(pairs.as_chunks::<2>().0, iter::zip(&names, pages.into_iter().rev())).try_for_each(|([name, target], (expected, page))| {
        assert_eq!(name.as_str()?, expected.as_str()?);
        assert_eq!(source.dereference(target)?.1.as_array()?[0].as_reference()?, page);
        Ok(())
    })
}

#[test]
fn assemble_refuses_a_name_tree_that_reuses_a_leaf() -> Result<(), Failure> {
    let original = raw_pdf([b""])?;
    let (document, ()) = original.rewrite(|source| {
        let leaf = source.try_add_object(dictionary! { "Names" => vec![text_string("item"), text_string("value")] })?;
        source.catalog_mut()?.set(b"Names", dictionary! { "Auxiliary" => dictionary! { "Kids" => vec![Object::Reference(leaf); 2] } });
        Ok(())
    })?;
    assert_matches!(assemble(nev![Part { document, pages: None }], "review"), Err(PdfError::Structure(lopdf::Error::ReferenceCycle(_))));
    Ok(())
}

#[test]
fn assemble_preserves_bookmark_view_style_closed_state_and_external_action() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [root, parent, child_id, destinations, link_id, tags, tag] = core::array::from_fn(|_| ids.bump());
    let (tree, [excluded, kept]) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b"", b""], |index, page| {
        (index == 1).then(|| {
            page.annotations([link_id]);
        });
    })?;
    let view = Name(b"Detail");
    pdf.destinations(destinations).insert(view).page(kept).xyz(24.0, 42.0, Some(2.0));
    pdf.outline(root).first(parent).last(parent).count(1);
    let mut first = pdf.outline_item(parent);
    first.title(TextStr("Detail")).parent(root).first(child_id).last(child_id).count(-1).color_rgb(0.25, 0.5, 1.0).dest_name(view);
    first.finish();
    let mut reference = pdf.outline_item(child_id);
    reference.title(TextStr("Reference")).parent(parent).pair(Name(b"SE"), tag).insert(Name(b"A")).dict().pair(Name(b"S"), Name(b"URI")).pair(Name(b"URI"), Str(b"https://example.com/reference"));
    reference.finish();
    pdf.struct_element(tag).kind(StructRole::P).parent(tags).page(excluded);
    pdf.indirect(tags).start::<StructTreeRoot<'_>>().child(tag);
    let mut annotation = pdf.annotation(link_id);
    annotation.subtype(AnnotationType::Link).rect(pdf_writer::Rect::new(0.0, 0.0, 25.0, 25.0)).page(kept);
    let mut jump = annotation.insert(Name(b"A")).dict();
    jump.pair(Name(b"S"), Name(b"GoTo")).insert(Name(b"D")).array().item(excluded).item(Name(b"Fit"));
    jump.insert(Name(b"Next")).dict().pair(Name(b"S"), Name(b"URI")).pair(Name(b"URI"), Str(b"https://example.com/reference"));
    jump.finish();
    annotation.finish();
    pdf.catalog(ids.bump()).pages(tree).outlines(root).destinations(destinations).pair(Name(STRUCT_TREE_ROOT), tags).insert(Name(b"OpenAction")).array().item(excluded).item(Name(b"Fit"));

    let original = Document::new(pdf.finish(), None)?;
    let selected = split(&original, [nev![1]], "rasm-test")?;
    let [selected] = selected.as_array::<1>().ok_or(Location::caller())?;
    let structure = selected.structure()?;
    let catalog = structure.catalog()?;
    let page = structure.page_iter().next().ok_or(Location::caller())?;
    assert!(!catalog.has(b"OpenAction"));
    let outline = catalog.get_deref(b"Outlines", structure)?.as_dict()?;
    assert_eq!(outline.get(b"Count")?.as_i64()?, 1);
    let item = outline.get_deref(b"First", structure)?.as_dict()?;
    assert_eq!(item.get(b"Count")?.as_i64()?, -1);
    assert_eq!(item.get(b"C")?.as_array()?.iter().map(Object::as_float).collect::<Result<Vec<_>, _>>()?, [0.25, 0.5, 1.0]);
    let destination = item.get_deref(DEST, structure)?.as_array()?;
    assert_eq!(destination[0].as_reference()?, page);
    assert_eq!(destination[1].as_name()?, b"XYZ");
    assert_eq!(destination[2..].iter().map(Object::as_float).collect::<Result<Vec<_>, _>>()?, [24.0, 42.0, 2.0]);
    let child = item.get_deref(b"First", structure)?.as_dict()?;
    assert!(!child.has(b"SE"));
    assert!(!catalog.has(STRUCT_TREE_ROOT));
    let action = child.get_deref(b"A", structure)?.as_dict()?;
    assert_eq!(action.get(b"S")?.as_name()?, b"URI");
    assert_eq!(action.get(b"URI")?.as_str()?, b"https://example.com/reference");
    let annotations = structure.get_page_annotations(page)?;
    let [link] = annotations.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(link.get_deref(b"A", structure)?.as_dict()?, action);
    Ok(())
}

// --- [ATTACHMENTS]

#[test]
fn assemble_keeps_duplicate_attachment_names_reachable_through_distinct_aliases() -> Result<(), Failure> {
    let make = |payload: &[u8], names| {
        let document = raw_pdf([b""])?;
        Ok::<_, Failure>(attachments::add(&document, [Embedding {
            filename: "資料.txt",
            bytes: payload.to_vec(),
            names,
            associated_with: &[rasm_pdf::Scope::Document],
            relationship: Some(b"Source"),
            ..
        }])?)
    };
    let names: &[&str] = &["資料"];
    let utf8 = ["\u{feff}", names[0]].concat().into_bytes();
    let (left, ()) = make(b"first", names)?.rewrite(|source| {
        let entries = source.catalog_mut()?.get_mut(b"Names")?.as_dict_mut()?.get_mut(b"EmbeddedFiles")?.as_dict_mut()?.get_mut(b"Names")?.as_array_mut()?;
        entries[0] = Object::string_literal(utf8.clone());
        Ok(())
    })?;
    let right = make(b"second", names)?;
    let merged = assemble(nev![Part { document: left, pages: None }, Part { document: right, pages: None }], "rasm-test")?;
    let files = attachments::read(&merged)?;
    let structure = merged.structure()?;
    let root = structure.trailer.get(b"Root")?.as_reference()?;
    let directory = structure.catalog()?.get_deref(b"Names", structure)?.as_dict()?.get_deref(b"EmbeddedFiles", structure)?.as_dict()?;
    assert!(directory.get(b"Names")?.as_array()?.as_chunks::<2>().0.iter().any(|[key, _]| matches!(key, Object::String(raw, _) if raw == &utf8)));
    let aliases = files
        .iter()
        .map(|file| {
            assert_eq!(file.files.first().name.as_deref(), Some("資料.txt"));
            assert!(file.locations.contains(&attachments::Location::Associated { object: root, path: Vec::new(), property: b"AF" }));
            Ok::<_, Failure>((
                file.files.first().bytes()?.into_owned(),
                file.locations
                    .iter()
                    .find_map(|entry| match entry {
                        attachments::Location::Name(name) => Some(name.as_str()),
                        attachments::Location::Associated { .. } | attachments::Location::Annotation { .. } => None,
                    })
                    .ok_or(Location::caller())?,
            ))
        })
        .collect::<Result<BTreeMap<_, _>, _>>()?;
    assert_eq!(aliases, BTreeMap::from([(b"first".to_vec(), "資料"), (b"second".to_vec(), "資料 2")]));
    Ok(())
}

#[test]
fn assemble_keeps_embedded_links_attached_to_their_own_source_file() -> Result<(), Failure> {
    let name = "Annex.pdf";
    let source = |stream| {
        let leaf = raw_pdf([stream])?;
        let root = raw_pdf([b""])?;
        let root = attachments::add(&root, [Embedding { filename: name, bytes: leaf.bytes().to_vec(), names: &[name], .. }])?;
        let mut structure = root.structure()?.clone();
        let page = structure.page_iter().next().ok_or(Location::caller())?;
        let mut action = dictionary! { "S" => "GoToE", "D" => vec![Object::Integer(0), Object::from("Fit")], "T" => dictionary! { "R" => "C", "N" => text_string(name) } };
        let link = |destination| {
            dictionary! {
                "Type" => "Annot", "Subtype" => "Link", "P" => page,
                "Rect" => vec![Object::Integer(0), Object::Integer(0), Object::Integer(20), Object::Integer(20)], "A" => destination,
            }
        };
        let local = structure.try_add_object(link(action.clone()))?;
        action.set(b"F", text_string("External.pdf"));
        let external = structure.try_add_object(link(action))?;
        structure.get_dictionary_mut(page)?.set(ANNOTS, vec![Object::Reference(local), Object::Reference(external)]);
        let mut bytes = Vec::new();
        structure.save_to(&mut bytes)?;
        Ok::<_, Failure>((Document::new(bytes, None)?, leaf))
    };
    let (first, first_file) = source(b"q Q".as_slice())?;
    let (second, second_file) = source(b"0 g".as_slice())?;
    let document = assemble(nev![Part { document: first, pages: None }, Part { document: second, pages: None }], "rasm-test")?;
    let structure = document.structure()?;
    let attachments = attachments::read(&document)?;
    let alias = |link: &Dictionary| {
        let action = link.get_deref(b"A", structure)?.as_dict()?;
        let target = action.get_deref(b"T", structure)?.as_dict()?;
        lopdf::decode_text_string(target.get_deref(b"N", structure)?)
    };
    structure.page_iter().zip([first_file, second_file]).try_for_each(|(page, leaf)| {
        let links = structure.get_page_annotations(page)?;
        let &[local, external] = links.as_array::<2>().ok_or(Location::caller())?;
        assert_eq!(alias(external)?, name);
        let alias = alias(local)?;
        let file = attachments.iter().find(|file| file.locations.iter().any(|location| matches!(location, attachments::Location::Name(key) if key == &alias))).ok_or(Location::caller())?;
        assert_eq!(file.files.first().bytes()?.as_ref(), leaf.bytes());
        Ok(())
    })
}

// --- [METADATA]

#[test]
fn assemble_removes_conformance_identifications_and_keeps_other_metadata() -> Result<(), Failure> {
    let original = raw_pdf([b""])?;
    let archival = ("http://www.aiim.org/pdfa/ns/id/", "part");
    let accessibility = ("http://www.aiim.org/pdfua/ns/id/", "part");
    let unrelated = ("urn:example:documents", "Edition");
    let original = metadata::edit(&original, |metadata| {
        let mut xmp = metadata::Xmp::new(XmpWriter::new())?;
        xmp.set_text(archival, "2")?;
        xmp.set_text((archival.0, "conformance"), "B")?;
        xmp.set_text(accessibility, "1")?;
        xmp.set_text(unrelated, "Reference")?;
        metadata.xmp = Some(xmp);
        metadata.information = Some(dictionary! { b"GTS_PDFXVersion" => text_string("PDF/X-1a:2001"), b"Title" => text_string("Reference") });
        Ok(())
    })?
    .0;
    assert_eq!(conformance::claims(&original)?.collect::<Result<Vec<_>, _>>()?.len(), 3);
    let pieces = split(&original, [nev![0]], "rasm-test")?;
    let [piece] = pieces.as_array::<1>().ok_or(Location::caller())?;
    assert!(conformance::claims(piece)?.next().is_none());
    let output = metadata::read(piece)?;
    let packet = output.xmp.ok_or(Location::caller())?;
    assert_eq!(packet.text(unrelated).next(), Some(Some("Reference")));
    let info = output.information.ok_or(Location::caller())?;
    assert_eq!(info.get(b"Title")?, &text_string("Reference"));
    assert!(!info.has(b"GTS_PDFXVersion"));
    Ok(())
}

// --- [FORMS]

#[test]
fn assemble_keeps_forms_independent_and_rebinds_default_font_resources() -> Result<(), Failure> {
    let source = |font_name, quadding, value| {
        let mut pdf = Pdf::new();
        let mut ids = Ref::new(1);
        let [widget, field, font, form] = core::array::from_fn(|_| ids.bump());
        let (tree, [page]) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b""], |_, page| {
            page.annotations([widget]);
        })?;
        pdf.type1_font(font).base_font(Name(font_name));
        pdf.form_field(field).partial_name(TextStr("Customer")).children([widget]);
        let mut terminal = pdf.form_field(widget);
        terminal.field_type(FieldType::Text).parent(field).partial_name(TextStr("Name")).text_value(TextStr(value));
        terminal.into_annotation().page(page).rect(pdf_writer::Rect::new(10.0, 10.0, 80.0, 30.0));
        pdf.indirect(form)
            .start::<Form<'_>>()
            .fields([field])
            .calculation_order([widget])
            .default_appearance(Str(b"/F1 12 Tf 0 g"))
            .quadding(quadding)
            .default_resources()
            .fonts()
            .pair(Name(b"F1"), font);
        pdf.catalog(ids.bump()).pages(tree).pair(Name(ACRO_FORM), form);
        Ok::<_, Failure>(Document::new(pdf.finish(), None)?)
    };
    let first = source(b"Helvetica", Quadding::Left, "Ada")?;
    let second = source(b"Courier", Quadding::Right, "Bela")?;
    let merged = assemble(nev![Part { document: first, pages: None }, Part { document: second, pages: None }], "rasm-test")?;
    let structure = merged.structure()?;
    let form = structure.catalog()?.get_deref(ACRO_FORM, structure)?.as_dict()?;
    let fonts = form.get_deref(b"DR", structure)?.as_dict()?.get_deref(b"Font", structure)?.as_dict()?;
    let order = form.get_deref(b"CO", structure)?.as_array()?;
    let fields = form.get_deref(FIELDS, structure)?.as_array()?;
    let imported = fields
        .iter()
        .map(|root| {
            let root = structure.dereference(root)?.1.as_dict()?;
            let [child] = root.get_deref(b"Kids", structure)?.as_array()?.as_array::<1>().ok_or(Location::caller())?;
            let widget = structure.dereference(child)?.1.as_dict()?;
            let da = root.get_deref(b"DA", structure)?.as_str()?;
            let appearance = lopdf::content::Content::decode(da)?;
            let font = appearance.operations.iter().find(|operation| operation.operator == "Tf").ok_or(Location::caller())?.operands[0].as_name()?;
            let font = fonts.get_deref(font, structure)?.as_dict()?.get(b"BaseFont")?.as_name()?;
            Ok::<_, Failure>((lopdf::decode_text_string(root.get(b"T")?)?, font, root.get(b"Q")?.as_i64()?, lopdf::decode_text_string(widget.get(b"V")?)?, child.clone()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(imported.iter().map(|(name, font, quadding, value, _)| (name.as_str(), *font, *quadding, value.as_str())).collect::<Vec<_>>(), [
        ("Customer", b"Helvetica".as_slice(), 0, "Ada"),
        ("Customer+2", b"Courier".as_slice(), 2, "Bela"),
    ]);
    assert_eq!(imported.into_iter().map(|(_, _, _, _, child)| child).collect::<Vec<_>>(), *order);
    Ok(())
}

// --- [STRUCTURE]

#[test]
fn assemble_shifts_struct_tree_parent_keys_and_merges_acroform_fields() -> Result<(), Failure> {
    let doc_a = tagged_document(RAW_SIZE, b"BT /F1 12 Tf 20 80 Td (alpha) Tj ET", None, "AlphaField", |root, child| {
        root.child(child);
    })?;
    let doc_b = tagged_document(RAW_SIZE, b"BT /F1 12 Tf 20 80 Td (beta) Tj ET", None, "BetaField", |root, child| {
        root.children().item(child);
    })?;

    let merged = assemble(nev![Part { document: doc_a, pages: None }, Part { document: doc_b, pages: None }], "rasm-test")?;
    let structure = lopdf::Document::load_mem(merged.bytes())?;
    let catalog = structure.catalog()?;
    let pages = structure.page_iter().collect::<Vec<_>>();

    let form = catalog.get_deref(ACRO_FORM, &structure)?.as_dict()?;
    let fields = form.get(FIELDS)?.as_array()?;
    let field_and_page = fields
        .iter()
        .map(|field| {
            let held = structure.dereference(field)?.1.as_dict()?;
            Ok::<_, lopdf::Error>((lopdf::decode_text_string(held.get(b"T")?)?, held.get(b"P")?.as_reference()?))
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(field_and_page, [("AlphaField".to_owned(), pages[0]), ("BetaField".to_owned(), pages[1])]);

    let (root, struct_root) = structure.dereference(catalog.get(STRUCT_TREE_ROOT)?)?;
    let struct_root = struct_root.as_dict()?;
    let document = struct_root.get(K)?.as_reference()?;
    let root = root.ok_or(Location::caller())?;
    let logical_document = structure.get_dictionary(document)?;
    assert_eq!(logical_document.get(b"S")?.as_name()?, b"Document");
    assert_eq!(logical_document.get(b"P")?.as_reference()?, root);
    let kids = logical_document.get(K)?.as_array()?;
    let children = kids.iter().map(Object::as_reference).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(children.len(), pages.len(), "both singleton and array children must survive assembly");
    let parent_tree = struct_root.get_deref(PARENT_TREE, &structure)?.as_dict()?;
    let nums = parent_tree.get(NUMS)?.as_array()?;
    let page_keys = pages.iter().map(|&page| structure.get_dictionary(page)?.get(STRUCT_PARENTS)?.as_i64()).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(page_keys, [0, 1]);
    assert_eq!(nums, &[Object::Integer(0), Object::Array(vec![children[0].into()]), Object::Integer(1), Object::Array(vec![children[1].into()])]);
    let parents = children
        .iter()
        .map(|&child| {
            let elem = structure.get_dictionary(child)?;
            Ok::<_, lopdf::Error>((elem.get(b"P")?.as_reference()?, elem.get(b"Pg")?.as_reference()?, elem.get(K)?.as_array()?[0].as_i64()?))
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(parents, [(document, pages[0], 0), (document, pages[1], 0)]);
    assert_eq!(struct_root.get(PARENT_TREE_NEXT_KEY)?.as_i64()?, 2);

    let split_first = split(&merged, [nev![1]], "rasm-test")?;
    let [first] = split_first.as_array::<1>().ok_or(Location::caller())?;
    let first_struct = first.structure()?;
    let first_form = first_struct.catalog()?.get_deref(ACRO_FORM, first_struct)?.as_dict()?;
    let first_fields = first_form.get(FIELDS)?.as_array()?;
    let [field] = first_fields.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(lopdf::decode_text_string(first_struct.dereference(field)?.1.as_dict()?.get(b"T")?)?, "BetaField");
    Ok(())
}

#[test]
fn assemble_preserves_tag_roles_classes_and_ids_when_source_names_collide() -> Result<(), Failure> {
    let source = |role: &[u8], scope: &[u8], parent_key, language: &str| {
        let initial = tagged_document(RAW_SIZE, b"", None, language, |root, child| {
            root.child(child);
        })?;
        let mut structure = initial.structure()?.clone();
        let root = structure.catalog()?.get(STRUCT_TREE_ROOT)?.as_reference()?;
        let tag = structure.get_dictionary(root)?.get(K)?.as_reference()?;
        let parent_tree = structure.get_dictionary(root)?.get(PARENT_TREE)?.as_reference()?;
        let sheet = structure.page_iter().next().ok_or(Location::caller())?;
        let marks = structure.try_add_object(dictionary! { "Marked" => true, "UserProperties" => language == "fr", "Suspects" => language == "en" })?;
        structure.catalog_mut()?.set(b"MarkInfo", marks);
        structure.catalog_mut()?.set(b"Lang", text_string(language));
        structure.get_dictionary_mut(sheet)?.set(STRUCT_PARENTS, parent_key);
        structure.get_dictionary_mut(parent_tree)?.set(NUMS, vec![Object::Integer(parent_key), Object::Array(vec![tag.into()])]);
        let elem = structure.get_dictionary_mut(tag)?;
        elem.set(b"S", "Cell");
        elem.set(b"C", "Layout");
        elem.set(b"ID", Object::string_literal("cell"));
        let root = structure.get_dictionary_mut(root)?;
        root.set(b"RoleMap", dictionary! { b"Cell" => Object::Name(role.to_vec()) });
        root.set(b"ClassMap", dictionary! { b"Layout" => dictionary! { b"O" => "Table", b"Scope" => Object::Name(scope.to_vec()) } });
        root.set(PARENT_TREE_NEXT_KEY, parent_key + 1);
        let mut bytes = Vec::new();
        structure.save_to(&mut bytes)?;
        Ok::<_, Failure>(Document::new(bytes, None)?)
    };
    let left = source(b"TH", b"Row", i64::MAX - 1, "en")?;
    let right = source(b"TD", b"Column", 0, "fr")?;
    let merged = assemble(nev![Part { document: left, pages: None }, Part { document: right, pages: None }], "rasm-test")?;
    let structure = merged.structure()?;
    assert!(!structure.catalog()?.has(b"Lang"));
    let marks = structure.catalog()?.get_deref(b"MarkInfo", structure)?.as_dict()?;
    assert_eq!([b"Marked".as_slice(), b"UserProperties", b"Suspects"].try_map(|key| marks.get(key)?.as_bool())?, [true; 3]);
    let root = structure.catalog()?.get_deref(STRUCT_TREE_ROOT, structure)?.as_dict()?;
    let ids = root.get_deref(b"IDTree", structure)?.as_dict()?.get(b"Names")?.as_array()?;
    let roles = root.get_deref(b"RoleMap", structure)?.as_dict()?;
    let classes = root.get_deref(b"ClassMap", structure)?.as_dict()?;
    let children = root.get_deref(K, structure)?.as_dict()?.get(K)?.as_array()?;
    assert_eq!(ids.len(), 4);
    assert_eq!(root.get(PARENT_TREE_NEXT_KEY)?.as_i64()?, 2);
    let semantics = children
        .iter()
        .map(|child| {
            let tag = structure.dereference(child)?.1.as_dict()?;
            let id = tag.get(b"ID")?.as_str()?;
            let [name, _] = ids.as_chunks::<2>().0.iter().find(|[_, target]| target == child).ok_or(lopdf::Error::ObjectIdMismatch)?;
            assert_eq!(name.as_str()?, id);
            let role = roles.get(tag.get(b"S")?.as_name()?)?.as_name()?;
            let class = classes.get(tag.get(b"C")?.as_name()?)?.as_dict()?.get(b"Scope")?.as_name()?;
            let language = lopdf::decode_text_string(tag.get(b"Lang")?)?;
            Ok::<_, lopdf::Error>((role, class, language))
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(semantics.iter().map(|(role, class, language)| (*role, *class, language.as_str())).collect::<Vec<_>>(), [
        (b"TH".as_slice(), b"Row".as_slice(), "en"),
        (b"TD".as_slice(), b"Column".as_slice(), "fr"),
    ]);
    Ok(())
}

#[test]
fn split_keeps_structural_parent_of_an_object_referenced_by_a_tag() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [art, tags, figure, parents] = core::array::from_fn(|_| ids.bump());
    let asset = Name(b"Art");
    let (tree, [page]) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b"/Art Do"], |_, page| {
        page.resources().x_objects().pair(asset, art);
    })?;
    let key = 8;
    pdf.form_xobject(art, b"0 0 20 20 re f").bbox(pdf_writer::Rect::new(0.0, 0.0, 20.0, 20.0)).struct_parent(key);
    let mut tag = pdf.struct_element(figure);
    tag.kind(StructRole::Figure).parent(tags).page(page).insert(Name(K)).dict().pair(Name(b"Type"), Name(b"OBJR")).pair(Name(b"Obj"), art);
    tag.finish();
    let mut root = pdf.indirect(tags).start::<StructTreeRoot<'_>>();
    root.child(figure).parent_tree_next_key(key + 1).pair(Name(PARENT_TREE), parents);
    root.finish();
    pdf.indirect(parents).dict().insert(Name(NUMS)).array().item(key).item(figure);
    pdf.catalog(ids.bump()).pages(tree).pair(Name(STRUCT_TREE_ROOT), tags);
    let original = Document::new(pdf.finish(), None)?;
    let selected = split(&original, [nev![0]], "rasm-test")?;
    let [selected] = selected.as_array::<1>().ok_or(Location::caller())?;
    let structure = selected.structure()?;
    let hierarchy = structure.catalog()?.get_deref(STRUCT_TREE_ROOT, structure)?.as_dict()?;
    let document = hierarchy.get_deref(K, structure)?.as_dict()?;
    let [child] = document.get(K)?.as_array()?.as_array::<1>().ok_or(Location::caller())?;
    let element = structure.dereference(child)?.1.as_dict()?;
    let [reference] = element.get(K)?.as_array()?.as_array::<1>().ok_or(Location::caller())?;
    let stream = reference.as_dict()?.get_deref(b"Obj", structure)?.as_stream()?;
    assert_eq!(stream.dict.get(b"StructParent")?.as_i64()?, 0);
    assert_eq!(hierarchy.get_deref(PARENT_TREE, structure)?.as_dict()?.get(NUMS)?.as_array()?, &[Object::Integer(0), child.clone()]);
    Ok(())
}

// --- [PAGE_SELECTION]

#[test]
fn assemble_duplicates_page_stripping_annots_and_struct_parents_and_merges_layers() -> Result<(), Failure> {
    let doc_a = tagged_document([100.0; 2], b"/OC /Layer BDC 0.9 0.1 0.1 rg 10 30 60 60 re f EMC", Some("LayerA"), "FieldA", |root, child| {
        root.child(child);
    })?;
    let doc_b = colored_doc([[0.1, 0.1, 0.9]], "LayerB", Visibility::Hidden)?;

    let merged = assemble(nev![Part { document: doc_a, pages: Some(nev![0, 0]) }, Part { document: doc_b, pages: None },], "rasm-test")?;
    assert_eq!(merged.page_count(), 3);

    let structure = lopdf::Document::load_mem(merged.bytes())?;
    let sheets = structure.page_iter().collect::<Vec<_>>();
    assert_eq!(sheets.len(), 3);
    let original = structure.get_dictionary(sheets[0])?;
    assert_eq!(original.get(ANNOTS)?.as_array()?.len(), 1);
    assert_eq!(original.get(STRUCT_PARENTS)?.as_i64()?, 0);
    assert!(!structure.get_dictionary(sheets[1])?.has(ANNOTS), "duplicate page strips /Annots");
    assert!(!structure.get_dictionary(sheets[1])?.has(STRUCT_PARENTS), "duplicate page strips /StructParents");

    let mut renderer = Renderer::new(&merged, &raster(36.0)?)?;
    assert_eq!(renderer.render(0, None)?.image, renderer.render(1, None)?.image);

    let merged_groups = groups(&merged)?;
    let names = merged_groups.iter().map(|(_, group)| (group.name.as_ref(), group.view == Visibility::Visible, group.print == Visibility::Visible)).collect::<BTreeSet<_>>();
    assert_eq!(names, BTreeSet::from([("LayerA", true, true), ("LayerB", false, false)]));
    Ok(())
}

#[test]
fn split_drops_links_targeting_excluded_pages_and_keeps_internal_links() -> Result<(), Failure> {
    let page_0 = Page {
        links: vec![Link { area: Rect::new(10.0, 10.0, 40.0, 40.0), destination: Destination::Page { index: 1, area: None } }],
        ..simple_page(Size::new(100.0, 100.0), vec![filled_layer("L".into(), [(Rect::new(10.0, 10.0, 40.0, 40.0), [0.2, 0.5, 0.8])])?])?
    };
    let page_1 = simple_page(Size::new(100.0, 100.0), vec![filled_layer("L".into(), [(Rect::new(50.0, 50.0, 90.0, 90.0), [0.8, 0.2, 0.2])])?])?;
    let source = author(&[page_0, page_1], base_options()?)?;

    let parts = split(&source, [nev![0], nev![1, 0]], "rasm-test")?;
    assert_eq!(parts.len(), 2);

    let [first, both] = parts.as_array::<2>().ok_or(Location::caller())?;

    let first_only = first.structure()?;
    let p0_only = first_only.page_iter().next().ok_or(Location::caller())?;
    assert_matches!(first_only.get_page_annotations(p0_only)?.as_slice(), [], "link to excluded page 1");

    let both = both.structure()?;
    let pages = both.page_iter().collect::<Vec<_>>();
    let [target, p0_both] = pages.as_array::<2>().ok_or(Location::caller())?;
    let retained_both = both.get_page_annotations(*p0_both)?;
    let [link_dict] = retained_both.as_array::<1>().ok_or(Location::caller())?;
    let destination = match link_dict.get(DEST) {
        Err(lopdf::Error::DictKey(_)) => link_dict.get_deref(b"A", both)?.as_dict()?.get(b"D"),
        result => result,
    }?;
    let explicit = both.dereference(destination)?.1.as_array()?;
    assert_eq!(explicit[0].as_reference()?, *target, "link must target original page 1 now at position 0");
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(8))]
fn split_of_assemble_round_trips_page_counts_and_renders_identically(
    #[strategy = 1..=3_usize] left_pages: usize,
    #[strategy = 1..=3_usize] right_count: usize,
) -> proptest::test_runner::TestCaseResult {
    let intensities = [0.2, 0.4, 0.6];
    let left_doc = colored_doc(intensities.into_iter().take(left_pages).map(|red| [red, 0.1, 0.8]), "Left", Visibility::Visible)?;
    let right_doc = colored_doc(intensities.into_iter().take(right_count).map(|blue| [0.1, 0.8, blue]), "Right", Visibility::Visible)?;

    let merged = assemble(nev![Part { document: left_doc.clone(), pages: None }, Part { document: right_doc.clone(), pages: None }], "rasm-test")?;
    prop_assert_eq!(merged.page_count(), left_pages + right_count);

    let left_sel = NEVec::try_from_vec((0..left_pages).collect()).ok_or_else(|| TestCaseError::fail("empty left"))?;
    let right_sel = NEVec::try_from_vec((left_pages..(left_pages + right_count)).collect()).ok_or_else(|| TestCaseError::fail("empty right"))?;
    let pieces = split(&merged, [left_sel, right_sel], "rasm-test")?;
    prop_assert_eq!(pieces[0].page_count(), left_pages);
    prop_assert_eq!(pieces[1].page_count(), right_count);

    let raster = raster(36.0)?;
    [(&left_doc, &pieces[0], left_pages), (&right_doc, &pieces[1], right_count)].into_iter().try_for_each(|(original, part, count)| {
        let mut original = Renderer::new(original, &raster)?;
        let mut part = Renderer::new(part, &raster)?;
        (0..count).try_for_each(|index| {
            prop_assert_eq!(original.render(index, None)?.image, part.render(index, None)?.image);
            Ok(())
        })
    })
}

#[test]
fn assemble_and_split_refuse_out_of_bounds_page_indices() -> Result<(), Failure> {
    let doc = colored_doc([[0.4, 0.4, 0.4]], "L", Visibility::Visible)?;
    assert_matches!(
        assemble(nev![Part { document: doc.clone(), pages: Some(nev![2]) }], "rasm-test"),
        Err(PdfError::Refused(errors)) if matches!(errors.first(), (Subject::Part(0), PdfError::Refused(inner)) if matches!(inner.first(), (Subject::Page(2), PdfError::Page { index: 2, count: 1 })))
    );
    assert_matches!(
        split(&doc, [nev![5]], "rasm-test"),
        Err(PdfError::Refused(errors)) if matches!(errors.first(), (Subject::Part(0), PdfError::Refused(inner)) if matches!(inner.first(), (Subject::Page(5), PdfError::Page { index: 5, count: 1 })))
    );

    Ok(())
}
