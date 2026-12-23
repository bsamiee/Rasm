use core::cell::LazyCell;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::sync::{Arc, OnceLock};

use hayro_interpret::TransformExt as _;
use hayro_syntax::object::dict::keys::{ID, STD_CF, USER_UNIT};
use hayro_syntax::page::Page;
use hayro_syntax::{LoadPdfError, Pdf, PdfData};
use krilla::pdf;
use kurbo::{Affine, Size};
use lopdf::encryption::crypt_filters::{Aes128CryptFilter, Aes256CryptFilter, CryptFilter};
use lopdf::{EncryptionState, EncryptionVersion, IncrementalDocument, LoadOptions, Object, ObjectId, Permissions, StringFormat};
use pdf_oxide::PdfDocument;
use pdf_oxide::editor::{DocumentEditor, EncryptionAlgorithm, EncryptionConfig, SaveOptions};
use pdf_oxide::encryption::generate_file_id;
use rand::RngExt as _;
use rand_core::CryptoRng;
use secrecy::{ExposeSecret as _, SecretString};

use crate::PdfError;

// --- [TYPES] ---------------------------------------------------------------------------

struct Source {
    pdf: Pdf,
    password: Option<SecretString>,

    structure: OnceLock<lopdf::Document>,
    encrypted: OnceLock<bool>,
}

