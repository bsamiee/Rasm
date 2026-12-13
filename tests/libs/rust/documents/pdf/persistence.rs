use core::assert_matches;
use std::collections::BTreeMap;
use std::sync::Arc;

use hayro_syntax::{DecryptionError, LoadPdfError};
use jiff::Timestamp;
use kurbo::{Rect, Size};
use lopdf::{LoadOptions, decode_text_string};
use nonempty_collections::nev;
use pdf_oxide::editor::{EncryptionAlgorithm, EncryptionConfig, Permissions, SaveOptions};
use rand::SeedableRng as _;
use rand::rngs::StdRng;
use rasm_drawing::Visibility;
use rasm_drawing::pages::Layer;
use rasm_pdf::{Document, Group, PdfError, Subject, author, fields, groups, save, set, set_fields};
use rstest::rstest;
use secrecy::SecretString;

use crate::{Failure, Missing, base_options, rect_fill, simple_page};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sample_doc() -> Result<Document, Failure> {
    let page = simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("Base"), elements: vec![rect_fill(Rect::new(10.0, 10.0, 50.0, 50.0), [0.2, 0.4, 0.6])?], .. }])?;
    Ok(author(nev![page], &base_options()?)?)
}

fn encrypt_doc(document: &Document, algorithm: EncryptionAlgorithm) -> Result<Document, Failure> {
    let mut rng = StdRng::seed_from_u64(42);
    let config = EncryptionConfig { user_password: "user-pass".to_owned(), owner_password: "owner-pass".to_owned(), algorithm, permissions: Permissions::all() };
    let bytes = save(document, SaveOptions { encryption: Some(config), ..SaveOptions::default() }, &mut rng)?;
    Ok(Document::new(bytes, Some(&SecretString::from("user-pass")))?)
}

#[rstest]
#[case::rc4_40(EncryptionAlgorithm::Rc4_40, 1)]
#[case::rc4_128(EncryptionAlgorithm::Rc4_128, 2)]
#[case::aes_128(EncryptionAlgorithm::Aes128, 4)]
#[case::aes_256(EncryptionAlgorithm::Aes256, 5)]
fn save_encrypts_with_selected_algorithm_and_requires_password(#[case] algorithm: EncryptionAlgorithm, #[case] version: i64) -> Result<(), Failure> {
    let doc = sample_doc()?;
    let encrypted = encrypt_doc(&doc, algorithm)?;
    let raw = encrypted.data().as_ref();
    assert_matches!(Document::new(raw.to_vec(), None), Err(PdfError::Load(LoadPdfError::Decryption(DecryptionError::PasswordProtected))));
    assert_matches!(Document::new(raw.to_vec(), Some(&SecretString::from("wrong"))), Err(PdfError::Load(LoadPdfError::Decryption(DecryptionError::PasswordProtected))));

    let owner = lopdf::Document::load_mem_with_options(raw, LoadOptions { password: Some("owner-pass".to_owned()), ..LoadOptions::default() })?;
    let state = owner.encryption_state.as_ref().ok_or(Failure::Missing(Missing::EncryptionState))?;
    assert_eq!(state.version(), version);
    let layer = owner.catalog()?.get_deref(b"OCProperties", &owner)?.as_dict()?.get_deref(b"OCGs", &owner)?.as_array()?;
    assert_eq!(layer.len(), 1);
    assert_eq!(decode_text_string(owner.get_dictionary(layer[0].as_reference()?)?.get(b"Name")?)?, "Base");
    Ok(())
}

