use core::cell::Cell;
use core::iter;
use std::assert_matches;
use std::collections::{BTreeMap, BTreeSet, HashMap};

use data_encoding::{BASE64, BASE64URL_NOPAD, Encoding};
use indexmap::IndexMap;
use nonempty_collections::NEVec;
use rasm_ifc::imports::{Fetch, Sri};
use rasm_ifc::{IfcError, Import, Layer, Refusal};
use rstest::rstest;
use sha2::{Digest as _, Sha256, Sha384, Sha512};
use url::Url;
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use crate::{Failure, layer};

// --- [FIXTURES] ------------------------------------------------------------------------

async fn resolve(fetch: Fetch, (main, body): (Url, Vec<u8>), documents: impl IntoIterator<Item = (Url, Vec<u8>)>) -> (Result<NEVec<(Import, Layer)>, NEVec<IfcError>>, usize) {
    let documents = iter::once((main.clone(), body)).chain(documents).collect::<HashMap<_, _>>();
    let reads = Cell::new(0);
    let result = fetch
        .resolve(
            async |url: &Url| {
                reads.set(reads.get() + 1);
                documents.get(url).cloned().ok_or_else(|| IfcError::Refused { url: url.clone(), reason: Refusal::Scheme })
            },
            main,
            None,
        )
        .await;
    (result, reads.get())
}

fn layer_bytes(id: &str, imports: Vec<Import>) -> Result<Vec<u8>, Failure> {
    let document = Layer { imports, ..layer(id, IndexMap::new(), Vec::new()) };
    Ok(serde_json::to_vec(&document)?)
}

