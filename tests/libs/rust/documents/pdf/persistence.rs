use core::panic::Location;
use core::{assert_matches, ptr};
use std::collections::BTreeMap;
use std::sync::Arc;

use hayro_syntax::{DecryptionError, LoadPdfError};
use jiff::Timestamp;
use kurbo::{Rect, Size};
use lopdf::{LoadOptions, decode_text_string, dictionary, text_string};
use nonempty_collections::nev;
use pdf_oxide::editor::{EncryptionAlgorithm, EncryptionConfig, SaveOptions};
use rasm_drawing::Visibility;
use rasm_pdf::authoring::author;
use rasm_pdf::layers::{Group, groups, set};
use rasm_pdf::metadata::{fields, set_fields};
use rasm_pdf::{Document, PdfError, Subject};
use rstest::rstest;
use secrecy::SecretString;

use crate::errors::Failure;
use crate::fixtures::{base_options, filled_layer, raw_pdf, simple_page};

// --- [FIXTURES] ------------------------------------------------------------------------

fn sample_doc() -> Result<Document, Failure> {
    let page = simple_page(Size::new(100.0, 100.0), vec![filled_layer("Base".into(), [(Rect::new(10.0, 10.0, 50.0, 50.0), [0.2, 0.4, 0.6])])?])?;
    Ok(author(nev![page], base_options()?)?)
}

fn encrypt_doc(document: &Document, algorithm: EncryptionAlgorithm) -> Result<Document, Failure> {
    let config = EncryptionConfig::new("user-pass", "owner-pass").with_algorithm(algorithm);
    let bytes = document.save(SaveOptions { encryption: Some(config), ..SaveOptions::default() })?;
    Ok(Document::new(bytes, Some(&SecretString::from("user-pass")))?)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SAVING]

#[rstest]
#[case::rc4_40(EncryptionAlgorithm::Rc4_40, 1)]
#[case::rc4_128(EncryptionAlgorithm::Rc4_128, 2)]
#[case::aes_128(EncryptionAlgorithm::Aes128, 4)]
#[case::aes_256(EncryptionAlgorithm::Aes256, 5)]
fn save_encrypts_with_selected_algorithm_and_requires_password(#[case] algorithm: EncryptionAlgorithm, #[case] version: i64) -> Result<(), Failure> {
    let doc = sample_doc()?;
    let encrypted = encrypt_doc(&doc, algorithm)?;
    let raw = encrypted.bytes();
    assert_matches!(Document::new(raw.to_vec(), None), Err(PdfError::Load(LoadPdfError::Decryption(DecryptionError::PasswordProtected))));
    assert_matches!(Document::new(raw.to_vec(), Some(&SecretString::from("wrong"))), Err(PdfError::Load(LoadPdfError::Decryption(DecryptionError::PasswordProtected))));

    let owner = lopdf::Document::load_mem_with_options(raw, LoadOptions { password: Some("owner-pass".to_owned()), ..LoadOptions::default() })?;
    let state = owner.encryption_state.as_ref().ok_or(Location::caller())?;
    assert_eq!(state.version(), version);
    let layer = owner.catalog()?.get_deref(b"OCProperties", &owner)?.as_dict()?.get_deref(b"OCGs", &owner)?.as_array()?;
    assert_eq!(layer.len(), 1);
    assert_eq!(decode_text_string(owner.get_dictionary(layer[0].as_reference()?)?.get(b"Name")?)?, "Base");
    Ok(())
}

#[rstest]
#[case::full(false)]
#[case::incremental(true)]
fn save_with_encryption_none_writes_ordinary_pdf(#[case] incremental: bool) -> Result<(), Failure> {
    let encrypted = encrypt_doc(&sample_doc()?, EncryptionAlgorithm::Aes256)?;
    let plain_bytes = encrypted.save(SaveOptions { incremental, ..SaveOptions::default() })?;
    let plain = lopdf::Document::load_mem(&plain_bytes)?;
    assert!(!plain.trailer.has(b"Encrypt"));
    let reopened = Document::new(plain_bytes, None)?;
    assert_eq!(groups(&reopened)?.into_iter().map(|(_, group)| group).collect::<Vec<_>>(), vec![Group { name: Arc::from("Base"), print: Visibility::Visible, view: Visibility::Visible }]);
    Ok(())
}

