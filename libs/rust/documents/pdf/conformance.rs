use core::borrow::Borrow;
use core::iter;
use std::borrow::Cow;
use std::sync::Arc;

use hayro_syntax::object::dict::keys::{DEST_OUTPUT_PROFILE, INFO, N, OUTPUT_CONDITION, OUTPUT_CONDITION_IDENTIFIER, OUTPUT_INTENT, OUTPUT_INTENTS, S, TYPE};
use itertools::Itertools as _;
use krilla::configure::Archival;
use krilla::icc::ICCProfile;
use lopdf::{Dictionary, Object, ObjectId, Stream, decode_text_string, dictionary, text_string};
use moxcms::{ColorProfile, DataColorSpace, ProfileClass, ProfileText};
use pdf_oxide::compliance::{
    ComplianceError, ComplianceStatus, ConversionConfig, ConversionError, ConversionResult, ErrorCode, PdfAConverter, PdfALevel, PdfUaLevel, PdfXLevel, UaComplianceError, UaErrorCode,
    UaValidationResult, ValidationResult, XComplianceError, XErrorCode, XValidationResult, validate_pdf_a, validate_pdf_ua, validate_pdf_x,
};
use validated::Validated;
use xmp_writer::Namespace;

use crate::metadata::{self, Xmp};
use crate::objects::{entry, nested, place, streams};
use crate::{Document, PdfError, Subject};

// --- [VALUES] --------------------------------------------------------------------------

const ENGINEERING_VERSION: &str = "ISO_PDFEVersion";
pub(crate) const GTS_PDFX_VERSION: &str = "GTS_PDFXVersion";
const PRESS_CONFORMANCE: &str = "GTS_PDFXConformance";
const VARIABLE_PRINT_REVISION: &str = "GTS_PDFVTRev";
const VARIABLE_PRINT_VERSION: &str = "GTS_PDFVTVersion";

