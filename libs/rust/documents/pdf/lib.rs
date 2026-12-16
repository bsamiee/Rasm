#![feature(array_try_map, const_result_trait_fn, const_trait_impl, default_field_values, deref_patterns, error_reporter, float_conversions, integer_casts, mut_restriction, try_blocks_heterogeneous)]

use core::borrow::Borrow;
use core::cell::LazyCell;
use core::num::NonZero;
use core::str::Utf8Error;
use core::{fmt, iter};
use std::collections::BTreeMap;
use std::error::Report;
use std::sync::Arc;

use hayro::hayro_interpret::TransformExt as _;
use hayro_syntax::object::dict::keys::{ID, KIDS, LAST_MODIFIED, PIECE_INFO, PRIVATE, STD_CF, USER_UNIT};
use hayro_syntax::page::Page;
use hayro_syntax::{DecryptionError, LoadPdfError, Pdf};
use itertools::Either;
use jiff::Timestamp;
use krilla::configure::{Accessibility, Archival, ConfigurationError, Validators};
use krilla::error::KrillaError;
use krilla::icc::ICCProfile;
use krilla::{geom, pdf};
use kurbo::{Affine, Rect, Size};
use lopdf::encryption::crypt_filters::{Aes128CryptFilter, Aes256CryptFilter, CryptFilter};
use lopdf::{Dictionary, EncryptionState, EncryptionVersion, IncrementalDocument, LoadOptions, Object, ObjectId, Permissions, StringFormat, decode_text_string, dictionary, text_string};
use moxcms::{CmsError, ColorProfile, DataColorSpace, ProfileClass};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use pdf_oxide::PdfDocument;
use pdf_oxide::compliance::{PdfALevel, PdfUaLevel, PdfXLevel, XComplianceError};
use pdf_oxide::editor::{DocumentEditor, EncryptionAlgorithm, EncryptionConfig, SaveOptions};
use pdf_oxide::encryption::generate_file_id;
use pdf_oxide::ocr::OcrError;
use rand::RngExt as _;
use rand_core::CryptoRng;
use rasm_drawing::{LineworkError, Resolution};
use rasn::error::{DecodeError, EncodeError};
use rasn::types::Enumerated as _;
use rasn_cms::tsp::PkiStatus;
use secrecy::{ExposeSecret as _, SecretString};
use typed_floats::InvalidNumber;
use uom::si::linear_number_density::per_inch;
use validated::Validated;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PDFXID_NAMESPACE: &str = "http://www.npes.org/pdfx/ns/id/";
const GTS_PDFX_VERSION: &str = "GTS_PDFXVersion";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, derive_more::Debug, derive_more::Deref)]
pub struct Document {
    #[deref(forward)]
    #[debug(skip)]
    pdf: Arc<Pdf>,
    #[debug(skip)]
    password: Option<SecretString>,
}

impl Document {
    pub fn new(bytes: Vec<u8>, password: Option<&SecretString>) -> Result<Self, PdfError> {
        match password {
            Some(secret) => Pdf::new_with_password(bytes, secret.expose_secret()),
            None => Pdf::new(bytes),
        }
        .map(|pdf| Self { pdf: Arc::new(pdf), password: password.cloned() })
        .map_err(PdfError::Load)
    }
}

#[derive(Debug, Clone)]
pub struct OutputIntent {
    pub mut(self) data: Arc<[u8]>,
    pub mut(self) profile: Arc<ColorProfile>,
    icc: ICCProfile<4>,
}

impl OutputIntent {
    pub fn new(data: Arc<[u8]>) -> Result<Self, PdfError> {
        let profile = ColorProfile::new_from_slice(&data)?;
        (profile.profile_class == ProfileClass::OutputDevice && profile.color_space == DataColorSpace::Cmyk).ok_or(PdfError::Intent)?;
        ICCProfile::new(&data).ok_or(PdfError::Intent).map(|icc| Self { data, profile: Arc::new(profile), icc })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display, strum::EnumDiscriminants)]