#[test]
fn incremental_save_without_changes_keeps_unencrypted_document_bytes() -> Result<(), Failure> {
    let doc = sample_doc()?;
    let bytes = doc.save(SaveOptions::incremental())?;
    assert_eq!(bytes.as_slice(), doc.bytes());
    Ok(())
}

// --- [REVISIONS]

#[rstest]
#[case::classic(false, false)]
#[case::stream(true, false)]
#[case::encrypted(true, true)]
fn revisions_link_exact_offsets_and_discard_uncommitted_changes(#[case] compressed: bool, #[case] encrypted: bool) -> Result<(), Failure> {
    let original = raw_pdf([b"0 g 10 10 20 20 re f"])?;
    let source = compressed
        .then(|| {
            let encryption = encrypted.then(|| EncryptionConfig::new("reader", "owner").with_algorithm(EncryptionAlgorithm::Aes256));
            let bytes = original.save(SaveOptions { encryption, object_streams: true, ..SaveOptions::full_rewrite() })?;
            Document::new(bytes, encrypted.then(|| SecretString::from("reader")).as_ref())
        })
        .transpose()?
        .unwrap_or(original);
    let (first, info) = source.revise(|prior, delta| {
        let id = delta.try_add_object(dictionary! { "Title" => text_string("first draft") })?;
        assert!(id.0 > prior.max_id);
        delta.trailer.set("Info", id);
        Ok(id)
    })?;
    let (unchanged, ()) = first.revise(|prior, delta| {
        delta.set_object(info, prior.get_object(info)?.clone());
        Ok(())
    })?;
    assert!(ptr::eq(unchanged.bytes(), first.bytes()));
    let rejected = unchanged.revise(|_, delta| {
        delta.set_object(info, text_string("rejected"));
        Err::<(), _>(PdfError::Group(info))
    });
    assert_matches!(rejected, Err(PdfError::Group(id)) if id == info);
    let (second, ()) = first.revise(|_, delta| {
        delta.set_object(info, dictionary! { "Title" => text_string("final draft") });
        Ok(())
    })?;
    assert!(first.bytes().starts_with(source.bytes()));
    assert!(second.bytes().starts_with(first.bytes()));
    assert_eq!(second.structure()?.revision_count(), source.structure()?.revision_count() + 2);
    assert_eq!(second.is_encrypted()?, encrypted);
    assert_eq!(decode_text_string(first.structure()?.get_dictionary(info)?.get(b"Title")?)?, "first draft");
    assert_eq!(decode_text_string(second.structure()?.get_dictionary(info)?.get(b"Title")?)?, "final draft");
    assert_eq!(second.engine()?.page_count()?, 1);
    Ok(())
}

#[test]
fn readers_share_the_original_allocation_and_a_failed_edit_leaves_it_untouched() -> Result<(), Failure> {
    let bytes = Arc::new(sample_doc()?.bytes().to_vec());
    let source = Document::new(bytes.clone(), None)?;
    let other = source.clone();
    assert!(ptr::eq(source.bytes(), bytes.as_slice()));
    assert!(Arc::ptr_eq(&other.engine()?.source_bytes()?, &bytes));
    let failed = source.edit(|editor| {
        editor.set_title("discard me");
        Err::<(), _>(pdf_oxide::Error::InvalidOperation("cancelled".to_owned()))
    });
    assert_matches!(failed, Err(PdfError::Engine(pdf_oxide::Error::InvalidOperation(_))));
    assert_eq!(other.bytes(), bytes.as_slice());
    assert!(Arc::ptr_eq(&source.engine()?.source_bytes()?, &bytes));
    let mapped = Document::from_data(bytes.clone().into(), None)?;
    assert!(ptr::eq(mapped.bytes(), bytes.as_slice()));
    assert!(Arc::ptr_eq(&mapped.engine()?.source_bytes()?, &mapped.engine()?.source_bytes()?));
    Ok(())
}

#[test]
fn changing_encryption_cannot_be_an_incremental_update() -> Result<(), Failure> {
    let source = sample_doc()?;
    let encryption = Some(EncryptionConfig::new("read", "write"));
    assert_matches!(source.save(SaveOptions { encryption, ..SaveOptions::incremental() }), Err(PdfError::IncrementalEncryption));
    Ok(())
}