const ACCESSIBILITY_PROPERTIES: [&str; 4] = ["part", "rev", "amd", "corr"];
const ARCHIVAL_PROPERTIES: [&str; 5] = ["part", "conformance", "rev", "amd", "corr"];
const PRESS_PROPERTIES: [&str; 3] = [GTS_PDFX_VERSION, PRESS_CONFORMANCE, "rev"];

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

    pub(crate) fn dictionary(&self, structure: &mut lopdf::Document) -> Result<Dictionary, PdfError> {
        const CUSTOM: &str = "Custom";
        let description = match &self.profile.description {
            Some(ProfileText::PlainString(text)) => text.as_str(),
            Some(ProfileText::Localizable(strings)) => strings.first().map_or(CUSTOM, |string| string.value.as_str()),
            Some(ProfileText::Description(description)) => description.ascii_string.as_str(),
            None => CUSTOM,
        };
        let existing = structure
            .objects
            .iter()
            .filter_map(|(&id, object)| match object {
                Object::Stream(stream) if matches!(stream.dict.as_hashmap().get(N), Some(Object::Integer(4))) => Some((id, stream)),
                _ => None,
            })
            .map(|(id, stream)| streams::content(structure, stream).map(|bytes| (id, bytes)))
            .process_results(|mut profiles| profiles.find(|(_, bytes)| bytes.as_ref() == self.data.as_ref()).map(|(id, _)| id))?;
        let profile = existing.map_or_else(
            || {
                let mut stream = Stream::new(dictionary! { N => 4 }, self.data.to_vec());
                stream.compress()?;
                structure.try_add_object(stream)
            },
            Ok,
        )?;
        Ok(dictionary! {
            TYPE => Object::Name(OUTPUT_INTENT.to_vec()),
            S => "GTS_PDFX",
            OUTPUT_CONDITION_IDENTIFIER => text_string(CUSTOM),
            OUTPUT_CONDITION => text_string(description),
            INFO => text_string(description),
            DEST_OUTPUT_PROFILE => profile,
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display, strum::EnumDiscriminants)]
#[strum_discriminants(name(Family), derive(Hash, derive_more::Display))]
pub enum Standard {
    #[display("{}", _0.as_str())]
    Archival(Archival),
    Accessibility(PdfUaLevel),
    Press(PdfXLevel),
}

#[derive(Debug, Clone)]
pub enum Verdict {
    Archival(ValidationResult),
    Accessibility(UaValidationResult),
    Press(XValidationResult),
    Unsupported(Standard),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn output_intents(structure: &lopdf::Document, page: ObjectId) -> Result<&[Object], lopdf::Error> {
    let page = entry(structure, structure.get_dictionary(page)?, OUTPUT_INTENTS)?.map(Object::as_array).transpose()?;
    match page.filter(|items| !items.is_empty()) {
        Some(items) => Ok(items),
        None => entry(structure, structure.catalog()?, OUTPUT_INTENTS)?.map(Object::as_array).transpose().map(|items| items.map_or(&[][..], Vec::as_slice)),
    }
}

// --- [IDENTIFICATION]

pub fn claims(document: &Document) -> Result<impl Iterator<Item = Result<Standard, PdfError>> + use<>, PdfError> { document.structure().and_then(declared) }

pub(crate) fn declared(structure: &lopdf::Document) -> Result<impl Iterator<Item = Result<Standard, PdfError>> + use<>, PdfError> {
    let packet = metadata::packet(structure)?;
    let xmp = packet.as_ref();
    let archival = identification(xmp, Family::Archival, Namespace::PdfAId.url(), ARCHIVAL_PROPERTIES, |[part, variant, revision, amendment, correction]| {
        let levels = [Archival::A1_A, Archival::A1_B, Archival::A2_A, Archival::A2_B, Archival::A2_U, Archival::A3_A, Archival::A3_B, Archival::A3_U, Archival::A4, Archival::A4F, Archival::A4E];
        let number = part?;
        let conforms = |kind: &str| variant.map_or(kind.is_empty(), |value| kind.eq_ignore_ascii_case(value));
        let level = levels.into_iter().find(|&level| archival_id(level).is_some_and(|(id, kind)| id == number && conforms(kind)))?;
        let current = match level {
            Archival::A4 | Archival::A4E | Archival::A4F => revision == Some("2020") && correction.is_none_or(str::is_empty),
            Archival::A1_A | Archival::A1_B => revision.is_none_or(str::is_empty) && matches!(correction, None | Some("" | "1:2007" | "2:2011")),
            _ => revision.is_none_or(str::is_empty) && correction.is_none_or(str::is_empty),
        };
        (amendment.is_none_or(str::is_empty) && current).then_some(Standard::Archival(level))
    });
    let accessibility = identification(xmp, Family::Accessibility, Namespace::PdfUAId.url(), ACCESSIBILITY_PROPERTIES, |[part, revision, amendment, correction]| {
        let level = [PdfUaLevel::Ua1, PdfUaLevel::Ua2].into_iter().find(|level| Some(level.xmp_part()) == part)?;
        let edition = match level {
            PdfUaLevel::Ua1 => None,
            PdfUaLevel::Ua2 => Some("2024"),
        };
        (revision == edition && amendment.is_none_or(str::is_empty) && correction.is_none_or(str::is_empty)).then_some(Standard::Accessibility(level))
    });
    let press = identification(xmp, Family::Press, Namespace::PdfXId.url(), PRESS_PROPERTIES, |[version, conformance, revision]| {
        let level = press_level(version?, conformance)?;
        let edition = match level {
            PdfXLevel::X6 => Some(level.iso_standard().rsplit_once(':')?.1),
            _ => None,
        };
        (revision == edition).then_some(Standard::Press(level))
    });
    let press = match press {
        Some(identified) => Some(identified),
        None => legacy_press(structure)?,
    };
    Ok([archival, accessibility, press].into_iter().flatten())
}

fn legacy_press(structure: &lopdf::Document) -> Result<Option<Result<Standard, PdfError>>, lopdf::Error> {
    let info = nested(structure, &structure.trailer, &[INFO])?;
    let [version, conformance] =
        [GTS_PDFX_VERSION, PRESS_CONFORMANCE].try_map(|key| info.and_then(|dictionary| entry(structure, dictionary, key).transpose()).map(|object| decode_text_string(object?)).transpose())?;
    Ok(version.map(|value| {
        press_level(&value, conformance.as_deref())
            .filter(|level| matches!(level, PdfXLevel::X1a2001 | PdfXLevel::X1a2003 | PdfXLevel::X32002 | PdfXLevel::X32003))
            .map(Standard::Press)
            .ok_or_else(|| unsupported(Family::Press, &value))
    }))
}

fn press_level(version: &str, conformance: Option<&str>) -> Option<PdfXLevel> {
    let level = PdfXLevel::from_gts_version(version)?;
    let expected = level.gts_pdfx_version();
    let identified = match (version.trim(), level) {
        ("PDF/X-1:2001", PdfXLevel::X1a2001) => conformance?.trim() == expected,
        (name, _) => name == expected && conformance.is_none_or(|value| value.is_empty() || value.trim() == expected),
    };
    identified.then_some(level)
}

fn archival_id(level: Archival) -> Option<(&'static str, &'static str)> { level.as_str().strip_prefix("PDF/A-").and_then(|level| level.split_at_checked(1)) }

fn identification<const N: usize>(
    packet: Option<&Xmp>,
    family: Family,
    namespace: &str,
    keys: [&str; N],
    interpret: impl FnOnce([Option<&str>; N]) -> Option<Standard>,
) -> Option<Result<Standard, PdfError>> {
    let packet = packet?;
    let fields = keys.map(|key| {
        let values = packet.text((namespace, key)).map(|value| value.map_or("<structured value>", str::trim));
        match values.at_most_one() {
            Ok(single) => single.map(Cow::Borrowed),
            Err(multiple) => Some(Cow::Owned(multiple.unique().join(" / "))),
        }
    });
    fields.iter().any(Option::is_some).then_some(())?;
    let values = fields.each_ref().map(Option::as_deref);
    Some(interpret(values).ok_or_else(|| {
        let claim = iter::zip(keys, fields).filter_map(|(key, value)| value.map(|value| format!("{key}={value}"))).join(", ");
        unsupported(family, &claim)
    }))
}

fn unsupported(family: Family, claim: &str) -> PdfError { PdfError::Claim { family, claim: Arc::from(claim) } }

pub(crate) fn clear_claims(structure: &mut lopdf::Document) -> Result<(), PdfError> {
    let schemas: [(&str, &[&str]); _] = [
        (Namespace::PdfAId.url(), &ARCHIVAL_PROPERTIES),
        (Namespace::PdfUAId.url(), &ACCESSIBILITY_PROPERTIES),
        (Namespace::PdfXId.url(), &PRESS_PROPERTIES),
        ("http://www.aiim.org/pdfe/ns/id/", &[ENGINEERING_VERSION]),
        ("http://www.npes.org/pdfvt/ns/id/", &[VARIABLE_PRINT_VERSION, VARIABLE_PRINT_REVISION, "rev"]),
    ];
    let identification = |(local, namespace): (&str, &str)| schemas.iter().any(|&(uri, keys)| namespace == uri && keys.contains(&local));
    metadata::packet(structure)?.map(|mut packet| (packet.remove_properties(identification)? > 0).then(|| metadata::replace_packet(structure, &packet)).transpose()).transpose()?;
    let keys = [GTS_PDFX_VERSION, PRESS_CONFORMANCE, ENGINEERING_VERSION, VARIABLE_PRINT_VERSION, VARIABLE_PRINT_REVISION].map(str::as_bytes);
    let info = nested(structure, &structure.trailer, &[INFO])?.filter(|dictionary| keys.iter().any(|key| dictionary.has(key)));
    info.cloned()
        .map(|mut dictionary| {
            dictionary.as_hashmap_mut().retain(|key, _| !keys.contains(&key.as_slice()));
            let revised = (!dictionary.is_empty()).then(|| structure.try_add_object(dictionary).map(Object::Reference)).transpose()?;
            place(&mut structure.trailer, INFO, revised);
            Ok::<_, lopdf::Error>(())
        })
        .transpose()?;
    Ok(())
}

// --- [COMPLIANCE]

pub fn validate<S>(document: &Document, standards: S) -> Result<Vec<Verdict>, PdfError>
where S: IntoIterator<Item: Borrow<Standard>> {
    let engine = document.reader()?;
    let discrepancy = discrepancies(document)?;
    let evaluate = |standard| -> pdf_oxide::Result<Verdict> {
        let issue = discrepancy(standard);
        match standard {
            Standard::Archival(level) => match archival_validator(level) {
                Some(target) => Ok(Verdict::Archival(archival_verdict(validate_pdf_a(engine, target)?, issue))),
                None => Ok(Verdict::Unsupported(standard)),
            },
            Standard::Accessibility(level) => {
                let mut verdict = validate_pdf_ua(engine, level)?;
                issue.into_iter().for_each(|message| {
                    verdict.add_error(UaComplianceError::new(UaErrorCode::InvalidPdfuaId, message));
                    verdict.status = ComplianceStatus::NonCompliant;
                });
                Ok(Verdict::Accessibility(verdict))
            }
            Standard::Press(level) => {
                let mut verdict = validate_pdf_x(engine, level)?;
                issue.into_iter().for_each(|message| {
                    verdict.add_error(XComplianceError::new(XErrorCode::GtsPdfxVersionMissing, message));
                    verdict.status = ComplianceStatus::NonCompliant;
                });
                Ok(Verdict::Press(verdict))
            }
        }
    };
    standards
        .into_iter()
        .map(|standard| {
            let standard = *standard.borrow();
            evaluate(standard).map_err(|error| (Subject::Standard(standard), PdfError::Engine(error)))
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(PdfError::Refused)
}

pub fn convert(document: &Document, level: Archival, config: ConversionConfig) -> Result<(Option<Document>, ConversionResult), PdfError> {
    let target = archival_validator(level).ok_or_else(|| unsupported(Family::Archival, level.as_str()))?;
    let standard = Standard::Archival(level);
    match config {
        ConversionConfig { remove_encryption: false, .. } if document.is_encrypted()? => {
            let validation = archival_verdict(validate_pdf_a(document.reader()?, target)?, discrepancies(document)?(standard));
            let errors = vec![ConversionError { error_code: ErrorCode::EncryptionNotAllowed, reason: "Encryption removal is disabled".to_owned() }];
            Ok((None, ConversionResult { success: false, level: target, validation, actions: Vec::new(), errors }))
        }
        config => {
            let mut engine = document.engine()?;
            let mut result = PdfAConverter::new(target).with_config(config).convert(&mut engine)?;
            let converted = result.success.then(|| Document::new(engine.source_bytes()?, None)).transpose()?;
            let issue = converted.as_ref().map(discrepancies).transpose()?.and_then(|discrepancy| discrepancy(standard));
            result.validation = archival_verdict(result.validation, issue);
            result.success &= !result.validation.has_errors();
            Ok((converted.filter(|_| result.success), result))
        }
    }
}

fn archival_validator(level: Archival) -> Option<PdfALevel> { archival_id(level).and_then(|(part, variant)| PdfALevel::from_xmp(part, variant)) }

fn discrepancies(document: &Document) -> Result<impl Fn(Standard) -> Option<String> + use<>, PdfError> {
    let (identified, errors): (Vec<_>, Vec<_>) = claims(document)?.partition_result();
    Ok(move |standard| {
        let family = Family::from(standard);
        let invalid = errors.iter().find(|error| matches!(error, PdfError::Claim { family: invalid, .. } if family == *invalid));
        (!identified.contains(&standard)).then(|| invalid.map_or_else(|| format!("document does not declare {standard}"), ToString::to_string))
    })
}

fn archival_verdict(mut verdict: ValidationResult, issue: Option<String>) -> ValidationResult {
    issue.into_iter().for_each(|message| {
        verdict.add_error(ComplianceError::new(ErrorCode::InvalidPdfaIdentification, message));
        verdict.status = ComplianceStatus::NonCompliant;
    });
    verdict
}
