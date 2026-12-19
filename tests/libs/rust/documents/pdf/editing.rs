use core::assert_matches;
use core::panic::Location;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use color::OpaqueColor;
use hayro_syntax::object::dict::keys::{ACRO_FORM, USER_UNIT};
use kurbo::{Rect, Size};
use lopdf::{Object, dictionary, text_string};
use pdf_oxide::editor::{EncryptionAlgorithm, EncryptionConfig, FormFieldValue, SaveOptions};
use pdf_oxide::redaction::RedactionOptions;
use pdf_oxide::signatures::{
    ByteRangeCalculator, DigestAlgorithm, PadesLevel, PdfSigner, SignOptions, SignerVerify, SigningCredentials, classify_pades_level, enumerate_signatures, verify_signer_detached,
};
use rand::SeedableRng as _;
use rand::rngs::StdRng;
use rasm_drawing::pages::Layer;
use rasm_pdf::authoring::author;
use rasm_pdf::editing::annotations::{Finish, Redaction, fill, form_fields, redact};
use rasm_pdf::editing::overlay::overlay;
use rasm_pdf::editing::signing::{Authority, Level, sign};
use rasm_pdf::proofs::render;
use rasm_pdf::{Document, PdfError, Subject};
use rasn::der;
use rasn::types::{Any, GeneralizedTime, Integer, ObjectIdentifier, OctetString, Oid, SetOf};
use rasn_cms::tsp::{MessageImprint, PkiStatus, PkiStatusInfo, TST_INFO, TimeStampReq, TimeStampResp, TstInfo};
use rasn_cms::{
    AlgorithmIdentifier, Attribute, CONTENT_SIGNED_DATA, CONTENT_TYPE, Certificate, CertificateChoices, ContentInfo, EncapsulatedContentInfo, IssuerAndSerialNumber, MESSAGE_DIGEST, SignedData,
    SignerIdentifier, SignerInfo,
};
use rcgen::SigningKey as _;
use reqwest::Url;
use reqwest::blocking::Client;
use secrecy::SecretString;
use wiremock::matchers::{header, method, path};
use wiremock::{Mock, MockServer, Request, Respond, ResponseTemplate};

use crate::errors::Failure;
use crate::fixtures::{base_options, raster, raw_pdf, rect_fill, serialize, simple_page, text_widget};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum TsaMode {
    MatchingImprint,
    TamperedImprint,
    Rejected,
    MissingToken,
}

struct Tsa {
    key: rcgen::KeyPair,
    certificate: Vec<u8>,
}

struct MockTsa(TsaMode, Arc<Tsa>);

