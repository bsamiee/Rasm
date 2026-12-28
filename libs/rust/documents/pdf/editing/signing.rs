use std::io;

use pdf_oxide::crypto::{self, HashAlgorithm};
use pdf_oxide::signatures::{DigestAlgorithm, PadesLevel, RevocationMaterial, SignOptions, SignTarget, SigningCredentials, sign_pdf_bytes_pades, sign_pdf_bytes_targeted};
use rasn::der;
use rasn::types::Oid;
use rasn_cms::tsp::{MessageImprint, PkiStatus, TST_INFO, TimeStampReq, TimeStampResp, TstInfo};
use rasn_cms::{AlgorithmIdentifier, SignedData};
use reqwest::blocking::Client;
use reqwest::header::CONTENT_TYPE;
use url::Url;

use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Authority {
    pub client: Client,
    pub url: Url,
}

#[derive(Debug, Clone)]
pub enum Level {
    Basic,
    Target(SignTarget),
    Timestamp(Authority),
    LongTerm { authority: Authority, material: RevocationMaterial },
    Archive { authority: Authority, material: RevocationMaterial },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn sign(document: &Document, credentials: &SigningCredentials, options: SignOptions, level: &Level) -> Result<Document, PdfError> {
    fn token(authority: &Authority, algorithm: DigestAlgorithm, message: &[u8]) -> Result<Vec<u8>, PdfError> {
        let (hash, oid) = match algorithm {
            DigestAlgorithm::Sha1 => (HashAlgorithm::Sha1, Oid::ISO_IDENTIFIED_ORGANISATION_OIW_SECSIG_ALGORITHM_SHA1),
            DigestAlgorithm::Sha256 => (HashAlgorithm::Sha256, Oid::JOINT_ISO_ITU_T_COUNTRY_US_ORGANIZATION_GOV_CSOR_NIST_ALGORITHMS_HASH_SHA256),
            DigestAlgorithm::Sha384 => (HashAlgorithm::Sha384, Oid::JOINT_ISO_ITU_T_COUNTRY_US_ORGANIZATION_GOV_CSOR_NIST_ALGORITHMS_HASH_SHA384),
            DigestAlgorithm::Sha512 => (HashAlgorithm::Sha512, Oid::JOINT_ISO_ITU_T_COUNTRY_US_ORGANIZATION_GOV_CSOR_NIST_ALGORITHMS_HASH_SHA512),
        };

        let request = TimeStampReq {
            version: 1,
            message_imprint: MessageImprint {
                hash_algorithm: AlgorithmIdentifier { algorithm: oid.into(), parameters: None },
                hashed_message: {
                    let mut hasher = crypto::active().hasher(hash).map_err(|source| pdf_oxide::Error::from(io::Error::other(source)))?;
                    hasher.update(message);
                    hasher.finalize().into()
                },
            },
            req_policy: None,
            nonce: None,
            cert_req: true,
            extensions: None,
        };

        let response = authority.client.post(authority.url.clone()).header(CONTENT_TYPE, "application/timestamp-query").body(der::encode(&request)?).send()?.error_for_status()?.bytes()?;
        let response: TimeStampResp = der::decode(&response)?;
        let stamp = match response.status.status {
            PkiStatus::Granted | PkiStatus::GrantedWithMods => response.time_stamp_token.ok_or(PdfError::Timestamp(None)),
            status @ (PkiStatus::Rejection | PkiStatus::Waiting | PkiStatus::RevocationWarning | PkiStatus::RevocationNotification) => Err(PdfError::Timestamp(Some(status))),
        }?;

        (stamp.content_type == rasn_cms::CONTENT_SIGNED_DATA).ok_or(PdfError::Timestamp(None))?;
        let signed: SignedData = der::decode(stamp.content.as_bytes())?;
        (signed.encap_content_info.content_type == TST_INFO).ok_or(PdfError::Timestamp(None))?;
        let info: TstInfo = der::decode(signed.encap_content_info.content.as_deref().ok_or(PdfError::Timestamp(None))?)?;
        (info.message_imprint.hash_algorithm.algorithm == request.message_imprint.hash_algorithm.algorithm && info.message_imprint.hashed_message == request.message_imprint.hashed_message)
            .ok_or(PdfError::Imprint)?;
        Ok(der::encode(&stamp)?)
    }

    (!document.is_encrypted()?).ok_or(PdfError::Encrypted)?;
    let algorithm = options.digest_algorithm;
    let carry = |error: PdfError| pdf_oxide::Error::from(io::Error::other(error));
    let pades = |settings, profile, authority: Option<&Authority>, material: &RevocationMaterial| {
        let stamp = authority.map(|service| move |message: &[u8]| token(service, algorithm, message).map_err(carry));
        sign_pdf_bytes_pades(document.bytes(), credentials, settings, profile, stamp.as_ref().map(|request| request as &dyn Fn(&[u8]) -> pdf_oxide::Result<Vec<u8>>), material)
    };

    let signed = match level {
        Level::Target(target) => sign_pdf_bytes_targeted(document.bytes(), credentials, options, target),
        Level::Basic => pades(options, PadesLevel::BB, None, &RevocationMaterial::default()),
        Level::Timestamp(authority) => pades(options, PadesLevel::BT, Some(authority), &RevocationMaterial::default()),
        Level::LongTerm { authority, material } => pades(options, PadesLevel::BLt, Some(authority), material),
        Level::Archive { authority, material } => pades(options, PadesLevel::BLta, Some(authority), material),
    }
    .map_err(|engine| match engine {
        pdf_oxide::Error::Io(carried) => carried.downcast::<PdfError>().unwrap_or_else(|other| PdfError::Engine(other.into())),
        other => PdfError::Engine(other),
    })?;
    Document::new(signed, None)
}
