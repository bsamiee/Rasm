use core::borrow::Borrow;
use std::sync::Arc;

use hayro_syntax::object::dict::keys::{DEST_OUTPUT_PROFILE, INFO, N, OUTPUT_CONDITION, OUTPUT_CONDITION_IDENTIFIER, OUTPUT_INTENT, OUTPUT_INTENTS, S, TYPE};
use itertools::Itertools as _;
use krilla::configure::Archival;
use krilla::icc::ICCProfile;
use lopdf::{Dictionary, Object, ObjectId, Stream, decode_text_string, dictionary, text_string};
use moxcms::{ColorProfile, DataColorSpace, ProfileClass, ProfileText};
use pdf_oxide::compliance::{
    ComplianceError, ComplianceStatus, ConversionConfig, ConversionError, ConversionResult, ErrorCode, PdfAConverter, PdfALevel, PdfUaLevel, PdfXLevel, UaComplianceError, UaErrorCode, UaValidationResult,
    ValidationResult, XComplianceError, XErrorCode, XValidationResult, validate_pdf_a, validate_pdf_ua, validate_pdf_x,
};
use validated::Validated;
use xmp_writer::Namespace;

use crate::metadata::{self, Xmp};
use crate::objects::streams;
use crate::objects::{entry, nested};
use crate::{Document, PdfError, Subject};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const GTS_PDFX_VERSION: &str = "GTS_PDFXVersion";
const PRESS_CONFORMANCE: &str = "GTS_PDFXConformance";
const ENGINEERING_VERSION: &str = "ISO_PDFEVersion";
const ENGINEERING_NAMESPACE: &str = "http://www.aiim.org/pdfe/ns/id/";
const VARIABLE_PRINT_VERSION: &str = "GTS_PDFVTVersion";
const VARIABLE_PRINT_REVISION: &str = "GTS_PDFVTRev";
const VARIABLE_PRINT_NAMESPACE: &str = "http://www.npes.org/pdfvt/ns/id/";
const ARCHIVAL_PROPERTIES: [&str; 5] = ["part", "conformance", "rev", "amd", "corr"];
const ACCESSIBILITY_PROPERTIES: [&str; 4] = ["part", "rev", "amd", "corr"];
const PRESS_PROPERTIES: [&str; 2] = [GTS_PDFX_VERSION, "rev"];
const ARCHIVAL: [Archival; 11] = [
    Archival::A1_A, Archival::A1_B, Archival::A2_A, Archival::A2_B, Archival::A2_U, Archival::A3_A, Archival::A3_B, Archival::A3_U, Archival::A4, Archival::A4F, Archival::A4E,
];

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
        let existing = structure.objects.iter().filter_map(|(&id, object)| match object {
            Object::Stream(stream) if matches!(stream.dict.as_hashmap().get(N), Some(Object::Integer(4))) => Some((id, stream)),
            _ => None,
        }).map(|(id, stream)| streams::content(structure, stream).map(|bytes| (id, bytes)))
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

pub fn claims(document: &Document) -> Result<impl Iterator<Item = Result<Standard, PdfError>> + use<>, PdfError> {
    document.structure().and_then(declared)
}

pub(crate) fn declared(structure: &lopdf::Document) -> Result<impl Iterator<Item = Result<Standard, PdfError>> + use<>, PdfError> {
    let packet = metadata::packet(structure)?;
    let press = packet.as_ref().and_then(|packet| {
        identification(packet, Family::Press, Namespace::PdfXId.url(), PRESS_PROPERTIES, |[version, revision]| {
            press_level(version, None).filter(|level| match level {
                PdfXLevel::X6 => level.iso_standard().rsplit_once(':').is_some_and(|(_, edition)| revision == edition),
                _ => revision.is_empty(),
            }).map(Standard::Press)
        })
    });
    let press = match press {
        Some(declared) => Some(declared),
        None => nested(structure, &structure.trailer, &[INFO])?.map(|info| {
            let [version, conformance] = [GTS_PDFX_VERSION, PRESS_CONFORMANCE].try_map(|key| entry(structure, info, key)?.map(decode_text_string).transpose())?;
            Ok::<_, lopdf::Error>(version.map(|version| {
                press_level(&version, conformance.as_deref())
                    .filter(|level| matches!(level, PdfXLevel::X1a2001 | PdfXLevel::X1a2003 | PdfXLevel::X32002 | PdfXLevel::X32003))
                    .map(Standard::Press)
                    .ok_or_else(|| unsupported(Family::Press, &version))
            }))
        }).transpose()?.flatten(),
    };
    Ok([
        packet.as_ref().and_then(archival_claim),
        packet.as_ref().and_then(|packet| identification(packet, Family::Accessibility, Namespace::PdfUAId.url(), ACCESSIBILITY_PROPERTIES, |fields| match fields {
            [part, revision, "", ""] => [PdfUaLevel::Ua1, PdfUaLevel::Ua2]
                .into_iter()
                .find(|level| level.xmp_part() == part && match level { PdfUaLevel::Ua1 => revision.is_empty(), PdfUaLevel::Ua2 => revision == "2024" })
                .map(Standard::Accessibility),
            _ => None,
        })),
        press,
    ]
    .into_iter()
    .flatten())
}

