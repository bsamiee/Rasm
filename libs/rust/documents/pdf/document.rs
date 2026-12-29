use std::io::Cursor;
use std::sync::{Arc, OnceLock, Weak};

use hayro_interpret::{RectExt as _, TransformExt as _};
use hayro_syntax::object::dict::keys::{ID, PREV, ROOT, USER_UNIT, VERSION};
use hayro_syntax::page::Page;
use hayro_syntax::{LoadPdfError, Pdf, PdfData};
use krilla::pdf;
use kurbo::{Affine, Size};
use lopdf::{IncrementalDocument, LoadOptions, Object, ObjectId};
use pdf_oxide::PdfDocument;
use pdf_oxide::editor::{DocumentEditor, SaveOptions};
use pdf_oxide::xref::{find_xref_offset, parse_xref};
use rasm_drawing::Resolution;
use secrecy::{ExposeSecret, SecretString};
use uom::si::linear_number_density::per_inch;

use crate::objects::{PDF_2_0, page_id, version};
use crate::{PageError, PdfError, measurement};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const POINTS_PER_INCH: f64 = 72.0;

// --- [TYPES] ---------------------------------------------------------------------------

struct Source {
    pdf: Pdf,
    password: Option<SecretString>,
    memory: Weak<Vec<u8>>,
    structure: OnceLock<lopdf::Document>,
    reader: OnceLock<Box<PdfDocument>>,
    encrypted: OnceLock<bool>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Scope {
    Document,
    Page(usize),
    Object(ObjectId),
}

impl Scope {
    pub fn resolve(self, document: &Document) -> Result<ObjectId, PdfError> {
        let structure = document.structure()?;
        let reference = match self {
            Self::Document => structure.trailer.get(ROOT)?,
            Self::Page(index) => &Object::Reference(page_id(document.page(index)?)?),
            Self::Object(id) => &Object::Reference(id),
        };
        structure.dereference(reference)?.0.ok_or_else(|| lopdf::Error::ObjectIdMismatch.into())
    }
}

#[derive(Clone, derive_more::Debug)]
pub struct Document(#[debug(skip)] Arc<Source>);

impl Document {
    pub fn new(bytes: impl Into<Arc<Vec<u8>>>, password: Option<&SecretString>) -> Result<Self, PdfError> {
        let bytes = bytes.into();
        let memory = Arc::downgrade(&bytes);
        Self::open(bytes.into(), password, memory)
    }

    pub fn from_data(bytes: PdfData, password: Option<&SecretString>) -> Result<Self, PdfError> { Self::open(bytes, password, Weak::new()) }

    fn open(bytes: PdfData, password: Option<&SecretString>, memory: Weak<Vec<u8>>) -> Result<Self, PdfError> {
        let pdf = Pdf::new_with_password(bytes, password.map_or("", ExposeSecret::expose_secret))?;
        Ok(Self(Arc::new(Source { pdf, password: password.cloned(), memory, structure: OnceLock::new(), reader: OnceLock::new(), encrypted: OnceLock::new() })))
    }

    pub(crate) fn from_structure(structure: lopdf::Document) -> Result<Self, PdfError> { Self::new(serialize(structure)?, None) }

    // --- [PAGES]

    #[must_use]
    pub fn page_count(&self) -> usize { self.0.pdf.pages().len() }

    pub fn page(&self, index: usize) -> Result<&Page<'_>, PdfError> {
        let pages = self.0.pdf.pages();
        pages.get(index).ok_or(PdfError::Page { index, count: pages.len() })
    }

    pub(crate) fn map_pages<'document, T>(
        &'document self,
        pages: impl IntoIterator<Item = usize>,
        mut read: impl FnMut(usize, &'document Page<'document>) -> Result<T, PdfError>,
    ) -> impl Iterator<Item = Result<T, PageError>> {
        pages.into_iter().map(move |index| self.page(index).and_then(|page| read(index, page)).map_err(|source| PageError { index, source }))
    }

    // --- [REPRESENTATIONS]

    #[must_use]
    pub fn bytes(&self) -> &[u8] { self.0.pdf.data().as_ref() }

    pub fn structure(&self) -> Result<&lopdf::Document, PdfError> {
        self.0
            .structure
            .get_or_try_init(|| {
                lopdf::Document::load_mem_with_options(self.bytes(), LoadOptions { password: self.0.password.as_ref().map(|secret| secret.expose_secret().to_owned()), ..LoadOptions::default() })
            })
            .map_err(PdfError::from)
    }

    pub fn engine(&self) -> Result<PdfDocument, PdfError> {
        let bytes = self.0.memory.upgrade().map_or_else(|| Ok::<_, PdfError>(self.reader()?.source_bytes()?), Ok)?;
        self.authenticate(PdfDocument::from_bytes(bytes)?)
    }

    fn authenticate(&self, engine: PdfDocument) -> Result<PdfDocument, PdfError> {
        engine.authenticate(self.0.password.as_ref().map_or(&[], |secret| secret.expose_secret().as_bytes()))?.then_some(engine).ok_or_else(|| pdf_oxide::Error::EncryptedPdf.into())
    }

    pub(crate) fn reader(&self) -> Result<&PdfDocument, PdfError> {
        self.0
            .reader
            .get_or_try_init(|| {
                let bytes = self.0.memory.upgrade().unwrap_or_else(|| Arc::new(self.bytes().to_vec()));
                self.authenticate(PdfDocument::from_bytes(bytes)?).map(Box::new)
            })
            .map(Box::as_ref)
    }

