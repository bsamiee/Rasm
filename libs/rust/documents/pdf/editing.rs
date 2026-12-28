use std::io::Cursor;

use hayro_syntax::object::dict::keys::{PREV, ROOT, VERSION};
use lopdf::{IncrementalDocument, Object};
use pdf_oxide::xref::{find_xref_offset, parse_xref};

use crate::objects::{PDF_2_0, version};
use crate::{Document, PdfError, measurement};

// --- [MODULES] -------------------------------------------------------------------------

pub mod annotations;
pub mod assembly;
pub mod content;
pub mod forms;
pub mod redaction;
pub mod signing;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn incremental<T>(document: &Document, edit: impl FnOnce(&lopdf::Document, &mut lopdf::Document) -> Result<T, PdfError>) -> Result<(Document, T), PdfError> {
    let prior = document.structure()?;
    let mut delta = lopdf::Document::new_from_prev(prior);
    let trailer = delta.trailer.clone();
    let current = version(prior)?;
    current.clone_into(&mut delta.version);

    let result = edit(prior, &mut delta)?;
    let catalog = prior.trailer.get(ROOT)?.as_reference()?;
    let replacement = delta.objects.get(&catalog).map(Object::as_dict).transpose()?;
    let declared = replacement.and_then(|root| root.as_hashmap().get(VERSION)).filter(|value| !value.is_null()).map(Object::as_name).transpose()?;
    (current < PDF_2_0 && declared.is_some_and(|name| name >= PDF_2_0.as_bytes())).then(|| measurement::upgrade(prior, &mut delta)).transpose()?;

    delta.objects.retain(|id, object| prior.objects.get(id) != Some(object));
    let updated = (!delta.objects.is_empty() || delta.trailer != trailer).then(|| append(document, prior, delta)).transpose()?;
    Ok((updated.unwrap_or_else(|| document.clone()), result))
}

fn append(document: &Document, prior: &lopdf::Document, mut delta: lopdf::Document) -> Result<Document, PdfError> {
    (prior.xref_start == 0)
        .then(|| {
            let mut source = Cursor::new(document.bytes());
            let offset = find_xref_offset(&mut source)?;
            parse_xref(&mut source, offset)?;
            delta.trailer.set(PREV, i64::try_from(offset).map_err(lopdf::Error::from)?);
            Ok::<_, PdfError>(())
        })
        .transpose()?;

    let mut baseline = lopdf::Document::new();
    baseline.reference_table.cross_reference_type = prior.reference_table.cross_reference_type;
    baseline.encryption_state.clone_from(&prior.encryption_state);
    delta.max_id = prior.max_id.max(delta.objects.last_key_value().map_or(0, |((id, _), _)| *id));
    let mut update = IncrementalDocument::create_from(document.bytes().to_vec(), baseline);
    update.new_document = delta;
    let mut bytes = Vec::with_capacity(document.bytes().len());
    update.save_to(&mut bytes).map_err(lopdf::Error::from)?;
    document.reopen(bytes)
}