#[test]
fn compressed_object_streams_reopen_with_both_native_readers() -> Result<(), Failure> {
    let source = sample_doc()?;
    let encryption = Some(EncryptionConfig::new("read", "write").with_algorithm(EncryptionAlgorithm::Aes256));
    let bytes = Arc::new(source.save(SaveOptions { encryption, object_streams: true, ..SaveOptions::full_rewrite() })?);
    let packed = Document::new(bytes.clone(), Some(&SecretString::from("read")))?;
    let reader = packed.engine()?;
    assert!(reader.is_encrypted());
    assert!(Arc::ptr_eq(&reader.source_bytes()?, &bytes));
    assert_eq!(reader.page_count()?, source.page_count());
    assert!(packed.structure()?.was_encrypted());
    assert_eq!(groups(&packed)?.first().map(|(_, group)| &group.name), groups(&source)?.first().map(|(_, group)| &group.name));
    Ok(())
}

#[test]
fn incremental_revisions_on_encrypted_documents_preserve_password_and_editable_data() -> Result<(), Failure> {
    let encrypted = encrypt_doc(&sample_doc()?, EncryptionAlgorithm::Aes128)?;
    let now: Timestamp = "2026-06-15T12:00:00Z".parse()?;
    let updated_fields = BTreeMap::from([(Arc::from("sheet_id"), Arc::from("A-101")), (Arc::from("status"), Arc::from("issued"))]);
    let with_fields = set_fields(&encrypted, "rasm-test", [(0, updated_fields.clone())], now)?;
    assert!(with_fields.bytes().starts_with(encrypted.bytes()), "field edit is incremental");
    assert_eq!(fields(&with_fields, "rasm-test")?, vec![updated_fields.clone()]);

    let current_groups = groups(&with_fields)?;
    let (id, _) = current_groups.first().ok_or(Location::caller())?;
    let updated = Group { name: Arc::from("HiddenBase"), print: Visibility::Visible, view: Visibility::Hidden };
    let with_layers = set(&with_fields, "rasm-test", [(*id, updated.clone())])?;
    let bytes = with_layers.bytes();
    assert!(bytes.starts_with(with_fields.bytes()), "layer edit is incremental");
    assert_matches!(Document::new(bytes.to_vec(), None), Err(PdfError::Load(LoadPdfError::Decryption(DecryptionError::PasswordProtected))));
    let reloaded = Document::new(bytes.to_vec(), Some(&SecretString::from("user-pass")))?;
    assert_eq!(groups(&reloaded)?, vec![(*id, updated)]);
    assert_eq!(fields(&reloaded, "rasm-test")?, vec![updated_fields]);

    let owner = lopdf::Document::load_mem_with_options(bytes, LoadOptions { password: Some("owner-pass".to_owned()), ..LoadOptions::default() })?;
    let page = owner.page_iter().next().ok_or(Location::caller())?;
    let private = owner.get_dictionary(page)?.get_deref(b"PieceInfo", &owner)?.as_dict()?.get_deref(b"rasm-test", &owner)?.as_dict()?.get_deref(b"Private", &owner)?.as_dict()?;
    assert_eq!((decode_text_string(private.get(b"sheet_id")?)?, decode_text_string(private.get(b"status")?)?), ("A-101".to_owned(), "issued".to_owned()));
    assert_eq!(decode_text_string(owner.get_dictionary(*id)?.get(b"Name")?)?, "HiddenBase");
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
    assert_eq!(fields(&with_fields, "app")?, [replacement]);
    let with_both = set_fields(&with_fields, "other", [(0, retained.clone())], now)?;
    let cleared = set_fields(&with_both, "app", [(0, initial), (0, BTreeMap::new())], now)?;
    assert_eq!(fields(&cleared, "app")?, [BTreeMap::new()]);
    assert_eq!(fields(&cleared, "other")?, [retained]);

    let refused = set_fields(&doc, "app", [(3, BTreeMap::new()), (5, BTreeMap::new())], now);
    assert_matches!(refused.err(), Some(PdfError::Refused(errors)) if matches!(errors.as_ref(), [
        (Subject::Page(3), PdfError::Page { index: 3, count: 1 }),
        (Subject::Page(5), PdfError::Page { index: 5, count: 1 })
    ]));
    Ok(())
}
