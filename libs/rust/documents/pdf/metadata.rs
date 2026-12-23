use core::borrow::Borrow;
use std::collections::BTreeMap;
use std::sync::Arc;

use hayro_syntax::object::dict::keys::{LAST_MODIFIED, PIECE_INFO, PRIVATE};
use jiff::Timestamp;
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, text_string};
use validated::Validated;

use crate::objects::{nested, place, resolved};
use crate::{Document, PdfError, Subject};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn fields(document: &Document, application: &str) -> Result<Vec<BTreeMap<Arc<str>, Arc<str>>>, PdfError> {
    let structure = document.structure()?;
    let path = [PIECE_INFO, application.as_bytes(), PRIVATE];
    let entry = |(key, value): (&Vec<u8>, &Object)| {
        Validated::from(str::from_utf8(key).map(Arc::from).map_err(PdfError::from))
            .map2(Validated::from(resolved(structure, value).and_then(decode_text_string).map(Arc::from).map_err(PdfError::from)), |key, value| (key, value))
    };
    structure
        .page_iter()
        .enumerate()
        .map(|(index, page)| {
            structure
                .get_dictionary(page)
                .and_then(|sheet| nested(structure, sheet, &path))
                .map_or_else(|error| Validated::fail(PdfError::from(error)), |found| found.into_iter().flat_map(Dictionary::iter).map(entry).collect::<Validated<BTreeMap<_, _>, _>>())
                .map_err(Subject::Page(index).located())
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(PdfError::Refused)
}

pub fn set_fields<I, F>(document: &Document, application: &str, pages: I, modified: Timestamp) -> Result<Document, PdfError>
where
    I: IntoIterator<Item = (usize, F)>,
    F: Borrow<BTreeMap<Arc<str>, Arc<str>>>,
{
    let prior = document.structure()?;
    let sheets = prior.page_iter().collect::<Vec<_>>();
    let placed = pages
        .into_iter()
        .map(|(index, fields)| sheets.get(index).copied().map(|sheet| (sheet, fields)).ok_or((Subject::Page(index), PdfError::Page { index, count: sheets.len() })))
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;

    let mut changed = BTreeMap::<ObjectId, Dictionary>::new();
    placed.into_iter().try_for_each(|(page, fields)| {
        let reference = Object::Reference(page);
        let (resolved, original) = prior.dereference(&reference)?;
        let id = resolved.unwrap_or(page);
        let sheet = changed.get(&id).map_or_else(|| original.as_dict(), Ok)?;
        changed.extend(edited_fields(prior, sheet, application, fields.borrow(), modified)?.map(|sheet| (id, sheet)));
        Ok::<_, lopdf::Error>(())
    })?;
    document.revised(prior, changed.into_iter().map(|(id, sheet)| (id, Object::Dictionary(sheet))))
}

pub(crate) fn edited_fields(
    structure: &lopdf::Document,
    sheet: &Dictionary,
    application: &str,
    fields: &BTreeMap<Arc<str>, Arc<str>>,
    modified: Timestamp,
) -> Result<Option<Dictionary>, lopdf::Error> {
    let application = application.as_bytes();
    let pieces = nested(structure, sheet, &[PIECE_INFO])?;
    let previous = pieces.filter(|_| !fields.is_empty()).map(|pieces| nested(structure, pieces, &[application])).transpose()?.flatten();
    Ok((!fields.is_empty() || pieces.is_some_and(|pieces| pieces.has(application))).then(|| {
        let mut pieces = pieces.cloned().unwrap_or_default();
        let stamp = Object::string_literal(modified.strftime("D:%Y%m%d%H%M%SZ").to_string());
        place(
            &mut pieces,
            application,
            (!fields.is_empty()).then(|| {
                let mut piece = previous.cloned().unwrap_or_default();
                piece.set(LAST_MODIFIED, stamp.clone());
                piece.set(PRIVATE, fields.iter().map(|(key, value)| (key.as_bytes(), text_string(value))).collect::<Dictionary>());
                piece.into()
            }),
        );

        let mut updated = sheet.clone();
        place(&mut updated, PIECE_INFO, (!pieces.is_empty()).then(|| pieces.into()));
        updated.set(LAST_MODIFIED, stamp);
        updated
    }))
}
