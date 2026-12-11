use core::cell::Cell;
use std::assert_matches;
use std::collections::{BTreeMap, BTreeSet, HashMap};

use data_encoding::{BASE64, BASE64URL_NOPAD};
use indexmap::IndexMap;
use rasm_ifc::imports::{Fetch, Sri, closure, stack};
use rasm_ifc::{IfcError, Import, Layer, Refusal};
use rstest::rstest;
use sha2::{Digest as _, Sha256, Sha384, Sha512};
use url::Url;
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use crate::{Failure, Missing, header};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn layer_bytes(id: &str, imports: Vec<Import>) -> Result<Vec<u8>, Failure> {
    let document = Layer { header: header(id), imports, schemas: IndexMap::new(), data: Vec::new() };
    Ok(serde_json::to_vec(&document)?)
}

fn sri_tag(alg: Sri, bytes: &[u8], url_safe: bool) -> String {
    let digest = match alg {
        Sri::Sha256 => Sha256::digest(bytes).to_vec(),
        Sri::Sha384 => Sha384::digest(bytes).to_vec(),
        Sri::Sha512 => Sha512::digest(bytes).to_vec(),
    };
    let encoded = if url_safe { BASE64URL_NOPAD.encode(&digest) } else { BASE64.encode(&digest) };
    format!("{alg}-{encoded}")
}

#[rstest]
#[case::sha256_valid(Sri::Sha256, false, false, true)]
#[case::sha384_url_nopad_valid(Sri::Sha384, true, false, true)]
#[case::sha512_valid(Sri::Sha512, false, false, true)]
#[case::sha256_tampered(Sri::Sha256, false, true, false)]
#[tokio::test]
async fn closure_verifies_w3c_sri_digests_and_base64url(#[case] alg: Sri, #[case] url_safe: bool, #[case] tamper: bool, #[case] expect_ok: bool) -> Result<(), Failure> {
    let child_url = Url::parse("https://example.com/child.ifcx")?;
    let main_url = Url::parse("https://example.com/main.ifcx")?;
    let child_bytes = layer_bytes("child", Vec::new())?;
    let mut digest_input = child_bytes.clone();
    if tamper {
        digest_input.push(b' ');
    }
    let main_bytes = layer_bytes("main", vec![Import { uri: "child.ifcx".into(), integrity: Some(sri_tag(alg, &digest_input, url_safe).into()) }])?;
    let store = HashMap::from([(main_url.clone(), main_bytes), (child_url, child_bytes)]);
    let got = closure(
        &Fetch { lock: Some(Sri::Sha384), .. },
        async |location: &Url| store.get(location).cloned().ok_or_else(|| IfcError::Refused { url: location.clone(), reason: Refusal::Scheme }),
        main_url,
        None,
    )
    .await;
    if expect_ok {
        let layers = got?;
        let ids = layers.iter().map(|(_, layer)| &*layer.header.id).collect::<Vec<_>>();
        assert_eq!(ids, ["main", "child"]);
        assert_eq!(layers[1].0.integrity.as_deref(), Some(sri_tag(Sri::Sha384, &digest_input, false).as_str()));
    } else {
        assert_matches!(got, Err(errors) if matches!(errors.first(), IfcError::Refused { reason: Refusal::Integrity, .. }));
    }
    Ok(())
}

#[tokio::test]
async fn closure_enforces_strongest_sri_algorithm() -> Result<(), Failure> {
    let child_url = Url::parse("https://example.com/child.ifcx")?;
    let main_url = Url::parse("https://example.com/main.ifcx")?;
    let child_bytes = layer_bytes("child", Vec::new())?;
    let good256 = sri_tag(Sri::Sha256, &child_bytes, false);
    let bad512 = sri_tag(Sri::Sha512, b"tampered", false);
    let main_bytes = layer_bytes("main", vec![Import { uri: "child.ifcx".into(), integrity: Some(format!("{good256} {bad512}").into()) }])?;
    let store = HashMap::from([(main_url.clone(), main_bytes), (child_url, child_bytes)]);
    let got =
        closure(&Fetch { .. }, async |location: &Url| store.get(location).cloned().ok_or_else(|| IfcError::Refused { url: location.clone(), reason: Refusal::Scheme }), main_url.clone(), None).await;
    assert_matches!(got, Err(errors) if matches!(errors.first(), IfcError::Refused { reason: Refusal::Integrity, .. }), "strongest sha512 mismatch must fail even when sha256 matches");

    Ok(())
}

