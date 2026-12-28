use std::io::Cursor;

use hayro_syntax::object::dict::keys::{PREV, ROOT, VERSION};
use lopdf::{IncrementalDocument, Object, ObjectId};
use pdf_oxide::editor::{DocumentEditor, SaveOptions};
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

impl Document {
    pub fn save(&self, options: SaveOptions) -> Result<Vec<u8>, PdfError> {
        match options {
            SaveOptions { incremental: true, encryption: Some(_), .. } => Err(PdfError::IncrementalEncryption),
            SaveOptions { incremental: true, compress: false, linearize: false, garbage_collect: false, object_streams: false, encryption: None } if !self.is_encrypted()? => Ok(self.bytes().to_vec()),
            options => Ok(self.editor()?.save_to_bytes_with_options(options)?),
        }
    }

    pub fn edit<T>(&self, edit: impl FnOnce(&mut DocumentEditor) -> pdf_oxide::Result<T>) -> Result<(Self, T), PdfError> {
        let mut editor = self.editor()?;
        let result = edit(&mut editor)?;
        let next = match editor.is_modified() {
            true => self.sealed(editor.save_to_bytes()?)?,
            false => self.clone(),
        };
        Ok((next, result))
    }

    pub fn rewrite<T>(&self, edit: impl FnOnce(&mut lopdf::Document) -> Result<T, PdfError>) -> Result<(Self, T), PdfError> {
        let mut structure = self.structure()?.clone();
        let result = edit(&mut structure)?;
        Ok((self.rebuilt(structure)?, result))
    }

    pub fn revise<T>(&self, edit: impl FnOnce(&lopdf::Document, &mut lopdf::Document) -> Result<T, PdfError>) -> Result<(Self, T), PdfError> {
        let prior = self.structure()?;
        let mut delta = lopdf::Document::new_from_prev(prior);
        let trailer = delta.trailer.clone();
        version(prior)?.clone_into(&mut delta.version);
        let result = edit(prior, &mut delta)?;
        let catalog = prior.trailer.get(ROOT)?.as_reference()?;
        let promoted = delta.objects.get(&catalog).and_then(|object| object.as_dict().ok())
            .and_then(|catalog| catalog.get(VERSION).and_then(Object::as_name).ok()).is_some_and(|version| version >= PDF_2_0.as_bytes());
        (promoted && delta.version.as_str() < PDF_2_0).then(|| measurement::upgrade(prior, &mut delta)).transpose()?;
        delta.objects.retain(|id, object| prior.objects.get(id) != Some(object));
        match delta.objects.is_empty() && delta.trailer == trailer {
            true => Ok((self.clone(), result)),
            false => {
                (prior.xref_start == 0).then(|| {
                    let mut source = Cursor::new(self.bytes());
                    let offset = find_xref_offset(&mut source)?;
                    parse_xref(&mut source, offset)?;
                    delta.trailer.set(PREV, i64::try_from(offset).map_err(lopdf::Error::from)?);
                    Ok::<_, PdfError>(())
                }).transpose()?;
                let mut baseline = lopdf::Document::new();
                baseline.reference_table.cross_reference_type = prior.reference_table.cross_reference_type;
                baseline.encryption_state.clone_from(&prior.encryption_state);
                delta.max_id = prior.max_id.max(delta.objects.last_key_value().map_or(0, |((id, _), _)| *id));
                let mut update = IncrementalDocument::create_from(self.bytes().to_vec(), baseline);
                update.new_document = delta;
                let mut bytes = Vec::with_capacity(self.bytes().len());
                update.save_to(&mut bytes).map_err(lopdf::Error::from)?;
                Ok((self.reopen(bytes)?, result))
            }
        }
    }

    pub(crate) fn revised(&self, edits: impl IntoIterator<Item = (ObjectId, Object)>) -> Result<Self, PdfError> {
        self.revise(|_, delta| Ok(delta.objects.extend(edits))).map(|(document, ())| document)
    }
}