fn press_level(version: &str, conformance: Option<&str>) -> Option<PdfXLevel> {
    let version = version.trim();
    PdfXLevel::from_gts_version(version).filter(|level| {
        let expected = level.gts_pdfx_version();
        match (version, level) {
            ("PDF/X-1:2001", PdfXLevel::X1a2001) => conformance == Some(expected),
            _ => version == expected && conformance.is_none_or(|claim| claim == expected),
        }
    })
}

fn archival_claim(packet: &Xmp) -> Option<Result<Standard, PdfError>> {
    identification(packet, Family::Archival, Namespace::PdfAId.url(), ARCHIVAL_PROPERTIES, |fields| {
        let [part, variant, revision, amendment, correction] = fields;
        let supported = amendment.is_empty()
            && match part {
                "4" => revision == "2020" && correction.is_empty(),
                "1" => revision.is_empty() && matches!(correction, "" | "1:2007" | "2:2011"),
                _ => revision.is_empty() && correction.is_empty(),
            };
        supported.then(|| {
            ARCHIVAL.into_iter().find(|level| archival_id(*level).is_some_and(|(each_part, each_variant)| each_part == part && each_variant.eq_ignore_ascii_case(variant))).map(Standard::Archival)
        }).flatten()
    })
}

pub(crate) fn clear_claims(structure: &mut lopdf::Document) -> Result<(), PdfError> {
    metadata::packet(structure)?.map(|mut packet| {
        let removed = packet.remove_properties(|(local, namespace)| {
            match namespace {
                namespace if namespace == Namespace::PdfAId.url() => ARCHIVAL_PROPERTIES.contains(&local),
                namespace if namespace == Namespace::PdfUAId.url() => ACCESSIBILITY_PROPERTIES.contains(&local),
                namespace if namespace == Namespace::PdfXId.url() => PRESS_PROPERTIES.contains(&local) || local == PRESS_CONFORMANCE,
                ENGINEERING_NAMESPACE => local == ENGINEERING_VERSION,
                VARIABLE_PRINT_NAMESPACE => matches!(local, VARIABLE_PRINT_VERSION | VARIABLE_PRINT_REVISION | "rev"),
                _ => false,
            }
        })?;
        (removed > 0).then(|| metadata::replace_packet(structure, &packet)).transpose()
    }).transpose()?;
    let revised = nested(structure, &structure.trailer, &[INFO])?.cloned().map(|mut dictionary| {
        let keys = [GTS_PDFX_VERSION, PRESS_CONFORMANCE, ENGINEERING_VERSION, VARIABLE_PRINT_VERSION, VARIABLE_PRINT_REVISION];
        let changed = keys.into_iter().filter_map(|key| dictionary.remove(key.as_bytes())).count() != 0;
        changed.then_some(dictionary)
    }).flatten();
    revised.map(|dictionary| {
        let reference = (!dictionary.is_empty()).then(|| structure.try_add_object(dictionary)).transpose()?;
        match reference {
            Some(reference) => structure.trailer.set(INFO, Object::Reference(reference)),
            None => drop(structure.trailer.remove(INFO)),
        }
        Ok::<_, lopdf::Error>(())
    }).transpose()?;
    Ok(())
}

fn identification<const N: usize>(
    packet: &Xmp,
    family: Family,
    namespace: &str,
    keys: [&str; N],
    interpret: impl FnOnce([&str; N]) -> Option<Standard>,
) -> Option<Result<Standard, PdfError>> {
    let fields = keys.map(|key| {
        let parts = packet.text((namespace, key)).map(|value| value.map(str::trim)).unique().collect::<Vec<_>>();
        match parts.as_slice() {
            [] => Ok(""),
            [Some(part)] => Ok(*part),
            _ => Err(parts.into_iter().map(|part| part.unwrap_or("<structured value>")).join(" / ")),
        }
    });
    fields.iter().any(|field| *field != Ok("")).then(|| {
        fields.each_ref().try_map(|field| field.as_ref().ok().copied()).and_then(interpret).ok_or_else(|| {
            let claim = keys.into_iter()
                .zip(&fields)
                .map(|(key, field)| (key, field.as_deref().unwrap_or_else(String::as_str)))
                .filter(|(_, value)| !value.is_empty())
                .map(|(key, value)| format!("{key}={value}"))
                .join(", ");
            unsupported(family, &claim)
        })
    })
}

