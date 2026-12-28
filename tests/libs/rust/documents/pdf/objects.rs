use core::assert_matches;
use core::panic::Location;

use kurbo::Size;
use lopdf::{Object, Stream, dictionary, text_string};
use nonempty_collections::nev;
use rasm_pdf::accessibility::{Change, tree};
use rasm_pdf::editing::assembly::{Part, assemble, split};
use rasm_pdf::placement::Placement;
use rasm_pdf::prepress::{Sheet, impose};
use rasm_pdf::{Document, PdfError, attachments, navigation};

use crate::errors::Failure;
use crate::fixtures::{RAW_SIZE, raw_pdf};

// --- [FIXTURES] ------------------------------------------------------------------------

fn inherited_page() -> Result<(Document, Vec<Object>), Failure> {
    let original = raw_pdf([b"BT /F1 12 Tf 20 30 Td (Inherited font) Tj ET"])?;
    Ok(original.rewrite(|structure| {
        let id = structure.page_iter().next().ok_or(lopdf::Error::PageNumberNotFound(1))?;
        let parent = structure.get_dictionary(id)?.get(b"Parent")?.as_reference()?;
        let null = structure.try_add_object(Object::Null)?;
        let crop = [5, 9, 185, 89].map(Object::from).to_vec();
        let parent = structure.get_dictionary_mut(parent)?;
        parent.set(b"CropBox", crop.clone());
        parent.set(b"Rotate", 90);
        let page = structure.get_dictionary_mut(id)?;
        [b"Resources".as_slice(), b"CropBox", b"Rotate"].into_iter().for_each(|key| page.set(key, null));
        Ok(crop)
    })?)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn split_inherits_properties_past_indirect_null_entries() -> Result<(), Failure> {
    let (source, crop) = inherited_page()?;
    let parts = split(&source, [nev![0]], "review")?;
    let [split] = parts.as_array::<1>().ok_or(Location::caller())?;
    let structure = split.structure()?;
    let id = structure.page_iter().next().ok_or(Location::caller())?;
    let page = structure.get_dictionary(id)?;
    assert_eq!(page.get_deref(b"CropBox", structure)?.as_array()?, &crop);
    assert_eq!(page.get_deref(b"Rotate", structure)?.as_i64()?, 90);
    let resources = page.get_deref(b"Resources", structure)?.as_dict()?;
    let font = resources.get_deref(b"Font", structure)?.as_dict()?.get_deref(b"F1", structure)?.as_dict()?;
    assert_eq!(font.get(b"BaseFont")?.as_name()?, b"Helvetica");
    Ok(())
}

#[test]
fn imposition_inherits_resources_past_an_indirect_null_entry() -> Result<(), Failure> {
    let (source, _) = inherited_page()?;
    let [width, height] = RAW_SIZE.map(f64::from);
    let destination = impose(&nev![Sheet { size: Size::new(width, height), placements: vec![Placement { source: (&source, 0), .. }], .. }])?;
    let structure = destination.structure()?;
    let form = structure
        .objects
        .values()
        .find_map(|object| match object {
            Object::Stream(stream) if matches!(stream.dict.as_hashmap().get(b"Subtype".as_slice()), Some(Object::Name(kind)) if kind == b"Form") => Some(stream),
            _ => None,
        })
        .ok_or(Location::caller())?;
    let resources = form.dict.get_deref(b"Resources", structure)?.as_dict()?;
    let font = resources.get_deref(b"Font", structure)?.as_dict()?.get_deref(b"F1", structure)?.as_dict()?;
    assert_eq!(font.get(b"BaseFont")?.as_name()?, b"Helvetica");
    Ok(())
}

#[test]
fn assembly_refuses_duplicate_destination_keys_across_name_tree_leaves() -> Result<(), Failure> {
    let original = raw_pdf([b"", b""])?;
    let (source, ()) = original.rewrite(|structure| {
        let name = text_string("Detail");
        let alias = structure.try_add_object(name.clone())?;
        let pages = structure.page_iter().collect::<Vec<_>>();
        let children = [name.clone(), Object::Reference(alias)]
            .into_iter()
            .zip(pages)
            .map(|(key, page)| {
                let value = Object::Array(vec![Object::Reference(page), Object::from("Fit")]);
                structure.try_add_object(dictionary! { b"Names" => vec![key, value], b"Limits" => vec![name.clone(), name.clone()] }).map(Object::Reference)
            })
            .collect::<Result<Vec<_>, _>>()?;
        structure.catalog_mut()?.set(b"Names", dictionary! { b"Dests" => dictionary! { b"Kids" => children } });
        Ok(())
    })?;
    assert_matches!(assemble(nev![Part { document: source, pages: None }], "review"), Err(PdfError::Structure(lopdf::Error::Syntax(_))));
    Ok(())
}

#[test]
fn navigation_refuses_duplicate_page_label_keys_in_one_leaf() -> Result<(), Failure> {
    let original = raw_pdf([b""])?;
    let (source, ()) = original.rewrite(|structure| {
        let key = structure.try_add_object(Object::Integer(0))?;
        let first = Object::Dictionary(dictionary! { b"S" => "D" });
        let second = Object::Dictionary(dictionary! { b"S" => "R" });
        structure.catalog_mut()?.set(b"PageLabels", dictionary! { b"Nums" => vec![Object::Integer(0), first, Object::Reference(key), second] });
        Ok(())
    })?;
    assert_matches!(navigation::read(&source), Err(PdfError::Structure(lopdf::Error::Syntax(_))));
    Ok(())
}

#[test]
fn embedded_file_decodes_indirect_filter_and_filter_list_entries() -> Result<(), Failure> {
    let original = raw_pdf([b""])?;
    let (source, ()) = original.rewrite(|structure| {
        let filter = structure.try_add_object(Object::from("ASCIIHexDecode"))?;
        let filters = structure.try_add_object(vec![Object::Reference(filter)])?;
        let stream = structure.try_add_object(Stream::new(dictionary! { b"Type" => "EmbeddedFile", b"Filter" => filters }, b"46696c65207061796c6f6164>".to_vec()))?;
        let specification = structure.try_add_object(dictionary! { b"Type" => "Filespec", b"F" => text_string("file.txt"), b"EF" => dictionary! { b"F" => stream } })?;
        structure.catalog_mut()?.set(b"Names", dictionary! {
            b"EmbeddedFiles" => dictionary! { b"Names" => vec![text_string("file"), Object::Reference(specification)] },
        });
        Ok(())
    })?;
    let files = attachments::read(&source)?;
    let [file] = files.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(file.files.first().bytes()?.as_ref(), b"File payload");
    Ok(())
}

#[test]
fn imposition_does_not_import_page_tree_through_an_unused_resource_entry() -> Result<(), Failure> {
    let original = raw_pdf([b"BT /F1 12 Tf 20 30 Td (Selected) Tj ET", b"BT /F1 12 Tf 20 30 Td (Other page payload) Tj ET"])?;
    let (source, ()) = original.rewrite(|structure| {
        let pages = structure.page_iter().collect::<Vec<_>>();
        let &[selected, other] = pages.as_array::<2>().ok_or(lopdf::Error::PageNumberNotFound(2))?;
        let parent = structure.get_dictionary(selected)?.get(b"Parent")?.as_reference()?;
        let resources = structure.get_dictionary_mut(parent)?.get_mut(b"Resources")?.as_dict_mut()?;
        resources.set(b"Audit", other);
        Ok(())
    })?;
    let [width, height] = RAW_SIZE.map(f64::from);
    let imposed = impose(&nev![Sheet { size: Size::new(width, height), placements: vec![Placement { source: (&source, 0), .. }], .. }])?;
    let output = imposed.structure()?;
    [b"Catalog".as_slice(), b"Pages", b"Page"].into_iter().for_each(|kind| {
        assert_eq!(output.objects.values().filter(|object| matches!(object, Object::Dictionary(dictionary) if dictionary.has_type(kind))).count(), 1);
    });
    output
        .objects
        .values()
        .filter_map(|object| match object {
            Object::Stream(stream) => Some(stream),
            _ => None,
        })
        .try_for_each(|stream| {
            assert!(!stream.get_plain_content()?.windows(b"Other page payload".len()).any(|bytes| bytes == b"Other page payload"));
            Ok::<_, lopdf::Error>(())
        })?;
    Ok(())
}

#[test]
fn transferring_one_page_owner_leaves_a_shared_parent_tree_array_for_other_pages() -> Result<(), Failure> {
    let original = raw_pdf([b"/P << /MCID 0 >> BDC EMC", b"/P << /MCID 0 >> BDC EMC"])?;
    let (source, (from, to, parents)) = original.rewrite(|structure| {
        let pages = structure.page_iter().collect::<Vec<_>>();
        let &[first, second] = pages.as_array::<2>().ok_or(lopdf::Error::PageNumberNotFound(2))?;
        structure.get_dictionary_mut(first)?.set(b"StructParents", 0);
        structure.get_dictionary_mut(second)?.set(b"StructParents", 1);
        let root = structure.try_new_object_id()?;
        let content = [first, second].map(|page| Object::Dictionary(dictionary! { b"Type" => "MCR", b"Pg" => page, b"MCID" => 0 }));
        let from = structure.try_add_object(dictionary! { b"Type" => "StructElem", b"S" => "P", b"P" => root, b"K" => content.to_vec() })?;
        let to = structure.try_add_object(dictionary! { b"Type" => "StructElem", b"S" => "P", b"P" => root })?;
        let owner = structure.try_add_object(vec![Object::Reference(from)])?;
        let parents = structure.try_add_object(dictionary! {
            b"Nums" => vec![Object::Integer(0), Object::Reference(owner), Object::Integer(1), Object::Reference(owner)]
        })?;
        structure.set_object(root, dictionary! {
            b"Type" => "StructTreeRoot", b"K" => vec![Object::Reference(from), Object::Reference(to)], b"ParentTree" => parents, b"ParentTreeNextKey" => 2,
        });
        structure.catalog_mut()?.set(b"StructTreeRoot", root);
        Ok((from, to, parents))
    })?;
    let tags = tree(&source)?.ok_or(Location::caller())?;
    let revised = tags.revise([Change::Transfer { from: (from, 0), to: (to, 0) }])?;
    let structure = revised.structure()?;
    let owners = structure.get_dictionary(parents)?.get_deref(b"Nums", structure)?.as_array()?;
    let [_, first, _, second] = owners.as_array::<4>().ok_or(Location::caller())?;
    assert_eq!(structure.dereference(first)?.1.as_array()?.as_slice(), [Object::Reference(to)]);
    assert_eq!(structure.dereference(second)?.1.as_array()?.as_slice(), [Object::Reference(from)]);
    Ok(())
}
