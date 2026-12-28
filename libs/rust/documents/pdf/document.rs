use std::sync::{Arc, OnceLock};

use hayro_interpret::TransformExt as _;
use hayro_syntax::object::dict::keys::{ID, ROOT, USER_UNIT};
use hayro_syntax::page::Page;
use hayro_syntax::{LoadPdfError, Pdf, PdfData};
use krilla::pdf;
use kurbo::{Affine, Size};
use lopdf::{LoadOptions, Object, ObjectId};
use pdf_oxide::PdfDocument;
use pdf_oxide::editor::DocumentEditor;
use rasm_drawing::Resolution;
use secrecy::{ExposeSecret as _, SecretString};
use uom::si::linear_number_density::per_inch;

use crate::PdfError;
use crate::objects::page_id;

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const POINTS_PER_INCH: f64 = 72.0;

// --- [TYPES] ---------------------------------------------------------------------------

struct Source {
    pdf: Pdf,
    password: Option<SecretString>,
    memory: OnceLock<Arc<Vec<u8>>>,
    structure: OnceLock<lopdf::Document>,
    reader: OnceLock<Box<PdfDocument>>,
    encrypted: OnceLock<bool>,
}

#[derive(Clone, derive_more::Debug)]
pub struct Document(#[debug(skip)] Arc<Source>);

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

impl Document {
    pub fn new(bytes: impl Into<Arc<Vec<u8>>>, password: Option<&SecretString>) -> Result<Self, PdfError> {
        let bytes = bytes.into();
        Self::open(Arc::clone(&bytes).into(), password, OnceLock::from(bytes))
    }

    pub fn from_data(bytes: PdfData, password: Option<&SecretString>) -> Result<Self, PdfError> { Self::open(bytes, password, OnceLock::new()) }

    fn open(bytes: PdfData, password: Option<&SecretString>, memory: OnceLock<Arc<Vec<u8>>>) -> Result<Self, PdfError> {
        let pdf = match password {
            Some(secret) => Pdf::new_with_password(bytes, secret.expose_secret()),
            None => Pdf::new(bytes),
        }?;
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

    // --- [REPRESENTATIONS]

    #[must_use]
    pub fn bytes(&self) -> &[u8] { self.0.pdf.data().as_ref() }

    fn shared(&self) -> Arc<Vec<u8>> { Arc::clone(self.0.memory.get_or_init(|| Arc::new(self.bytes().to_vec()))) }

    pub fn structure(&self) -> Result<&lopdf::Document, PdfError> {
        self.0
            .structure
            .get_or_try_init(|| {
                lopdf::Document::load_mem_with_options(self.bytes(), LoadOptions { password: self.0.password.as_ref().map(|secret| secret.expose_secret().to_owned()), ..LoadOptions::default() })
            })
            .map_err(PdfError::from)
    }

    pub fn engine(&self) -> Result<PdfDocument, PdfError> {
        let engine = PdfDocument::from_bytes(self.shared())?;
        engine.authenticate(self.0.password.as_ref().map_or(&[], |secret| secret.expose_secret().as_bytes()))?.then_some(engine).ok_or_else(|| pdf_oxide::Error::EncryptedPdf.into())
    }

    pub(crate) fn reader(&self) -> Result<&PdfDocument, PdfError> { self.0.reader.get_or_try_init(|| self.engine().map(Box::new)).map(Box::as_ref) }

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
        let bytes = match self.is_encrypted()? {
            true => Arc::new(serialize(self.structure()?.clone())?),
            false => self.shared(),
        };
        Ok(DocumentEditor::from_bytes(bytes)?)
    }

    pub(crate) fn embedded(&self) -> Result<pdf::PdfDocument, PdfError> {
        let source = match self.is_encrypted()? {
            true => pdf::Pdf::new(serialize(self.structure()?.clone())?),
            false => pdf::Pdf::new(Arc::new(self.0.pdf.data().clone())),
        }
        .map_err(|_| PdfError::Load(LoadPdfError::Invalid))?;
        Ok(pdf::PdfDocument::new(Arc::new(source)))
    }

    // --- [WRITING]

    pub(crate) fn reopen(&self, bytes: Vec<u8>) -> Result<Self, PdfError> { Self::new(bytes, self.0.password.as_ref()) }

    pub(crate) fn sealed(&self, bytes: Vec<u8>) -> Result<Self, PdfError> {
        match self.is_encrypted()? {
            true => self.rebuilt(lopdf::Document::load_mem(&bytes)?),
            false => Self::new(bytes, None),
        }
    }

    pub(crate) fn rebuilt(&self, mut structure: lopdf::Document) -> Result<Self, PdfError> {
        let source = self.structure()?;
        match &source.encryption_state {
            None => Self::from_structure(structure),
            Some(state) => {
                source.trailer.get(ID).into_iter().for_each(|id| structure.trailer.set(ID, id.clone()));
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
    let (width, height) = page.render_dimensions();
    (page.initial_transform(true).to_kurbo().then_scale(unit), Size::new(f64::from(width), f64::from(height)) * unit)
}

pub(crate) fn per_point(resolution: Resolution) -> f64 { resolution.get::<per_inch>() / POINTS_PER_INCH }

pub(crate) fn serialize(mut structure: lopdf::Document) -> Result<Vec<u8>, PdfError> {
    let mut bytes = Vec::new();
    structure.save_to(&mut bytes).map_err(lopdf::Error::from)?;
    Ok(bytes)
}