#[strum_discriminants(name(Family), derive(Hash, derive_more::Display))]
pub enum Standard {
    Archival(PdfALevel),
    Accessibility(PdfUaLevel),
    Press(PdfXLevel),
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Subject {
    #[display("element {index} of layer {layer} on page {page}")]
    Element {
        page: usize,
        layer: Arc<str>,
        index: usize,
    },
    #[display("page {_0}")]
    Page(usize),
    #[display("part {_0}")]
    Part(usize),
    #[display("metadata")]
    Metadata,
    #[display("outline")]
    Outline,
    #[display("optional content configuration")]
    Configuration,
    #[display("optional content group {_0}")]
    Group(usize),
    Standard(Standard),
}

impl Subject {
    pub(crate) fn element(page: usize, layer: Arc<str>) -> impl Fn(usize) -> Self { move |index| Self::Element { page, layer: layer.clone(), index } }

    pub(crate) fn located<E>(self) -> impl FnOnce(NEVec<E>) -> NEVec<(Self, PdfError)>
    where PdfError: From<E> {
        move |errors| errors.into_nonempty_iter().map(|error| (self.clone(), PdfError::from(error))).collect()
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Refusal {
    #[display("raster fails to decode")]
    Decode,
    #[display("text reaches the writer unshaped")]
    Unshaped,
    #[display("metadata holds no element")]
    Metadata,
    #[display("label names two pages")]
    Label,
    #[display("outline entry names no page and no label")]
    Destination,
    #[display("attachment is embedded twice")]
    Attachment,
    #[display("measure unit names no length")]
    Unit,
    #[display("layer prints and views differently under a standard forbidding usage application")]
    Usage,
}

#[derive(Debug, thiserror::Error)]
pub enum PdfError {
    #[error(transparent)]
    Structure(#[from] lopdf::Error),
    #[error(transparent)]
    Engine(#[from] pdf_oxide::Error),
    #[error(transparent)]
    Writer(#[from] KrillaError),
    #[error("{}", fmt::from_fn(|formatter| {
        let standards = |validators: Validators| fmt::from_fn(move |list| {
            let archival = validators.archival().map_or("no archival standard", Archival::as_str);
            let accessibility = validators.accessibility().map_or("no accessibility standard", Accessibility::as_str);
            write!(list, "{archival} and {accessibility}")
        });
        match .0 {
            ConfigurationError::NoOverlappingValidatorsRange(validators) => write!(formatter, "{} share no PDF version", standards(*validators)),
            ConfigurationError::VersionDoesNotMatchValidatorsRange(version, validators) => write!(formatter, "{} lies outside the versions {} allow", version.as_str(), standards(*validators)),
        }
    }))]
    Configuration(ConfigurationError),
    #[error("{}", match .0 {
        LoadPdfError::Decryption(DecryptionError::PasswordProtected) => "document opens only with its password",
        LoadPdfError::Decryption(DecryptionError::InvalidEncryption) => "document encryption dictionary is malformed",
        LoadPdfError::Decryption(DecryptionError::UnsupportedAlgorithm) => "document encryption uses an unsupported algorithm",
        LoadPdfError::Invalid => "bytes hold no readable PDF",
    })]
    Load(LoadPdfError),
    #[error(transparent)]
    Linework(#[from] LineworkError),
    #[error(transparent)]
    Width(InvalidNumber),
    #[error(transparent)]
    Svg(#[from] usvg::Error),
    #[error(transparent)]
    Image(#[from] image::ImageError),
    #[error(transparent)]
    Tiff(#[from] tiff::TiffError),
    #[error(transparent)]
    Resize(#[from] fast_image_resize::ResizeError),
    #[error(transparent)]
    ImageBuffer(#[from] fast_image_resize::ImageBufferError),
    #[error(transparent)]
    Profile(#[from] CmsError),
    #[error(transparent)]
    Compare(#[from] image_compare::CompareError),
    #[error(transparent)]
    Xml(#[from] xot::Error),
    #[error(transparent)]
    Decode(#[from] DecodeError),
    #[error(transparent)]
    Encode(#[from] EncodeError),
    #[error(transparent)]
    Text(#[from] Utf8Error),
    #[error(transparent)]
    Http(#[from] reqwest::Error),
    #[error(transparent)]
    Recognition(#[from] OcrError),
    #[error("{refusal}: {name}")]
    Named { name: Arc<str>, refusal: Refusal },
    #[error("page {index} lies past the {count} pages of the document")]
    Page { index: usize, count: usize },
    #[error("area of {} by {} encloses nothing", .0.width(), .0.height())]
    Area(Rect),
    #[error("font data of {family} holds no face {index}")]
    Font { family: Arc<str>, index: u32 },
    #[error("document holds no optional content group {} {} R", .0.0, .0.1)]
    Group(ObjectId),
    #[error("PDF metadata cannot represent year {0}")]
    Year(i16),
    #[error("profile describes no CMYK output device")]
    Intent,
    #[error("{0} needs output the writer cannot produce")]
    Press(PdfXLevel),
    #[error("document claims {family} conformance {claim}, which no validator checks")]
    Claim { family: Family, claim: Arc<str> },
    #[error("page label range at page {0} numbers from zero, where ISO 32000 starts at one")]
    Numbering(usize),
    #[error("timestamp authority answered {}", fmt::from_fn(|formatter| match .0 {
        Some(status) => write!(formatter, "status {}", status.discriminant()),
        None => formatter.write_str("no RFC 3161 token"),
    }))]
    Timestamp(Option<PkiStatus>),
    #[error("timestamp token stamps other bytes")]
    Imprint,
    #[error("raster of {width} by {height} pixels exceeds addressable memory")]
    Raster { width: u64, height: u64 },
    #[error("document is encrypted, and the signer appends its signature dictionary unencrypted")]
    Encrypted,
    #[error("document holds {0} signatures, and filling rewrites the whole file, which invalidates them")]
    Signed(NonZero<usize>),
    #[error("{level} validator refused the claim{}", fmt::from_fn(|formatter| errors.iter().try_for_each(|error| write!(formatter, "\n{error}"))))]
    Nonconforming { level: PdfXLevel, errors: Vec<XComplianceError> },
    #[error("refused{}", fmt::from_fn(|formatter| .0.iter().try_for_each(|(subject, error)| write!(formatter, "\n{subject}: {}", Report::new(error)))))]
    Refused(NEVec<(Subject, Self)>),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn save<R>(document: &Document, options: SaveOptions, generator: &mut R) -> Result<Vec<u8>, PdfError>
where R: CryptoRng + ?Sized {
    match &options {
        SaveOptions { incremental: true, compress: false, linearize: false, garbage_collect: false, encryption: None } => plain(document),
        SaveOptions { encryption: None, .. } => Ok(editor(document)?.save_to_bytes_with_options(options)?),
        SaveOptions { encryption: Some(EncryptionConfig { user_password, owner_password, algorithm, permissions }), .. } => {
            let key = LazyCell::new(|| generator.random::<[u8; 32]>());
            let permissions = Permissions::from_bits_truncate(u64::from(permissions.to_bits().cast_unsigned()));
            let filters = |filter: Arc<dyn CryptFilter>| BTreeMap::from([(STD_CF.to_vec(), filter)]);
            encrypted(&editor(document)?.save_to_bytes_with_options(SaveOptions { encryption: None, ..options })?, None, |structure| {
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

pub fn fields(document: &Document, application: &str) -> Result<Vec<BTreeMap<Arc<str>, Arc<str>>>, PdfError> {
    let structure = structure(document)?;
    let path = [PIECE_INFO, application.as_bytes(), PRIVATE];
    let entry = |(key, value): (&Vec<u8>, &Object)| {
        Validated::from(str::from_utf8(key).map(Arc::from).map_err(PdfError::from))
            .map2(Validated::from(resolved(&structure, value).and_then(decode_text_string).map(Arc::from).map_err(PdfError::from)), |key, value| (key, value))
    };
    structure
        .page_iter()
        .enumerate()
        .map(|(index, page)| {
            structure
                .get_dictionary(page)
                .and_then(|sheet| nested(&structure, sheet, &path))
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
    let prior = structure(document)?;
    let sheets = prior.page_iter().collect::<Vec<_>>();
    let placed = pages
        .into_iter()
        .map(|(index, fields)| sheets.get(index).copied().map(|sheet| (sheet, fields)).ok_or((Subject::Page(index), PdfError::Page { index, count: sheets.len() })))
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(PdfError::Refused)?;
    let changed = placed.into_iter().try_fold(BTreeMap::<ObjectId, Dictionary>::new(), |mut changed, (page, fields)| {
        let reference = Object::Reference(page);
        let (resolved, original) = prior.dereference(&reference)?;
        let id = resolved.unwrap_or(page);
        let sheet = changed.get(&id).map_or_else(|| original.as_dict(), Ok)?;
        changed.extend(edited_fields(&prior, sheet, application, fields.borrow(), modified)?.map(|sheet| (id, sheet)));
        Ok::<_, lopdf::Error>(changed)
    })?;
    revised(document, prior, changed.into_iter().map(|(id, sheet)| (id, Object::Dictionary(sheet))))
}

fn edited_fields(structure: &lopdf::Document, sheet: &Dictionary, application: &str, fields: &BTreeMap<Arc<str>, Arc<str>>, modified: Timestamp) -> Result<Option<Dictionary>, lopdf::Error> {
    let application = application.as_bytes();
    let pieces = nested(structure, sheet, &[PIECE_INFO])?;
    Ok((!fields.is_empty() || pieces.is_some_and(|pieces| pieces.has(application))).then(|| {
        let mut pieces = pieces.cloned().unwrap_or_default();
        let stamp = Object::string_literal(modified.strftime("D:%Y%m%d%H%M%SZ").to_string());
        if fields.is_empty() {
            drop(pieces.remove(application));
        } else {
            pieces.set(application, dictionary! { LAST_MODIFIED => stamp.clone(), PRIVATE => fields.iter().map(|(key, value)| (key.as_bytes(), text_string(value))).collect::<Dictionary>() });
        }
        let mut updated = sheet.clone();
        if pieces.is_empty() {
            drop(updated.remove(PIECE_INFO));
        } else {
            updated.set(PIECE_INFO, pieces);
        }
        updated.set(LAST_MODIFIED, stamp);
        updated
    }))
}

fn structure(document: &Document) -> Result<lopdf::Document, PdfError> {
    lopdf::Document::load_mem_with_options(document.data().as_ref(), LoadOptions { password: document.password.as_ref().map(|secret| secret.expose_secret().to_owned()), ..LoadOptions::default() })
        .map_err(PdfError::from)
}

fn plain(document: &Document) -> Result<Vec<u8>, PdfError> {
    if lopdf::Document::load_metadata_mem(document.data().as_ref())?.encrypted {
        let mut bytes = Vec::new();
        structure(document)?.save_to(&mut bytes).map_err(lopdf::Error::from)?;
        Ok(bytes)
    } else {
        Ok(document.data().as_ref().to_vec())
    }
}

fn engine(document: &Document) -> Result<PdfDocument, PdfError> { PdfDocument::from_bytes(plain(document)?).map_err(PdfError::from) }

fn editor(document: &Document) -> Result<DocumentEditor, PdfError> { DocumentEditor::from_bytes(plain(document)?).map_err(PdfError::from) }

fn saved(mut structure: lopdf::Document) -> Result<Document, PdfError> {
    let mut bytes = Vec::new();
    structure.save_to(&mut bytes).map_err(lopdf::Error::from)?;
    Document::new(bytes, None)
}

fn revised(document: &Document, prior: lopdf::Document, edits: impl IntoIterator<Item = (ObjectId, Object)>) -> Result<Document, PdfError> {
    let changed = edits.into_iter().filter(|(id, object)| prior.objects.get(id) != Some(object)).collect();
    let mut update = IncrementalDocument::create_from(document.data().as_ref().to_vec(), prior);
    update.new_document.objects = changed;
    let mut bytes = Vec::new();
    update.save_to(&mut bytes).map_err(lopdf::Error::from)?;
    Document::new(bytes, document.password.as_ref())
}

fn sealed(document: &Document, bytes: Vec<u8>) -> Result<Document, PdfError> {
    let source = structure(document)?;
    match source.encryption_state {
        None => Document::new(bytes, None),
        Some(state) => Document::new(encrypted(&bytes, source.trailer.as_hashmap().get(ID), |_| Ok(state))?, document.password.as_ref()),
    }
}

fn encrypted(bytes: &[u8], identifier: Option<&Object>, state: impl FnOnce(&lopdf::Document) -> Result<EncryptionState, lopdf::Error>) -> Result<Vec<u8>, PdfError> {
    let mut structure = lopdf::Document::load_mem(bytes)?;
    structure.trailer.set(ID, identifier.cloned().unwrap_or_else(|| Object::Array(<[_; 2]>::from(generate_file_id()).map(|part| Object::String(part, StringFormat::Hexadecimal)).into())));
    let state = state(&structure)?;
    structure.encrypt(&state)?;
    let mut encrypted = Vec::new();
    structure.save_to(&mut encrypted).map_err(lopdf::Error::from)?;
    Ok(encrypted)
}

fn extent(size: Size) -> Result<geom::Size, PdfError> { geom::Size::from_wh(size.width.cast::<f32>(), size.height.cast::<f32>()).ok_or(PdfError::Area(size.to_rect())) }

fn embedded(document: &Document) -> Result<pdf::PdfDocument, PdfError> {
    pdf::Pdf::new(Arc::new(plain(document)?)).ok().map(|source| pdf::PdfDocument::new(Arc::new(source))).ok_or(PdfError::Load(LoadPdfError::Invalid))
}

fn page(document: &Document, index: usize) -> Result<&Page<'_>, PdfError> {
    let pages = document.pages();
    pages.get(index).ok_or(PdfError::Page { index, count: pages.len() })
}

fn per_point(resolution: Resolution) -> f64 { resolution.get::<per_inch>() / 72.0 }

fn frame(page: &Page<'_>) -> (Affine, Size) {
    let unit = page.raw().get::<f64>(USER_UNIT).filter(|unit| unit.is_normal() && unit.is_sign_positive()).unwrap_or(1.0);
    let (width, height) = page.render_dimensions();
    (Affine::scale(unit) * page.initial_transform(true).to_kurbo(), Size::new(f64::from(width) * unit, f64::from(height) * unit))
}

fn resolved<'held>(structure: &'held lopdf::Document, object: &'held Object) -> Result<&'held Object, lopdf::Error> {
    static NULL: Object = Object::Null;
    match structure.dereference(object) {
        Err(lopdf::Error::ObjectNotFound(_)) => Ok(&NULL),
        found => found.map(|(_, target)| target),
    }
}

fn entry<'held>(structure: &'held lopdf::Document, holder: &'held Dictionary, key: impl AsRef<[u8]>) -> Result<Option<&'held Object>, lopdf::Error> {
    Ok(holder.as_hashmap().get(key.as_ref()).map(|value| resolved(structure, value)).transpose()?.filter(|value| !value.is_null()))
}

fn nested<'held>(structure: &'held lopdf::Document, holder: &'held Dictionary, path: &[&[u8]]) -> Result<Option<&'held Dictionary>, lopdf::Error> {
    path.iter().try_fold(Some(holder), |found, key| found.map(|parent| entry(structure, parent, key)?.map(Object::as_dict).transpose()).transpose().map(Option::flatten))
}

fn leaves<K, F>(structure: &lopdf::Document, root: &Dictionary, list: &[u8], key: &F) -> Result<Vec<(K, Object)>, lopdf::Error>
where F: Fn(&Object) -> Result<K, lopdf::Error> {
    #[stacksafe::stacksafe]
    fn walked<K, F>(structure: &lopdf::Document, node: &Dictionary, list: &[u8], key: &F, path: &imbl::HashSet<ObjectId>) -> Result<Vec<(K, Object)>, lopdf::Error>
    where F: Fn(&Object) -> Result<K, lopdf::Error> {
        let own = entry(structure, node, list)?
            .map(Object::as_array)
            .transpose()?
            .into_iter()
            .flat_map(|pairs| pairs.as_chunks::<2>().0)
            .map(|[name, value]| key(name).map(|name| Either::Left(iter::once((name, value.clone())))));
        let kids = entry(structure, node, KIDS)?.map(Object::as_array).transpose()?.into_iter().flatten().map(|child| {
            let id = child.as_reference()?;
            (!path.contains(&id)).ok_or(lopdf::Error::ReferenceCycle(id))?;
            walked(structure, structure.get_dictionary(id)?, list, key, &path.update(id)).map(|nested| Either::Right(nested.into_iter()))
        });
        itertools::Itertools::flatten_ok(own.chain(kids)).collect::<Result<_, _>>()
    }
    walked(structure, root, list, key, &imbl::HashSet::new())
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod authoring;
mod conformance;
mod editing;
mod extraction;
mod layers;
mod measurement;
mod navigation;
mod proofs;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use authoring::standards::{Press, Standards};
pub use authoring::{Options, author, scan};
pub use conformance::{Verdict, claims, convert, validate};
pub use editing::annotations::{Finish, Redaction, fill, form_fields, redact};
pub use editing::assembly::{Part, assemble, split};
pub use editing::overlay::overlay;
pub use editing::signing::{Authority, Level, sign};
pub use extraction::{Paths, extract, paths, recognize};
pub use layers::{Group, groups, set};
pub use measurement::{Measure, locate, measures};
pub use navigation::{Navigation, label, read};
pub use proofs::{Appearance, Drawn, Raster, compare, render, svg};