#[test]
fn incremental_revisions_on_encrypted_documents_preserve_password_and_editable_data() -> Result<(), Failure> {
    let encrypted = encrypt_doc(&sample_doc()?, EncryptionAlgorithm::Aes128)?;
    let now: Timestamp = "2026-06-15T12:00:00Z".parse()?;
    let updated_fields = BTreeMap::from([(Arc::from("sheet_id"), Arc::from("A-101")), (Arc::from("status"), Arc::from("issued"))]);
    let with_fields = set_fields(&encrypted, "rasm-test", [(0, updated_fields.clone())], now)?;
    assert!(with_fields.data().as_ref().starts_with(encrypted.data().as_ref()), "field edit is incremental");
    assert_eq!(fields(&with_fields, "rasm-test")?, vec![updated_fields.clone()]);

    let current_groups = groups(&with_fields)?;
    let (id, _) = current_groups.first().ok_or(Failure::Missing(Missing::OptionalContentGroup))?;
    let updated = Group { name: Arc::from("HiddenBase"), print: Visibility::Visible, view: Visibility::Hidden };
    let with_layers = set(&with_fields, "rasm-test", [(*id, updated.clone())])?;
    let bytes = with_layers.data().as_ref();
    assert!(bytes.starts_with(with_fields.data().as_ref()), "layer edit is incremental");
    assert_matches!(Document::new(bytes.to_vec(), None), Err(PdfError::Load(LoadPdfError::Decryption(DecryptionError::PasswordProtected))));
    let reloaded = Document::new(bytes.to_vec(), Some(&SecretString::from("user-pass")))?;
    assert_eq!(groups(&reloaded)?, vec![(*id, updated)]);
    assert_eq!(fields(&reloaded, "rasm-test")?, vec![updated_fields]);

    let owner = lopdf::Document::load_mem_with_options(bytes, LoadOptions { password: Some("owner-pass".to_owned()), ..LoadOptions::default() })?;
    let page = owner.page_iter().next().ok_or(Failure::Missing(Missing::Page))?;
    let private = owner.get_dictionary(page)?.get_deref(b"PieceInfo", &owner)?.as_dict()?.get_deref(b"rasm-test", &owner)?.as_dict()?.get_deref(b"Private", &owner)?.as_dict()?;
    assert_eq!((decode_text_string(private.get(b"sheet_id")?)?, decode_text_string(private.get(b"status")?)?), ("A-101".to_owned(), "issued".to_owned()));
    assert_eq!(decode_text_string(owner.get_dictionary(*id)?.get(b"Name")?)?, "HiddenBase");
    Ok(())
}

#[rstest]
#[case::full(false)]
#[case::incremental(true)]
fn save_with_encryption_none_writes_ordinary_pdf(#[case] incremental: bool) -> Result<(), Failure> {
    let encrypted = encrypt_doc(&sample_doc()?, EncryptionAlgorithm::Aes256)?;
    let mut rng = StdRng::seed_from_u64(7);
    let plain_bytes = save(&encrypted, SaveOptions { incremental, ..SaveOptions::default() }, &mut rng)?;
    let plain = lopdf::Document::load_mem(&plain_bytes)?;
    assert!(!plain.trailer.has(b"Encrypt"));
    let reopened = Document::new(plain_bytes, None)?;
    assert_eq!(groups(&reopened)?.into_iter().map(|(_, group)| group).collect::<Vec<_>>(), vec![Group { name: Arc::from("Base"), print: Visibility::Visible, view: Visibility::Visible }]);
    Ok(())
}

#[test]
fn incremental_save_without_changes_keeps_unencrypted_document_bytes() -> Result<(), Failure> {
    let doc = sample_doc()?;
    let mut rng = StdRng::seed_from_u64(7);
    let bytes = save(&doc, SaveOptions::incremental(), &mut rng)?;
    assert_eq!(bytes.as_slice(), doc.data().as_ref());
    Ok(())
}

#[test]
fn set_fields_removes_only_requested_application_and_accumulates_invalid_page_indices() -> Result<(), Failure> {
    let doc = sample_doc()?;
    let now: Timestamp = "2026-06-15T12:00:00Z".parse()?;
    let initial = BTreeMap::from([(Arc::from("k"), Arc::from("v"))]);
    let retained = BTreeMap::from([(Arc::from("number"), Arc::from("17"))]);
    let replacement = BTreeMap::from([(Arc::from("updated"), Arc::from("value"))]);
    let with_fields = set_fields(&doc, "app", [(0, initial.clone()), (0, replacement.clone())], now)?;
    assert_eq!(fields(&with_fields, "app")?, vec![replacement]);
    let with_both = set_fields(&with_fields, "other", [(0, retained.clone())], now)?;
    let cleared = set_fields(&with_both, "app", [(0, initial), (0, BTreeMap::new())], now)?;
    assert_eq!(fields(&cleared, "app")?, vec![BTreeMap::new()]);
    assert_eq!(fields(&cleared, "other")?, vec![retained]);

    let errors = match set_fields(&doc, "app", [(3, BTreeMap::new()), (5, BTreeMap::new())], now).err().ok_or(Failure::Missing(Missing::InvalidPageRefusals))? {
        PdfError::Refused(errors) => Ok(errors),
        error => Err(error),
    }?;
    assert_eq!(errors.len().get(), 2);
    assert_matches!(&errors[0], (Subject::Page(3), PdfError::Page { index: 3, count: 1 }));
    assert_matches!(&errors[1], (Subject::Page(5), PdfError::Page { index: 5, count: 1 }));
    Ok(())
}
