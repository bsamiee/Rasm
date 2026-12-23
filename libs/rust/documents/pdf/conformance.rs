use core::borrow::Borrow;
use core::iter;
use core::ops::ControlFlow;
use std::sync::Arc;

use hayro_syntax::object::dict::keys::{INFO, METADATA};
use itertools::Itertools as _;
use krilla::icc::ICCProfile;
use lopdf::decode_text_string;
use moxcms::{ColorProfile, DataColorSpace, ProfileClass};
use nonempty_collections::NEVec;
use pdf_oxide::compliance::{
    ConversionConfig, ConversionResult, PdfAConverter, PdfALevel, PdfUaLevel, PdfXLevel, UaValidationResult, ValidationResult, XValidationResult, validate_pdf_a, validate_pdf_ua, validate_pdf_x,
};
use validated::Validated;
use xot::{Element, Xot};

use crate::objects::{entry, nested, stream_content};
use crate::{Document, PdfError, Subject};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const GTS_PDFX_VERSION: &str = "GTS_PDFXVersion";
pub(crate) const PDFXID_NAMESPACE: &str = "http://www.npes.org/pdfx/ns/id/";

// --- [TYPES] ---------------------------------------------------------------------------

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
    let (standards, unsupported) = declared(document.structure()?)?;
    NEVec::try_from_vec(unsupported).map_or(Ok(standards), Err).map_err(Subject::Metadata.located()).map_err(PdfError::Refused)
}

pub(crate) fn declared(structure: &lopdf::Document) -> Result<(Vec<Standard>, Vec<PdfError>), PdfError> {
    const PDFAID_NAMESPACE: &str = "http://www.aiim.org/pdfa/ns/id/";
    const PDFUAID_NAMESPACE: &str = "http://www.aiim.org/pdfua/ns/id/";

    let packet = entry(structure, structure.catalog()?, METADATA)?.map(|metadata| metadata.as_stream().and_then(stream_content)).transpose()?;
    let mut xot = Xot::new();
    let root = packet.as_deref().map(|bytes| -> Result<_, PdfError> { Ok(xot.parse(str::from_utf8(bytes)?).map_err(xot::Error::from)?) }).transpose()?;
    let names = [(PDFAID_NAMESPACE, "part"), (PDFAID_NAMESPACE, "conformance"), (PDFUAID_NAMESPACE, "part"), (PDFXID_NAMESPACE, GTS_PDFX_VERSION)]
        .map(|(namespace, local)| xot.namespace(namespace).and_then(|uri| xot.name_ns(local, uri)));
    let property = |node, name| match (name, xot.element(node).map(Element::name)) {
        (Some(name), Some(element)) if name == element => xot.get_attribute(node, name).or_else(|| xot.text_content_str(node)),
        (Some(name), _) => xot.get_attribute(node, name),
        (None, _) => None,
    };
    let (ControlFlow::Break(found) | ControlFlow::Continue(found)) = root.into_iter().flat_map(|root| xot.descendants(root)).try_fold([None; 4], |mut found, node| {
        iter::zip(&mut found, names).filter(|(value, _)| value.is_none()).for_each(|(value, name)| {
            *value = property(node, name).map(str::trim);
        });
        match found {
            found if iter::zip(found, names).all(|(value, name)| value.is_some() || name.is_none()) => ControlFlow::Break(found),
            _ => ControlFlow::Continue(found),
        }
    });

    let [archival, conformance, accessibility, press] = found;
    let press = match press {
        Some(version) => Some(version.to_owned()),
        None => nested(structure, &structure.trailer, &[INFO])?
            .and_then(|information| entry(structure, information, GTS_PDFX_VERSION).transpose())
            .map(|version| version.and_then(decode_text_string))
            .transpose()?,
    };

    let unsupported = |family: Family, claim: String| PdfError::Claim { family, claim: Arc::from(claim) };
    Ok([
        archival
            .map(|part| PdfALevel::from_xmp(part, conformance.unwrap_or_default()).map(Standard::Archival).ok_or_else(|| unsupported(Family::Archival, iter::once(part).chain(conformance).collect()))),
        accessibility.map(|part| {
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
