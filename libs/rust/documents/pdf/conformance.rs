use core::borrow::Borrow;
use core::iter;
use std::sync::Arc;

use hayro_syntax::object::dict::keys::{INFO, METADATA};
use itertools::Itertools as _;
use krilla::icc::ICCProfile;
use lopdf::{Stream, decode_text_string};
use moxcms::{ColorProfile, DataColorSpace, ProfileClass};
use nonempty_collections::NEVec;
use pdf_oxide::compliance::{
    ConversionConfig, ConversionResult, PdfAConverter, PdfALevel, PdfUaLevel, PdfXLevel, UaValidationResult, ValidationResult, XValidationResult, validate_pdf_a, validate_pdf_ua, validate_pdf_x,
};
use validated::Validated;
use xot::{Element, Xot};

use crate::objects::{entry, nested};
use crate::{Document, PdfError, Subject};

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const PDFXID_NAMESPACE: &str = "http://www.npes.org/pdfx/ns/id/";
pub(crate) const GTS_PDFX_VERSION: &str = "GTS_PDFXVersion";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct OutputIntent {
    pub mut(self) data: Arc<[u8]>,
    pub mut(self) profile: Arc<ColorProfile>,
    pub(crate) icc: ICCProfile<4>,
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

#[derive(Debug, Clone)]
pub enum Verdict {
    Archival(ValidationResult),
    Accessibility(UaValidationResult),
    Press(XValidationResult),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn claims(document: &Document) -> Result<Vec<Standard>, PdfError> {
    let (standards, unsupported) = declared(&document.structure()?)?;
    NEVec::try_from_vec(unsupported).map_or(Ok(standards), Err).map_err(Subject::Metadata.located()).map_err(PdfError::Refused)
}

pub(crate) fn declared(structure: &lopdf::Document) -> Result<(Vec<Standard>, Vec<PdfError>), PdfError> {
    const PDFAID_NAMESPACE: &str = "http://www.aiim.org/pdfa/ns/id/";
    const PDFUAID_NAMESPACE: &str = "http://www.aiim.org/pdfua/ns/id/";
    const PART: &str = "part";
    let packet = entry(structure, structure.catalog()?, METADATA)?.map(|metadata| metadata.as_stream().and_then(Stream::get_plain_content)).transpose()?;
    let mut xot = Xot::new();
    let root = packet.map(|bytes| str::from_utf8(&bytes).map_err(PdfError::from).and_then(|text| xot.parse(text).map_err(|source| PdfError::Xml(source.into())))).transpose()?;
    let property = |namespace: &str, local: &str| {
        let name = xot.namespace(namespace).and_then(|uri| xot.name_ns(local, uri))?;
        root.into_iter()
            .flat_map(|held| xot.descendants(held))
            .find_map(|node| match (xot.get_attribute(node, name), xot.element(node).map(Element::name)) {
                (Some(value), _) => Some(value),
                (None, element) if element == Some(name) => xot.text_content_str(node),
                (None, _) => None,
            })
            .map(str::trim)
    };
    let press = match property(PDFXID_NAMESPACE, GTS_PDFX_VERSION) {
        Some(version) => Some(version.to_owned()),
        None => nested(structure, &structure.trailer, &[INFO])?
            .and_then(|information| entry(structure, information, GTS_PDFX_VERSION).transpose())
            .map(|version| version.and_then(decode_text_string))
            .transpose()?,
    };
    let unsupported = |family: Family, claim: String| PdfError::Claim { family, claim: Arc::from(claim) };
    Ok([
        property(PDFAID_NAMESPACE, PART).map(|part| {
            let conformance = property(PDFAID_NAMESPACE, "conformance");
            PdfALevel::from_xmp(part, conformance.unwrap_or_default()).map(Standard::Archival).ok_or_else(|| unsupported(Family::Archival, iter::once(part).chain(conformance).collect()))
        }),
        property(PDFUAID_NAMESPACE, PART).map(|part| {
            [PdfUaLevel::Ua1, PdfUaLevel::Ua2].into_iter().find(|level| level.xmp_part() == part).map(Standard::Accessibility).ok_or_else(|| unsupported(Family::Accessibility, part.to_owned()))
        }),
        press.map(|version| PdfXLevel::from_gts_version(&version).map(Standard::Press).ok_or_else(move || unsupported(Family::Press, version))),
    ]
    .into_iter()
    .flatten()
    .partition_result())
}

pub fn validate<S>(document: &Document, standards: S) -> Result<Vec<Verdict>, PdfError>
where S: IntoIterator<Item: Borrow<Standard>> {
    let mut engine = document.engine()?;
    standards
        .into_iter()
        .map(|standard| {
            let standard = *standard.borrow();
            match standard {
                Standard::Archival(level) => validate_pdf_a(&mut engine, level).map(Verdict::Archival),
                Standard::Accessibility(level) => validate_pdf_ua(&mut engine, level).map(Verdict::Accessibility),
                Standard::Press(level) => validate_pdf_x(&mut engine, level).map(Verdict::Press),
            }
            .map_err(|source| (Subject::Standard(standard), PdfError::Engine(source)))
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(PdfError::Refused)
}

pub fn convert(document: &Document, level: PdfALevel, config: ConversionConfig) -> Result<(Document, ConversionResult), PdfError> {
    let mut engine = document.engine()?;
    let result = PdfAConverter::new(level).with_config(config).convert(&mut engine)?;
    Document::new(engine.source_bytes, None).map(|converted| (converted, result))
}