fn sri_tag(alg: Sri, bytes: &[u8], encoding: &Encoding) -> String {
    let digest = match alg {
        Sri::Sha256 => Sha256::digest(bytes).to_vec(),
        Sri::Sha384 => Sha384::digest(bytes).to_vec(),
        Sri::Sha512 => Sha512::digest(bytes).to_vec(),
    };
    format!("{alg}-{}", encoding.encode(&digest))
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [DEPENDENCIES]

#[tokio::test]
async fn closure_orders_diamond_dependencies_after_all_importers_without_duplicate_loads() -> Result<(), Failure> {
    let main = Url::parse("https://example.com/main.ifcx")?;
    let left = main.join("left.ifcx")?;
    let right = main.join("right.ifcx")?;
    let base = main.join("base.ifcx")?;
    let imp = |uri: &str| Import { uri: uri.into(), integrity: None };
    let head = (main, layer_bytes("main", vec![imp("left.ifcx"), imp("right.ifcx")])?);
    let documents = [(left, layer_bytes("left", vec![imp("base.ifcx")])?), (right, layer_bytes("right", vec![imp("base.ifcx")])?), (base, layer_bytes("base", Vec::new())?)];
    let (got, calls) = resolve(Fetch { .. }, head, documents).await;
    let got = got?;
    let mut ids = got.iter().map(|(_, layer)| &*layer.header.id);
    assert_eq!(calls, 4);
    assert_eq!((ids.next(), ids.next_back(), ids.collect::<BTreeSet<_>>()), (Some("main"), Some("base"), BTreeSet::from(["left", "right"])));
    Ok(())
}

#[tokio::test]
async fn closure_reports_the_members_of_a_cyclic_import_dependency() -> Result<(), Failure> {
    let main = Url::parse("https://example.com/main.ifcx")?;
    let child = main.join("child.ifcx")?;
    let main_bytes = layer_bytes("main", vec![Import { uri: "child.ifcx".into(), integrity: None }])?;
    let child_bytes = layer_bytes("child", vec![Import { uri: "main.ifcx".into(), integrity: None }])?;
    let (got, _) = resolve(Fetch { .. }, (main.clone(), main_bytes), [(child.clone(), child_bytes)]).await;
    let errors = got.err().ok_or(core::panic::Location::caller())?;
    let cycles = errors
        .iter()
        .filter_map(|error| match error {
            IfcError::Refused { url, reason: Refusal::Cycle } => Some(url),
            _ => None,
        })
        .collect::<BTreeSet<_>>();
    assert_eq!(cycles, BTreeSet::from([&main, &child]));
    Ok(())
}

#[tokio::test]
async fn closure_refuses_unsupported_non_network_import_before_loading() -> Result<(), Failure> {
    let main = Url::parse("https://example.com/main.ifcx")?;
    let refused = Url::parse("urn:ifcx:fixture")?;
    let bytes = layer_bytes("main", vec![Import { uri: refused.as_str().into(), integrity: None }])?;
    let fixture = layer_bytes("fixture", Vec::new())?;
    let (got, calls) = resolve(Fetch { .. }, (main, bytes), [(refused.clone(), fixture)]).await;
    assert_eq!(calls, 1);
    assert_matches!(got, Err(errors) if matches!(errors.first(), IfcError::Refused { url, reason: Refusal::Scheme } if *url == refused));
    Ok(())
}

// --- [INTEGRITY]

#[rstest]
#[case::sha256_valid(Sri::Sha256, BASE64, None)]
#[case::sha384_url_nopad_valid(Sri::Sha384, BASE64URL_NOPAD, None)]
#[case::sha512_valid(Sri::Sha512, BASE64, None)]
#[case::sha256_tampered(Sri::Sha256, BASE64, Some(b' '))]
#[tokio::test]
async fn closure_verifies_w3c_sri_digests_and_base64url(#[case] alg: Sri, #[case] encoding: Encoding, #[case] appended: Option<u8>) -> Result<(), Failure> {
    let child_url = Url::parse("https://example.com/child.ifcx")?;
    let main_url = Url::parse("https://example.com/main.ifcx")?;
    let child_bytes = layer_bytes("child", Vec::new())?;
    let mut digest_input = child_bytes.clone();
    digest_input.extend(appended);
    let main_bytes = layer_bytes("main", vec![Import { uri: "child.ifcx".into(), integrity: Some(sri_tag(alg, &digest_input, &encoding).into()) }])?;
    let (got, _) = resolve(Fetch { lock: Some(Sri::Sha384), .. }, (main_url, main_bytes), [(child_url, child_bytes)]).await;
    match appended {
        None => {
            let layers = got?;
            let ids = layers.iter().map(|(_, layer)| &*layer.header.id).collect::<Vec<_>>();
            assert_eq!(ids, ["main", "child"]);
            assert_eq!(layers[1].0.integrity.as_deref(), Some(sri_tag(Sri::Sha384, &digest_input, &BASE64).as_str()));
        }
        Some(_) => assert_matches!(got, Err(errors) if matches!(errors.first(), IfcError::Refused { reason: Refusal::Integrity, .. })),
    }
    Ok(())
}

#[tokio::test]
async fn closure_enforces_strongest_sri_algorithm() -> Result<(), Failure> {
    let child_url = Url::parse("https://example.com/child.ifcx")?;
    let main_url = Url::parse("https://example.com/main.ifcx")?;
    let child_bytes = layer_bytes("child", Vec::new())?;
    let good256 = sri_tag(Sri::Sha256, &child_bytes, &BASE64);
    let bad512 = sri_tag(Sri::Sha512, b"tampered", &BASE64);
    let main_bytes = layer_bytes("main", vec![Import { uri: "child.ifcx".into(), integrity: Some(format!("{good256} {bad512}").into()) }])?;
    let (got, _) = resolve(Fetch { .. }, (main_url, main_bytes), [(child_url, child_bytes)]).await;
    assert_matches!(got, Err(errors) if matches!(errors.first(), IfcError::Refused { reason: Refusal::Integrity, .. }), "strongest sha512 mismatch must fail even when sha256 matches");

    Ok(())
}

// --- [MIRRORS]

#[tokio::test]
async fn stack_mirror_without_trailing_slash_preserves_final_path_segment() -> Result<(), Failure> {
    let server = MockServer::start().await;
    let base_bytes = layer_bytes("base", Vec::new())?;
    let main_bytes = layer_bytes("main", vec![Import { uri: "base.ifcx".into(), integrity: None }])?;
    Mock::given(method("GET")).and(path("/mirror/main.ifcx")).respond_with(ResponseTemplate::new(200).set_body_bytes(main_bytes)).mount(&server).await;
    Mock::given(method("GET")).and(path("/mirror/base.ifcx")).respond_with(ResponseTemplate::new(200).set_body_bytes(base_bytes)).mount(&server).await;

    let prefix = Url::parse("https://upstream.invalid/schemas/")?;
    let mirror = Url::parse(&format!("{}/mirror", server.uri()))?;
    let mirrors = BTreeMap::from([(prefix, mirror)]);
    let client = reqwest::Client::new();
    let layers = Fetch { .. }.stack(&client, &mirrors, Url::parse("https://upstream.invalid/schemas/main.ifcx")?).await?;
    assert_eq!(layers.iter().map(|(_, layer)| &*layer.header.id).collect::<Vec<_>>(), ["main", "base"]);
    Ok(())
}