    pub fn is_encrypted(&self) -> Result<bool, PdfError> {
        self.0
            .encrypted
            .get_or_try_init(|| {
                self.0
                    .structure
                    .get()
                    .map_or_else(|| lopdf::Document::load_metadata_mem(self.bytes()).map(|metadata| metadata.encrypted), |structure| Ok(structure.was_encrypted() || structure.is_encrypted()))
            })
            .copied()
            .map_err(PdfError::from)
    }

    pub(crate) fn editor(&self) -> Result<DocumentEditor, PdfError> {
        let source = self.decrypted()?.map_or_else(|| self.engine(), |plain| Ok(PdfDocument::from_bytes(plain)?))?;
        Ok(DocumentEditor::from_document(source)?)
    }

    pub(crate) fn embedded(&self) -> Result<pdf::PdfDocument, PdfError> {
        let source = self.decrypted()?.map_or_else(|| pdf::Pdf::new(Arc::new(self.0.pdf.data().clone())), pdf::Pdf::new).map_err(|_| PdfError::Load(LoadPdfError::Invalid))?;
        Ok(pdf::PdfDocument::new(Arc::new(source)))
    }

    fn decrypted(&self) -> Result<Option<Vec<u8>>, PdfError> { self.is_encrypted()?.then(|| serialize(self.structure()?.clone())).transpose() }

    // --- [WRITING]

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
        let saved = editor.is_modified().then(|| self.sealed(editor.save_to_bytes()?)).transpose()?;
        Ok((saved.unwrap_or_else(|| self.clone()), result))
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
        let current = version(prior)?;
        current.clone_into(&mut delta.version);

        let result = edit(prior, &mut delta)?;
        let catalog = prior.trailer.get(ROOT)?.as_reference()?;
        let replacement = delta.objects.get(&catalog).map(Object::as_dict).transpose()?;
        let declared = replacement.and_then(|root| root.as_hashmap().get(VERSION)).filter(|value| !value.is_null()).map(Object::as_name).transpose()?;
        (current < PDF_2_0 && declared.is_some_and(|name| name >= PDF_2_0.as_bytes())).then(|| measurement::upgrade(prior, &mut delta)).transpose()?;

        delta.objects.retain(|id, object| prior.objects.get(id) != Some(object));
        let updated = (!delta.objects.is_empty() || delta.trailer != trailer).then(|| self.append(prior, delta)).transpose()?;
        Ok((updated.unwrap_or_else(|| self.clone()), result))
    }

    fn append(&self, prior: &lopdf::Document, mut delta: lopdf::Document) -> Result<Self, PdfError> {
        (prior.xref_start == 0)
            .then(|| {
                let mut source = Cursor::new(self.bytes());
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
        let mut update = IncrementalDocument::create_from(self.bytes().to_vec(), baseline);
        update.new_document = delta;
        let mut bytes = Vec::with_capacity(self.bytes().len());
        update.save_to(&mut bytes).map_err(lopdf::Error::from)?;
        self.reopen(bytes)
    }

    pub(crate) fn update(&self, edit: impl FnOnce(&lopdf::Document, &mut lopdf::Document) -> Result<(), PdfError>) -> Result<Self, PdfError> { self.revise(edit).map(|(document, ())| document) }

    fn reopen(&self, bytes: Vec<u8>) -> Result<Self, PdfError> { Self::new(bytes, self.0.password.as_ref()) }

    pub(crate) fn sealed(&self, bytes: Vec<u8>) -> Result<Self, PdfError> {
        let plain = self.is_encrypted()?.then(|| lopdf::Document::load_mem(&bytes)).transpose()?;
        plain.map_or_else(|| Self::new(bytes, None), |document| self.rebuilt(document))
    }

    pub(crate) fn rebuilt(&self, mut structure: lopdf::Document) -> Result<Self, PdfError> {
        let source = self.structure()?;
        match &source.encryption_state {
            None => Self::from_structure(structure),
            Some(state) => {
                source.trailer.as_hashmap().get(ID).into_iter().for_each(|id| structure.trailer.set(ID, id.clone()));
                structure.encrypt(state)?;
                self.reopen(serialize(structure)?)
            }
        }
    }
}

impl AsRef<Pdf> for Document {
    fn as_ref(&self) -> &Pdf { &self.0.pdf }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn frame(page: &Page<'_>) -> (Affine, Size) {
    let unit = page.raw().get::<f64>(USER_UNIT).filter(|unit| unit.is_normal() && unit.is_sign_positive()).unwrap_or(1.0);
    let initial = page.initial_transform(true).to_kurbo().then_scale(unit);
    let bounds = initial.transform_rect_bbox(page.intersected_crop_box().to_kurbo());
    match bounds.size() {
        size if size.is_finite() && size.width > 0.0 && size.height > 0.0 => (initial.then_translate(-bounds.origin().to_vec2()), size),
        _ => {
            let (width, height) = page.render_dimensions();
            (initial, Size::new(f64::from(width), f64::from(height)) * unit)
        }
    }
}

pub(crate) fn per_point(resolution: Resolution) -> f64 { resolution.get::<per_inch>() / POINTS_PER_INCH }

pub(crate) fn serialize(mut structure: lopdf::Document) -> Result<Vec<u8>, PdfError> {
    let mut bytes = Vec::new();
    structure.save_to(&mut bytes).map_err(lopdf::Error::from)?;
    Ok(bytes)
}
