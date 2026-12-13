use hayro_syntax::object::dict::keys::{FORM, RESOURCES, SUBTYPE, XOBJECT};
use lopdf::{Dictionary, Object, ObjectId};
use pdf_oxide::editor::DocumentEditor;

use crate::{Document, PdfError};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn edited<T>(document: &Document, edit: impl FnOnce(&mut DocumentEditor) -> pdf_oxide::Result<T>) -> Result<(Document, T), PdfError> {
    let mut editor = crate::editor(document)?;
    let outcome = edit(&mut editor)?;
    Ok((crate::sealed(document, editor.save_to_bytes()?)?, outcome))
}

#[stacksafe::stacksafe]
fn forms(structure: &lopdf::Document, resources: &Dictionary, found: imbl::OrdSet<ObjectId>) -> Result<imbl::OrdSet<ObjectId>, lopdf::Error> {
    crate::nested(structure, resources, &[XOBJECT])?.into_iter().flat_map(Dictionary::iter).try_fold(found, |found, (_, object)| match structure.dereference(object)? {
        (Some(id), Object::Stream(form)) if !found.contains(&id) && matches!(crate::entry(structure, &form.dict, SUBTYPE)?, Some(Object::Name(subtype)) if subtype == FORM) =>
            crate::nested(structure, &form.dict, &[RESOURCES])?.into_iter().try_fold(found.update(id), |found, held| forms(structure, held, found)),
        _ => Ok(found),
    })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) mod annotations;
pub(crate) mod assembly;
pub(crate) mod overlay;
pub(crate) mod signing;
