use std::collections::BTreeSet;

use hayro_syntax::object::dict::keys::{FORM, RESOURCES, SUBTYPE, XOBJECT};
use lopdf::{Dictionary, Object, ObjectId};
use pdf_oxide::editor::DocumentEditor;

use crate::objects::{entry, nested};
use crate::{Document, PdfError};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn edited<T>(document: &Document, edit: impl FnOnce(&mut DocumentEditor) -> pdf_oxide::Result<T>) -> Result<(Document, T), PdfError> {
    let mut editor = document.editor()?;
    let outcome = edit(&mut editor)?;
    Ok((document.sealed(editor.save_to_bytes()?)?, outcome))
}

fn forms<'source>(structure: &lopdf::Document, roots: impl IntoIterator<Item = Result<&'source Dictionary, lopdf::Error>>) -> Result<BTreeSet<ObjectId>, lopdf::Error> {
    #[stacksafe::stacksafe]
    fn visit(structure: &lopdf::Document, resources: &Dictionary, found: &mut BTreeSet<ObjectId>) -> Result<(), lopdf::Error> {
        nested(structure, resources, &[XOBJECT])?.into_iter().flat_map(Dictionary::iter).try_for_each(|(_, object)| match structure.dereference(object)? {
            (Some(id), Object::Stream(form)) if !found.contains(&id) && matches!(entry(structure, &form.dict, SUBTYPE)?, Some(Object::Name(subtype)) if subtype == FORM) => {
                found.insert(id);
                let children = nested(structure, &form.dict, &[RESOURCES])?;
                children.into_iter().try_for_each(|held| visit(structure, held, found))
            }
            _ => Ok(()),
        })
    }
    let mut found = BTreeSet::new();
    roots.into_iter().try_for_each(|root| visit(structure, root?, &mut found))?;
    Ok(found)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod annotations;
pub mod assembly;
pub mod overlay;
pub mod signing;