impl Respond for MockTsa {
    fn respond(&self, request: &Request) -> ResponseTemplate {
        let encode = |response: TimeStampResp| match der::encode(&response) {
            Ok(body) => ResponseTemplate::new(200).set_body_bytes(body),
            Err(_) => ResponseTemplate::new(500),
        };
        match der::decode::<TimeStampReq>(&request.body) {
            Err(_) => ResponseTemplate::new(400),
            Ok(parsed) => {
                let signed = |info: TstInfo| -> Result<ContentInfo, Failure> {
                    let certificate = der::decode::<Certificate>(&self.1.certificate)?;
                    let content = der::encode(&info)?;
                    let digest_algorithm = AlgorithmIdentifier { algorithm: Oid::JOINT_ISO_ITU_T_COUNTRY_US_ORGANIZATION_GOV_CSOR_NIST_ALGORITHMS_HASH_SHA256.into(), parameters: None };
                    let digest = PdfSigner::new(SigningCredentials::new(self.1.certificate.clone(), self.1.key.serialize_der()), SignOptions::default()).compute_digest(&content);
                    let signed_attribute = |attribute: &Oid, value: Vec<u8>| Attribute { r#type: attribute.into(), values: SetOf::from([Any::new(value)]) };
                    let attributes = SetOf::from([
                        signed_attribute(CONTENT_TYPE, der::encode(&ObjectIdentifier::from(TST_INFO))?),
                        signed_attribute(MESSAGE_DIGEST, der::encode(&OctetString::from(digest))?),
                        der::decode::<Attribute>(&pdf_oxide::signatures::pades::build_signing_certificate_v2(&self.1.certificate, DigestAlgorithm::Sha256)?)?,
                    ]);
                    let signature = self.1.key.sign(&der::encode(&attributes)?)?;
                    let signer = SignerInfo {
                        version: Integer::from(1),
                        sid: SignerIdentifier::IssuerAndSerialNumber(IssuerAndSerialNumber {
                            issuer: certificate.tbs_certificate.issuer.clone(),
                            serial_number: certificate.tbs_certificate.serial_number.clone(),
                        }),
                        digest_algorithm: digest_algorithm.clone(),
                        signed_attrs: Some(attributes),
                        signature_algorithm: certificate.signature_algorithm.clone(),
                        signature: OctetString::from(signature),
                        unsigned_attrs: None,
                    };
                    let cms = SignedData {
                        version: Integer::from(3),
                        digest_algorithms: SetOf::from([digest_algorithm]),
                        encap_content_info: EncapsulatedContentInfo { content_type: TST_INFO.into(), content: Some(OctetString::from(content.clone())) },
                        certificates: Some(SetOf::from([CertificateChoices::Certificate(Box::new(certificate))])),
                        crls: None,
                        signer_infos: SetOf::from([signer]),
                    };
                    let token = ContentInfo { content_type: CONTENT_SIGNED_DATA.into(), content: Any::new(der::encode(&cms)?) };
                    (verify_signer_detached(&der::encode(&token)?, &content)? == SignerVerify::Valid).then_some(token).ok_or(Failure::Missing(Location::caller()))
                };
                let stamp = |imprint: MessageImprint| match "2026-06-15T12:00:00+00:00".parse::<GeneralizedTime>().map_err(Failure::Time).and_then(|gen_time| {
                    signed(TstInfo {
                        version: Integer::from(1),
                        policy: ObjectIdentifier::new_unchecked(vec![1, 2, 3, 4].into()),
                        message_imprint: imprint,
                        serial_number: Integer::from(42),
                        gen_time,
                        accuracy: None,
                        ordering: false,
                        nonce: parsed.nonce,
                        tsa: None,
                        extensions: None,
                    })
                }) {
                    Ok(token) => encode(TimeStampResp { status: PkiStatusInfo { status: PkiStatus::Granted, status_string: None, fail_info: None }, time_stamp_token: Some(token) }),
                    Err(failure) => ResponseTemplate::new(500).set_body_string(failure.to_string()),
                };
                match self.0 {
                    TsaMode::Rejected => encode(TimeStampResp { status: PkiStatusInfo { status: PkiStatus::Rejection, status_string: None, fail_info: None }, time_stamp_token: None }),
                    TsaMode::MissingToken => encode(TimeStampResp { status: PkiStatusInfo { status: PkiStatus::Granted, status_string: None, fail_info: None }, time_stamp_token: None }),
                    TsaMode::MatchingImprint => stamp(parsed.message_imprint),
                    TsaMode::TamperedImprint => {
                        let flipped = parsed.message_imprint.hashed_message.iter().enumerate().map(|(index, &byte)| byte ^ u8::from(index == 0)).collect::<Vec<_>>();
                        stamp(MessageImprint { hashed_message: OctetString::from(flipped), ..parsed.message_imprint })
                    }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn self_signed_credentials() -> Result<SigningCredentials, Failure> {
    let key = rcgen::KeyPair::generate_for(&rcgen::PKCS_RSA_SHA256)?;
    let cert = rcgen::CertificateParams::new(vec!["rasm.test".to_owned()])?.self_signed(&key)?;
    Ok(SigningCredentials::new(cert.der().to_vec(), key.serialize_der()))
}

#[test]
fn redact_paints_redacted_region_and_refuses_out_of_bounds_page() -> Result<(), Failure> {
    let page = simple_page(Size::new(100.0, 100.0), vec![Layer {
        name: Arc::from("Content"),
        elements: vec![rect_fill(Rect::new(10.0, 10.0, 40.0, 40.0), [0.9, 0.1, 0.1])?, rect_fill(Rect::new(60.0, 60.0, 90.0, 90.0), [0.1, 0.1, 0.9])?],
        ..
    }])?;
    let doc = author(&[page], &base_options()?)?;

    let (redacted, report) = redact(&doc, [Redaction { page: 0, area: Rect::new(5.0, 5.0, 45.0, 45.0), fill: Some(OpaqueColor::new([0.0, 0.0, 0.0])) }], RedactionOptions::default())?;
    assert_eq!(report.regions, 1);
    let rendered = render(&redacted, 0, &raster(72.0)?)?;
    let inside = rendered.get_pixel(25, 25);
    assert!(inside[0] < 20 && inside[1] < 20 && inside[2] < 20, "redacted region filled black: {inside:?}");
    let outside = rendered.get_pixel(75, 75);
    assert!(outside[2] > 180 && outside[0] < 60, "unredacted blue square preserved: {outside:?}");

    assert_matches!(
        redact(&doc, [Redaction { page: 4, area: Rect::new(0.0, 0.0, 10.0, 10.0), fill: None }], RedactionOptions::default()),
        Err(PdfError::Refused(errors)) if matches!(errors.first(), (Subject::Page(4), PdfError::Page { index: 4, count: 1 }))
    );
    Ok(())
}

#[test]
fn forms_fill_interactive_and_flattened_and_refuses_signed_documents() -> Result<(), Failure> {
    let doc = {
        let base = author(
            &[simple_page(Size::new(120.0, 120.0), vec![Layer { name: Arc::from("L"), elements: vec![rect_fill(Rect::new(10.0, 10.0, 110.0, 110.0), [0.95, 0.95, 0.95])?], .. }])?],
            &base_options()?,
        )?;
        let mut structure = lopdf::Document::load_mem(base.bytes())?;
        let page = structure.page_iter().next().ok_or(Location::caller())?;
        let font = structure.try_add_object(dictionary! { "Type" => "Font", "Subtype" => "Type1", "BaseFont" => "Helvetica" })?;
        let mut form = text_widget(&mut structure, page, "ProjectName", "Before", [10, 10, 100, 30])?;
        form.set("DA", text_string("/Helv 12 Tf 0 g"));
        form.set("DR", dictionary! { "Font" => dictionary! { "Helv" => font } });
        let form = structure.try_add_object(form)?;
        structure.catalog_mut()?.set(ACRO_FORM, form);
        serialize(structure)?
    };
    let initial = form_fields(&doc)?;
    assert_eq!(initial.len(), 1);
    assert_eq!((initial[0].name(), initial[0].value().as_text()), ("ProjectName", Some("Before")));

    let interactive = fill(&doc, [("ProjectName", FormFieldValue::Text("After".to_owned()))], Finish::Interactive)?;
    let after_fill = form_fields(&interactive)?;
    assert_eq!(after_fill.len(), 1);
    assert_eq!((after_fill[0].name(), after_fill[0].value().as_text()), ("ProjectName", Some("After")));
    let interactive_pdf = lopdf::Document::load_mem(interactive.bytes())?;
    let field_tree = interactive_pdf.catalog()?.get_deref(ACRO_FORM, &interactive_pdf)?.as_dict()?;
    let field = interactive_pdf.dereference(&field_tree.get(b"Fields")?.as_array()?[0])?.1.as_dict()?;
    assert_eq!(lopdf::decode_text_string(field.get(b"V")?)?, "After");

    let flattened = fill(&doc, [("ProjectName", FormFieldValue::Text("Locked".to_owned()))], Finish::Flattened)?;
    assert_eq!(form_fields(&flattened)?.len(), 0, "flattened form leaves zero interactive fields");
    let structure = lopdf::Document::load_mem(flattened.bytes())?;
    let page = structure.page_iter().next().ok_or(Location::caller())?;
    let page_ops = structure.get_and_decode_page_content(page)?.operations;
    let resources = structure.get_dictionary(page)?.get_deref(b"Resources", &structure)?.as_dict()?;
    let forms = resources.get_deref(b"XObject", &structure)?.as_dict()?;
    let invoked = page_ops
        .iter()
        .filter(|op| op.operator == "Do")
        .map(|op| {
            let form = forms.get_deref(op.operands[0].as_name()?, &structure)?.as_stream()?;
            lopdf::content::Content::decode(&form.decompressed_content()?)
        })
        .collect::<Result<Vec<_>, _>>()?;
    let appearances = invoked.iter().flat_map(|content| &content.operations).filter(|op| op.operator == "Tj").flat_map(|op| &op.operands).map(Object::as_str).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(appearances, [b"Locked".as_slice()], "flattened page operators: {page_ops:?}, invoked forms: {invoked:?}");
    let raster = raster(72.0)?;
    let pixels = render(&flattened, 0, &raster)?;
    let source = render(&doc, 0, &raster)?;
    assert_ne!(pixels, source, "flattened text appearance must be painted onto the page");

    let credentials = self_signed_credentials()?;
    let signed = sign(&doc, &credentials, SignOptions::default(), &Level::Basic)?;
    assert_matches!(
        fill(&signed, [("ProjectName", FormFieldValue::Text("Denied".to_owned()))], Finish::Interactive),
        Err(PdfError::Signed(count)) if count.get() == 1
    );
    Ok(())
}

#[test]
fn sign_basic_increments_signature_fields_and_refuses_encrypted_documents() -> Result<(), Failure> {
    let assert_valid_detached_signature = |contents: &[u8], data: &[u8]| -> Result<(), Failure> {
        let (_cms, padding) = der::decode_with_remainder::<ContentInfo>(contents)?;
        assert!(padding.iter().all(|&byte| byte == 0), "PDF /Contents padding must be zero");
        assert_eq!(verify_signer_detached(&contents[..contents.len() - padding.len()], data)?, SignerVerify::Valid);
        Ok(())
    };
    let doc =
        author(&[simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("L"), elements: vec![rect_fill(Rect::new(10.0, 10.0, 50.0, 50.0), [0.2, 0.4, 0.6])?], .. }])?], &base_options()?)?;
    let credentials = self_signed_credentials()?;

    let signed_once = sign(&doc, &credentials, SignOptions::default(), &Level::Basic)?;
    let mut engine_1 = pdf_oxide::PdfDocument::from_bytes(signed_once.bytes().to_vec())?;
    let first = enumerate_signatures(&mut engine_1)?;
    let [signature] = first.as_array::<1>().ok_or(Location::caller())?;
    let range = signature.byte_range().as_array::<4>().ok_or(Location::caller())?;
    let data = ByteRangeCalculator::extract_signed_bytes(signed_once.bytes(), range)?;
    assert_eq!(range[0], 0);
    assert_eq!(usize::try_from(range[2] + range[3])?, signed_once.bytes().len());
    assert_valid_detached_signature(signature.contents().ok_or(Location::caller())?, &data)?;

    let signed_twice = sign(&signed_once, &credentials, SignOptions::default(), &Level::Basic)?;
    let mut engine_2 = pdf_oxide::PdfDocument::from_bytes(signed_twice.bytes().to_vec())?;
    let both = enumerate_signatures(&mut engine_2)?;
    assert_eq!(both.len(), 2);
    assert_eq!(both[0].contents(), signature.contents());
    assert_eq!(both[0].byte_range(), signature.byte_range());
    let second_range = both[1].byte_range().as_array::<4>().ok_or(Location::caller())?;
    let second_data = ByteRangeCalculator::extract_signed_bytes(signed_twice.bytes(), second_range)?;
    assert_valid_detached_signature(both[1].contents().ok_or(Location::caller())?, &second_data)?;
    assert!(signed_twice.bytes().starts_with(signed_once.bytes()), "earlier signed revision must remain byte-identical");
    let structure = lopdf::Document::load_mem(signed_twice.bytes())?;
    let form = structure.dereference(structure.catalog()?.get(ACRO_FORM)?)?.1.as_dict()?;
    assert_eq!(form.get(b"SigFlags")?.as_i64()?, 3);
    let names = form
        .get(b"Fields")?
        .as_array()?
        .iter()
        .map(|field| {
            let widget = structure.dereference(field)?.1.as_dict()?;
            lopdf::decode_text_string(widget.get(b"T")?)
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(names, ["Signature1", "Signature2"]);

    let mut rng = StdRng::seed_from_u64(99);
    let config = EncryptionConfig::new("user", "owner").with_algorithm(EncryptionAlgorithm::Aes256);
    let encrypted_bytes = doc.save(SaveOptions { incremental: false, encryption: Some(config), ..SaveOptions::default() }, &mut rng)?;
    let encrypted_doc = Document::new(encrypted_bytes, Some(&SecretString::from("user")))?;
    assert_matches!(sign(&encrypted_doc, &credentials, SignOptions::default(), &Level::Basic), Err(PdfError::Encrypted));
    Ok(())
}

#[tokio::test]
async fn sign_timestamp_checks_rfc3161_imprint_and_status() -> Result<(), Failure> {
    let server = MockServer::start().await;
    let key = rcgen::KeyPair::generate_for(&rcgen::PKCS_RSA_SHA256)?;
    let timestamping = ObjectIdentifier::new_unchecked(vec![1, 3, 6, 1, 5, 5, 7, 3, 8].into());
    let mut usage = rcgen::CustomExtension::from_oid_content(&[2, 5, 29, 37], der::encode(&vec![timestamping])?);
    usage.set_criticality(true);
    let mut parameters = rcgen::CertificateParams::new(vec!["tsa.rasm.test".to_owned()])?;
    parameters.custom_extensions.push(usage);
    let certificate = parameters.self_signed(&key)?.der().to_vec();
    let tsa = Arc::new(Tsa { key, certificate });
    let mounted =
        |endpoint, mode| Mock::given(method("POST")).and(header("Content-Type", "application/timestamp-query")).and(path(endpoint)).respond_with(MockTsa(mode, tsa.clone())).expect(1).mount(&server);
    tokio::join!(mounted("/valid", TsaMode::MatchingImprint), mounted("/tampered", TsaMode::TamperedImprint), mounted("/rejected", TsaMode::Rejected), mounted("/missing", TsaMode::MissingToken),);

    let base = server.uri();
    tokio::task::spawn_blocking(move || -> Result<(), Failure> {
        let doc = author(
            &[simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("L"), elements: vec![rect_fill(Rect::new(10.0, 10.0, 40.0, 40.0), [0.3, 0.3, 0.3])?], .. }])?],
            &base_options()?,
        )?;
        let credentials = self_signed_credentials()?;
        let authority = |suffix: &str| -> Result<Authority, Failure> {
            let url = Url::parse(&format!("{base}/{suffix}")).map_err(Failure::ParseUrl)?;
            Ok(Authority { client: Client::new(), url })
        };

        let stamped = sign(&doc, &credentials, SignOptions::default(), &Level::Timestamp(authority("valid")?))?;
        let mut engine = pdf_oxide::PdfDocument::from_bytes(stamped.bytes().to_vec())?;
        let signatures = enumerate_signatures(&mut engine)?;
        let [signature] = signatures.as_array::<1>().ok_or(Location::caller())?;
        assert_eq!(classify_pades_level(signature, None), PadesLevel::BT);
        let contents = signature.contents().ok_or(Location::caller())?;
        let (cms, _padding) = der::decode_with_remainder::<ContentInfo>(contents)?;
        let signed_data = der::decode::<SignedData>(cms.content.as_bytes())?;
        let signer = signed_data.signer_infos.iter().next().ok_or(Location::caller())?;
        let timestamp_oid = ObjectIdentifier::new_unchecked(vec![1, 2, 840, 113_549, 1, 9, 16, 2, 14].into());
        let token = signer
            .unsigned_attrs
            .as_ref()
            .and_then(|attributes| attributes.iter().find(|attribute| attribute.r#type == timestamp_oid))
            .and_then(|attribute| attribute.values.iter().next())
            .ok_or(Location::caller())?;
        let timestamp = der::decode::<ContentInfo>(token.as_bytes())?;
        let stamped_data = der::decode::<SignedData>(timestamp.content.as_bytes())?;
        let tst_info = stamped_data.encap_content_info.content.as_deref().ok_or(Location::caller())?;
        let info = der::decode::<TstInfo>(tst_info)?;
        let expected_digest = PdfSigner::new(credentials.clone(), SignOptions::default()).compute_digest(&signer.signature);
        assert_eq!(info.message_imprint.hashed_message.as_ref(), expected_digest.as_slice());
        assert_eq!(verify_signer_detached(token.as_bytes(), tst_info)?, SignerVerify::Valid);

        assert_matches!(sign(&doc, &credentials, SignOptions::default(), &Level::Timestamp(authority("tampered")?)), Err(PdfError::Imprint));
        assert_matches!(sign(&doc, &credentials, SignOptions::default(), &Level::Timestamp(authority("rejected")?)), Err(PdfError::Timestamp(Some(PkiStatus::Rejection))));
        assert_matches!(sign(&doc, &credentials, SignOptions::default(), &Level::Timestamp(authority("missing")?)), Err(PdfError::Timestamp(None)));
        Ok(())
    })
    .await??;
    Ok(())
}

#[test]
fn overlay_separates_differences_by_color_and_darkens_matching_geometry() -> Result<(), Failure> {
    let options = base_options()?;
    let common = rect_fill(Rect::new(10.0, 10.0, 40.0, 40.0), [0.0; 3])?;
    let [earlier, later] = [10.0, 55.0].try_map(|y| {
        let distinct = rect_fill(Rect::new(55.0, y, 85.0, y + 30.0), [0.0; 3])?;
        let page = simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("L"), elements: vec![common.clone(), distinct], .. }])?;
        Ok::<_, Failure>(author([page], &options)?)
    })?;

    let overlaid = overlay(&earlier, &later, [(0, 0)], [OpaqueColor::new([1.0, 0.0, 0.0]), OpaqueColor::new([0.0, 0.0, 1.0])])?;
    let image = render(&overlaid, 0, &raster(72.0)?)?;

    let overlap = image.get_pixel(25, 25);
    assert!(overlap[0] < 30 && overlap[1] < 30 && overlap[2] < 30, "overlapping red*blue multiplies to dark: {overlap:?}");
    let earlier_only = image.get_pixel(70, 25);
    assert!(earlier_only[0] > 200 && earlier_only[2] < 30, "earlier-only shape renders red: {earlier_only:?}");
    let later_only = image.get_pixel(70, 70);
    assert!(later_only[2] > 200 && later_only[0] < 30, "later-only shape renders blue: {later_only:?}");
    let bare = image.get_pixel(5, 95);
    assert!(bare[0] > 240 && bare[1] > 240 && bare[2] > 240, "untouched paper remains white: {bare:?}");
    Ok(())
}

#[test]
fn overlay_respects_user_unit_scaling() -> Result<(), Failure> {
    let base =
        author(&[simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("L"), elements: vec![rect_fill(Rect::new(10.0, 10.0, 50.0, 50.0), [0.0, 0.0, 0.0])?], .. }])?], &base_options()?)?;
    let mut structure = lopdf::Document::load_mem(base.bytes())?;
    let page = structure.page_iter().next().ok_or(Location::caller())?;
    structure.get_dictionary_mut(page)?.set(USER_UNIT, Object::Real(2.0));
    let scaled_doc = serialize(structure)?;

    let overlaid = overlay(&scaled_doc, &scaled_doc, [(0, 0)], [OpaqueColor::new([1.0, 0.0, 0.0]), OpaqueColor::new([0.0, 0.0, 1.0])])?;
    let (width, height) = overlaid.page(0)?.render_dimensions();
    assert_abs_diff_eq!(width, 200.0, epsilon = 1.0e-4);
    assert_abs_diff_eq!(height, 200.0, epsilon = 1.0e-4);
    let image = render(&overlaid, 0, &raster(72.0)?)?;
    assert_eq!(image.dimensions(), (200, 200));
    assert_eq!(image.get_pixel(75, 75).0, [0, 0, 0, 255]);
    assert_eq!(image.get_pixel(110, 75).0, [255, 255, 255, 255]);
    Ok(())
}