fn unsupported(family: Family, claim: &str) -> PdfError { PdfError::Claim { family, claim: Arc::from(claim) } }

fn archival_validator(level: Archival) -> Option<PdfALevel> {
    archival_id(level).and_then(|(part, variant)| PdfALevel::from_xmp(part, variant))
}

fn archival_id(level: Archival) -> Option<(&'static str, &'static str)> { level.as_str().strip_prefix("PDF/A-").and_then(|level| level.split_at_checked(1)) }

pub fn validate<S>(document: &Document, standards: S) -> Result<Vec<Verdict>, PdfError>
where S: IntoIterator<Item: Borrow<Standard>> {
    let engine = document.engine()?;
    let claims = claims(document)?.filter_map(Result::ok).collect::<Vec<_>>();
    standards
        .into_iter()
        .map(|standard| {
            let standard = *standard.borrow();
            let declared = claims.contains(&standard);
            let missing = || format!("document does not declare {standard}");
            match standard {
                Standard::Archival(level) => match archival_validator(level) {
                    Some(level) => validate_pdf_a(&engine, level).map(|verdict| Verdict::Archival(archival_verdict(verdict, declared))).map_err(PdfError::from),
                    None => Ok(Verdict::Unsupported(standard)),
                },
                Standard::Accessibility(level) => validate_pdf_ua(&engine, level)
                    .map(|mut verdict| {
                        (!declared).then(|| {
                            verdict.add_error(UaComplianceError::new(UaErrorCode::InvalidPdfuaId, missing()));
                            verdict.status = ComplianceStatus::NonCompliant;
                        });
                        Verdict::Accessibility(verdict)
                    })
                    .map_err(PdfError::from),
                Standard::Press(level) => validate_pdf_x(&engine, level)
                    .map(|mut verdict| {
                        (!declared).then(|| verdict.add_error(XComplianceError::new(XErrorCode::GtsPdfxVersionMissing, missing())));
                        (!declared).then(|| verdict.status = ComplianceStatus::NonCompliant);
                        Verdict::Press(verdict)
                    })
                    .map_err(PdfError::from),
            }
            .map_err(|source| (Subject::Standard(standard), source))
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(PdfError::Refused)
}

pub fn convert(document: &Document, level: Archival, config: ConversionConfig) -> Result<(Option<Document>, ConversionResult), PdfError> {
    let target = archival_validator(level).ok_or_else(|| unsupported(Family::Archival, level.as_str()))?;
    let standard = Standard::Archival(level);
    let encrypted = document.is_encrypted()?;
    let mut engine = document.engine()?;
    match encrypted && !config.remove_encryption {
        true => {
            let declares = claims(document)?.any(|claim| claim.is_ok_and(|claim| claim == standard));
            let validation = archival_verdict(validate_pdf_a(&engine, target)?, declares);
            let errors = vec![ConversionError { error_code: ErrorCode::EncryptionNotAllowed, reason: "Encryption removal is disabled".to_owned() }];
            Ok((None, ConversionResult { success: false, level: target, validation, actions: Vec::new(), errors }))
        }
        false => {
            let mut result = PdfAConverter::new(target).with_config(config).convert(&mut engine)?;
            match result.validation.has_errors() {
                true => Ok((None, result)),
                false => {
                    let converted = Document::new(engine.source_bytes()?, None)?;
                    let declares = claims(&converted)?.any(|claim| claim.is_ok_and(|claim| claim == standard));
                    result.validation = archival_verdict(result.validation, declares);
                    result.success = !result.validation.has_errors();
                    Ok((result.success.then_some(converted), result))
                }
            }
        }
    }
}

fn archival_verdict(mut verdict: ValidationResult, declares: bool) -> ValidationResult {
    let level = verdict.level;
    (!declares && verdict.errors.iter().all(|error| !matches!(error.code, ErrorCode::InvalidPdfaIdentification | ErrorCode::MissingPdfaIdentification))).then(|| {
        verdict.add_error(ComplianceError::new(ErrorCode::InvalidPdfaIdentification, format!("document does not declare {level}")));
        verdict.status = ComplianceStatus::NonCompliant;
    });
    verdict
}
