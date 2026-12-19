use core::borrow::Borrow;
use core::num::NonZero;

use color::{OpaqueColor, Srgb};
use kurbo::Rect;
use pdf_oxide::editor::{DocumentEditor, FormFieldValue, FormFieldWrapper};
use pdf_oxide::redaction::{RedactionOptions, RedactionReport};
use pdf_oxide::signatures::count_signatures;
use validated::Validated;

use super::edited;
use crate::{Document, PdfError, Subject};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Redaction {
    pub page: usize,
    pub area: Rect,
    pub fill: Option<OpaqueColor<Srgb>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Finish {
    Interactive,
    Flattened,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REDACTION]

pub fn redact<I>(document: &Document, redactions: I, options: RedactionOptions) -> Result<(Document, RedactionReport), PdfError>
where I: IntoIterator<Item: Borrow<Redaction>> {
    let regions = redactions
        .into_iter()
        .map(|redaction| {
            let &Redaction { page, area, fill } = Borrow::<Redaction>::borrow(&redaction);
            document
                .page(page)
                .map(|sheet| {
                    let placed = crate::document::frame(sheet).0.inverse().transform_rect_bbox(area);
                    (page, [placed.x0, placed.y0, placed.x1, placed.y1].map(f64::cast::<f32>), fill.map(|color| color.components))
                })
                .map_err(|error| (Subject::Page(page), error))
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;
    edited(document, |editor| {
        regions.into_iter().try_for_each(|(page, rect, fill)| editor.add_redaction(page, rect, fill))?;
        editor.apply_redactions_destructive(options).and_then(|applied| {
            editor.sanitize_document(options).map(|scrubbed| {
                let mut report = applied;
                report.annotations_removed = applied.annotations_removed + scrubbed.annotations_removed;
                report.bytes_removed = applied.bytes_removed + scrubbed.bytes_removed;
                report
            })
        })
    })
}

// --- [FORMS]

pub fn fill<K>(document: &Document, values: impl IntoIterator<Item = (K, FormFieldValue)>, finish: Finish) -> Result<Document, PdfError>
where K: AsRef<str> {
    let mut source = document.engine()?;
    NonZero::new(count_signatures(&mut source)?).map_or(Ok(()), |count| Err(PdfError::Signed(count)))?;
    let mut editor = DocumentEditor::from_document(source)?;
    let bytes = match finish {
        Finish::Interactive => {
            values.into_iter().try_for_each(|(name, value)| editor.set_form_field_value(name.as_ref(), value))?;
            editor.save_to_bytes()?
        }
        Finish::Flattened => {
            let values = values.into_iter().collect::<Vec<_>>();
            let set = |revision: &mut DocumentEditor| values.iter().try_for_each(|(name, value)| revision.set_form_field_value(name.as_ref(), value.clone()));
            set(&mut editor)?;
            let mut editor = match values.iter().find(|(_, value)| !matches!(value, FormFieldValue::Text(_))) {
                Some(_) => {
                    let mut revision = DocumentEditor::from_bytes(editor.save_to_bytes()?)?;
                    set(&mut revision)?;
                    revision
                }
                None => editor,
            };
            editor.flatten_forms()?;
            editor.save_to_bytes()?
        }
    };
    document.sealed(bytes)
}

pub fn form_fields(document: &Document) -> Result<Vec<FormFieldWrapper>, PdfError> { document.editor().and_then(|mut editor| editor.get_form_fields().map_err(PdfError::from)) }