#[test]
fn redact_removes_text_from_content_not_only_from_view() -> Result<(), Failure> {
    fn append_strings(operand: &Object, text: &mut Vec<u8>) {
        match operand {
            Object::String(bytes, _) => text.extend_from_slice(bytes),
            Object::Array(items) => items.iter().for_each(|item| append_strings(item, text)),
            _ => (),
        }
    }
    let source = raw_pdf([b"BT /F1 12 Tf 20 70 Td (CONFIDENTIAL) Tj ET BT /F1 12 Tf 20 20 Td (RETAINED) Tj ET"])?;
    let (redacted, report) = redact(&source, [Redaction { page: 0, area: Rect::new(10.0, 15.0, 180.0, 40.0), fill: None }], RedactionOptions::default())?;
    assert_eq!(report.glyphs_removed, 12);
    let engine = pdf_oxide::PdfDocument::from_bytes(redacted.bytes().to_vec())?;
    assert_eq!(engine.extract_text(0)?.trim(), "RETAINED");
    let structure = lopdf::Document::load_mem(redacted.bytes())?;
    let page = structure.page_iter().next().ok_or(Location::caller())?;
    let content = structure.get_and_decode_page_content(page)?;
    let mut text = Vec::new();
    content.operations.iter().filter(|op| ["Tj", "TJ", "'", "\""].contains(&op.operator.as_str())).flat_map(|op| &op.operands).for_each(|operand| append_strings(operand, &mut text));
    assert_eq!(text, b"RETAINED");
    Ok(())
}