#[tokio::test]
async fn closure_refuses_unsupported_non_network_import_before_loading() -> Result<(), Failure> {
    let main = Url::parse("https://example.com/main.ifcx")?;
    let refused = Url::parse("urn:ifcx:fixture")?;
    let bytes = layer_bytes("main", vec![Import { uri: refused.as_str().into(), integrity: None }])?;
    let fixture = layer_bytes("fixture", Vec::new())?;
    let calls = Cell::new(0);
    let got = closure(
        &Fetch { .. },
        async |location: &Url| {
            calls.set(calls.get() + 1);
            Ok(if location == &main { bytes.clone() } else { fixture.clone() })
        },
        main.clone(),
        None,
    )
    .await;
    assert_eq!(calls.get(), 1);
    assert_matches!(got, Err(errors) if matches!(errors.first(), IfcError::Refused { url, reason: Refusal::Scheme } if *url == refused));
    Ok(())
}

#[tokio::test]
async fn closure_orders_diamond_dependencies_after_all_importers_without_duplicate_loads() -> Result<(), Failure> {
    let main = Url::parse("https://example.com/main.ifcx")?;
    let left = main.join("left.ifcx")?;
    let right = main.join("right.ifcx")?;
    let base = main.join("base.ifcx")?;
    let imp = |uri: &str| Import { uri: uri.into(), integrity: None };
    let store = HashMap::from([
        (main.clone(), layer_bytes("main", vec![imp("left.ifcx"), imp("right.ifcx")])?),
        (left, layer_bytes("left", vec![imp("base.ifcx")])?),
        (right, layer_bytes("right", vec![imp("base.ifcx")])?),
        (base, layer_bytes("base", Vec::new())?),
    ]);
    let calls = Cell::new(0);
    let got = closure(
        &Fetch { .. },
        async |url: &Url| {
            calls.set(calls.get() + 1);
            store.get(url).cloned().ok_or_else(|| IfcError::Refused { url: url.clone(), reason: Refusal::Scheme })
        },
        main,
        None,
    )
    .await?;
    let ids = got.iter().map(|(_, layer)| &*layer.header.id).collect::<Vec<_>>();
    assert_eq!(calls.get(), 4);
    assert_matches!(&ids, ["main", middle @ .., "base"] if middle.iter().copied().collect::<BTreeSet<_>>() == BTreeSet::from(["left", "right"]));
    Ok(())
}

#[tokio::test]
async fn closure_reports_the_members_of_a_cyclic_import_dependency() -> Result<(), Failure> {
    let main = Url::parse("https://example.com/main.ifcx")?;
    let child = main.join("child.ifcx")?;
    let main_bytes = layer_bytes("main", vec![Import { uri: "child.ifcx".into(), integrity: None }])?;
    let child_bytes = layer_bytes("child", vec![Import { uri: "main.ifcx".into(), integrity: None }])?;
    let store = HashMap::from([(main.clone(), main_bytes), (child.clone(), child_bytes)]);
    let got = closure(&Fetch { .. }, async |url: &Url| store.get(url).cloned().ok_or_else(|| IfcError::Refused { url: url.clone(), reason: Refusal::Scheme }), main.clone(), None).await;
    let Err(errors) = got else { return Err(Failure::Missing(Missing::CyclicImportRefusal)) };
    let cycles = errors
        .iter()
        .filter_map(|error| match error {
            IfcError::Refused { url, reason: Refusal::Cycle } => Some(url),
            IfcError::Refused { reason: Refusal::Scheme | Refusal::Integrity, .. }
            | IfcError::Decode { .. }
            | IfcError::Request { .. }
            | IfcError::Read { .. }
            | IfcError::Url { .. }
            | IfcError::Cycle { .. }
            | IfcError::Missing { .. }
            | IfcError::Attribute { .. }
            | IfcError::Invalid { .. }
            | IfcError::Name { .. }
            | IfcError::Epsg { .. }
            | IfcError::Vertices { .. }
            | IfcError::Conflict { .. }
            | IfcError::Mesh { .. }
            | IfcError::Cloud { .. } => None,
        })
        .collect::<BTreeSet<_>>();
    assert_eq!(cycles, BTreeSet::from([&main, &child]));
    Ok(())
}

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
    let layers = stack(&client, &Fetch { .. }, &mirrors, Url::parse("https://upstream.invalid/schemas/main.ifcx")?).await?;
    assert_eq!(layers.iter().map(|(_, layer)| &*layer.header.id).collect::<Vec<_>>(), ["main", "base"]);
    Ok(())
}
