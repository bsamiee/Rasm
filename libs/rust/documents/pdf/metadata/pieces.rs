use core::borrow::Borrow;
use std::collections::BTreeMap;
use std::sync::Arc;

use hayro_syntax::object::dict::keys::{LAST_MODIFIED, PIECE_INFO, PRIVATE};
use jiff::Timestamp;
use lopdf::{Dictionary, Object, decode_text_string, text_string};
use validated::Validated;

use crate::objects::{dictionary, dictionary_mut, nested, place, resolved};
use crate::{Document, PdfError, Scope, Subject};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [APPLICATION_DATA]

pub fn fields_at<'pdf>(document: &'pdf Document, scope: Scope, application: &[u8]) -> Result<Option<&'pdf Dictionary>, PdfError> {
    let structure = document.structure()?;
    let owner = dictionary(structure.get_object(scope.resolve(document)?)?)?;
    Ok(nested(structure, owner, &[PIECE_INFO, application, PRIVATE])?)
}

pub fn edit_fields<T>(
    document: &Document,
    scope: Scope,
    application: &[u8],
    modified: Timestamp,
    edit: impl FnOnce(&mut Option<Dictionary>) -> Result<T, PdfError>,
) -> Result<(Document, T), PdfError> {
    document.revise(|prior, delta| {
        let id = scope.resolve(document)?;
        let owner = prior.get_object(id)?;
        let previous = nested(prior, dictionary(owner)?, &[PIECE_INFO, application, PRIVATE])?;
        let mut fields = previous.cloned();
        let result = edit(&mut fields)?;
        (fields.as_ref() != previous)
            .then(|| {
                let mut updated = owner.clone();
                write_fields(prior, dictionary_mut(&mut updated)?, application, fields, modified)?;
                delta.set_object(id, updated);
                Ok::<_, lopdf::Error>(())
            })
            .transpose()?;
        Ok(result)
    })
}

fn write_fields(structure: &lopdf::Document, owner: &mut Dictionary, application: &[u8], fields: Option<Dictionary>, modified: Timestamp) -> Result<(), lopdf::Error> {
    let mut pieces = nested(structure, owner, &[PIECE_INFO])?.cloned().unwrap_or_default();
    let mut piece = nested(structure, &pieces, &[application])?.cloned().unwrap_or_default();
    let stamp = Object::string_literal(modified.strftime("D:%Y%m%d%H%M%SZ").to_string());
    place(&mut piece, PRIVATE, fields.map(Object::Dictionary));
    place(&mut piece, LAST_MODIFIED, None);
    place(
        &mut pieces,
        application,
        (!piece.is_empty()).then(|| {
            piece.set(LAST_MODIFIED, stamp.clone());
            Object::Dictionary(piece)
        }),
    );
    place(owner, PIECE_INFO, (!pieces.is_empty()).then_some(Object::Dictionary(pieces)));
    owner.set(LAST_MODIFIED, stamp);
    Ok(())
}

// --- [PAGE_FIELDS]

pub fn fields(document: &Document, application: &str) -> Result<Vec<BTreeMap<Arc<str>, Arc<str>>>, PdfError> {
    let structure = document.structure()?;
    let entry = |(key, value): (&Vec<u8>, &Object)| {
        Validated::from(str::from_utf8(key).map(Arc::from).map_err(PdfError::from))
            .map2(Validated::from(resolved(structure, value).and_then(decode_text_string).map(Arc::from).map_err(PdfError::from)), |key, value| (key, value))
    };
    (0..document.page_count())
        .map(|index| {
            fields_at(document, Scope::Page(index), application.as_bytes())
                .map_or_else(Validated::fail, |found| found.into_iter().flat_map(Dictionary::iter).map(entry).collect::<Validated<BTreeMap<_, _>, _>>())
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
    let placed = pages
        .into_iter()
        .map(|(index, fields)| Scope::Page(index).resolve(document).map(|id| (id, fields)).map_err(|error| (Subject::Page(index), error)))
        .collect::<Validated<BTreeMap<_, _>, _>>()
        .ok()?;
    document
        .revise(|prior, delta| {
            placed.into_iter().try_for_each(|(id, fields)| {
                edited_fields(prior, prior.get_dictionary(id)?, application, fields.borrow(), modified)?.into_iter().for_each(|sheet| delta.set_object(id, sheet));
                Ok(())
            })
        })
        .map(|(document, ())| document)
}

pub(crate) fn edited_fields(
    structure: &lopdf::Document,
    sheet: &Dictionary,
    application: &str,
    fields: &BTreeMap<Arc<str>, Arc<str>>,
    modified: Timestamp,
) -> Result<Option<Dictionary>, lopdf::Error> {
    let application = application.as_bytes();
    let entries = (!fields.is_empty()).then(|| fields.iter().map(|(key, value)| (key.as_bytes(), text_string(value))).collect::<Dictionary>());
    let previous = nested(structure, sheet, &[PIECE_INFO, application, PRIVATE])?;
    (entries.as_ref() != previous)
        .then(|| {
            let mut updated = sheet.clone();
            write_fields(structure, &mut updated, application, entries, modified)?;
            Ok(updated)
        })
        .transpose()
}