#[derive(Clone, derive_more::Debug)]
pub struct Document(#[debug(skip)] Arc<Source>);

impl Document {
    pub fn new(bytes: impl Into<PdfData>, password: Option<&SecretString>) -> Result<Self, PdfError> {
        match password {
            Some(secret) => Pdf::new_with_password(bytes, secret.expose_secret()),
            None => Pdf::new(bytes),
        }
        .map(|pdf| Self(Arc::new(Source { pdf, password: password.cloned(), structure: OnceLock::new(), encrypted: OnceLock::new() })))
        .map_err(PdfError::from)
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

    pub fn structure(&self) -> Result<&lopdf::Document, PdfError> {
        self.0
            .structure
            .get_or_try_init(|| {
                lopdf::Document::load_mem_with_options(self.bytes(), LoadOptions { password: self.0.password.as_ref().map(|secret| secret.expose_secret().to_owned()), ..LoadOptions::default() })
            })
            .map_err(PdfError::from)
    }

    pub(crate) fn editor(&self) -> Result<DocumentEditor, PdfError> { DocumentEditor::from_bytes(self.plain()?.into_owned()).map_err(PdfError::from) }

    pub(crate) fn embedded(&self) -> Result<(pdf::PdfDocument, usize), PdfError> {
        match self.plain()? {
            Cow::Borrowed(_) => pdf::Pdf::new(Arc::new(self.0.pdf.data().clone())),
            Cow::Owned(bytes) => pdf::Pdf::new(bytes),
        }
        .map(|source| {
            let count = source.pages().len();
            (pdf::PdfDocument::new(Arc::new(source)), count)
        })
        .map_err(|_| PdfError::Load(LoadPdfError::Invalid))
    }

    pub(crate) fn engine(&self) -> Result<PdfDocument, PdfError> { PdfDocument::from_bytes(self.plain()?.into_owned()).map_err(PdfError::from) }

    pub(crate) fn is_encrypted(&self) -> Result<bool, PdfError> {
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

    fn plain(&self) -> Result<Cow<'_, [u8]>, PdfError> {
        self.is_encrypted()?.then(|| serialize(self.structure()?.clone())).transpose().map(|bytes| bytes.map_or_else(|| Cow::Borrowed(self.bytes()), Cow::Owned))
    }

    // --- [WRITING]

    pub fn save<R>(&self, options: SaveOptions, generator: &mut R) -> Result<Vec<u8>, PdfError>
    where R: CryptoRng + ?Sized {
        match &options {
            SaveOptions { incremental: true, compress: false, linearize: false, garbage_collect: false, encryption: None } => self.plain().map(Cow::into_owned),
            SaveOptions { encryption: None, .. } => Ok(self.editor()?.save_to_bytes_with_options(options)?),
            SaveOptions { encryption: Some(EncryptionConfig { user_password, owner_password, algorithm, permissions }), .. } => {
                let key = LazyCell::new(|| generator.random::<[u8; 32]>());
                let permissions = Permissions::from_bits_truncate(u64::from(permissions.to_bits().cast_unsigned()));
                let filters = |filter: Arc<dyn CryptFilter>| BTreeMap::from([(STD_CF.to_vec(), filter)]);
                encrypted(&self.editor()?.save_to_bytes_with_options(SaveOptions { encryption: None, ..options })?, None, |structure| {
                    EncryptionState::try_from(match algorithm {
                        EncryptionAlgorithm::Rc4_40 => EncryptionVersion::V1 { document: structure, owner_password, user_password, permissions },
                        EncryptionAlgorithm::Rc4_128 => EncryptionVersion::V2 { document: structure, owner_password, user_password, key_length: 128, permissions },
                        EncryptionAlgorithm::Aes128 => EncryptionVersion::V4 {
                            document: structure,
                            encrypt_metadata: true,
                            crypt_filters: filters(Arc::new(Aes128CryptFilter)),
                            stream_filter: STD_CF.to_vec(),
                            string_filter: STD_CF.to_vec(),
                            owner_password,
                            user_password,
                            permissions,
                        },
                        EncryptionAlgorithm::Aes256 => EncryptionVersion::V5 {
                            encrypt_metadata: true,
                            crypt_filters: filters(Arc::new(Aes256CryptFilter)),
                            file_encryption_key: &*key,
                            stream_filter: STD_CF.to_vec(),
                            string_filter: STD_CF.to_vec(),
                            owner_password,
                            user_password,
                            permissions,
                        },
                    })
                })
            }
        }
    }

    pub(crate) fn revised(&self, prior: &lopdf::Document, edits: impl IntoIterator<Item = (ObjectId, Object)>) -> Result<Self, PdfError> {
        let mut changed = edits.into_iter().filter(|(id, object)| prior.objects.get(id) != Some(object)).peekable();
        match changed.peek() {
            None => Ok(self.clone()),
            Some(_) => {
                let mut update = IncrementalDocument::create_from(self.bytes().to_vec(), prior.clone());
                update.new_document.objects = changed.collect();
                let mut bytes = Vec::with_capacity(self.bytes().len());
                update.save_to(&mut bytes).map_err(lopdf::Error::from)?;
                Self::new(bytes, self.0.password.as_ref())
            }
        }
    }

    pub(crate) fn sealed(&self, bytes: Vec<u8>) -> Result<Self, PdfError> {
        let source = self.is_encrypted()?.then(|| self.structure()).transpose()?;
        match source.and_then(|source| source.encryption_state.as_ref().map(|state| (source, state))) {
            None => Self::new(bytes, None),
            Some((source, state)) => Self::new(encrypted(&bytes, source.trailer.as_hashmap().get(ID), |_| Ok(state.clone()))?, self.0.password.as_ref()),
        }
    }
}

impl AsRef<Pdf> for Document {
    fn as_ref(&self) -> &Pdf { &self.0.pdf }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn frame(page: &Page<'_>) -> (Affine, Size) {
    let unit = page.raw().get::<f64>(USER_UNIT).filter(|unit| unit.is_normal() && unit.is_sign_positive()).unwrap_or(1.0);
    let (width, height) = page.render_dimensions();
    (page.initial_transform(true).to_kurbo().then_scale(unit), Size::new(f64::from(width), f64::from(height)) * unit)
}

pub(crate) fn serialize(mut structure: lopdf::Document) -> Result<Vec<u8>, PdfError> {
    let mut bytes = Vec::new();
    structure.save_to(&mut bytes).map_err(lopdf::Error::from)?;
    Ok(bytes)
}

fn encrypted(bytes: &[u8], identifier: Option<&Object>, state: impl FnOnce(&lopdf::Document) -> Result<EncryptionState, lopdf::Error>) -> Result<Vec<u8>, PdfError> {
    let mut structure = lopdf::Document::load_mem(bytes)?;
    structure.trailer.set(ID, identifier.cloned().unwrap_or_else(|| Object::Array(<[_; 2]>::from(generate_file_id()).map(|part| Object::String(part, StringFormat::Hexadecimal)).into())));
    let state = state(&structure)?;
    structure.encrypt(&state)?;
    serialize(structure)
}
