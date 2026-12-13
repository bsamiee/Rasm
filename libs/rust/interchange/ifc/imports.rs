use core::iter;
use core::num::NonZero;
use std::collections::BTreeMap;

#[cfg(feature = "fetch")]
use bytes::Bytes;
use data_encoding::{BASE64, BASE64_NOPAD, BASE64URL_NOPAD};
use futures::StreamExt as _;
use futures::stream::{self, FuturesUnordered};
use indexmap::IndexMap;
use itertools::{Either, Itertools as _};
use nonempty_collections::NEVec;
use petgraph::algo::kosaraju_scc;
use petgraph::graphmap::DiGraphMap;
use petgraph::visit::{DfsPostOrder, Walker as _};
#[cfg(feature = "fetch")]
use reqwest::{Client, Response};
use sha2::{Digest as _, Sha256, Sha384, Sha512};
use url::Url;
use validated::Validated;

use crate::{IfcError, Import, Layer, Refusal, read};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, strum::EnumString, strum::Display)]
#[strum(serialize_all = "lowercase")]
pub enum Sri {
    Sha256,
    Sha384,
    Sha512,
}

impl Sri {
    fn digest(self, bytes: &[u8]) -> Vec<u8> {
        match self {
            Self::Sha256 => Sha256::digest(bytes).to_vec(),
            Self::Sha384 => Sha384::digest(bytes).to_vec(),
            Self::Sha512 => Sha512::digest(bytes).to_vec(),
        }
    }
}

#[cfg(feature = "fetch")]
#[derive(Debug, Clone, Copy, strum::EnumString)]
#[strum(serialize_all = "lowercase")]
enum Scheme {
    File,
    #[strum(serialize = "http", serialize = "https")]
    Http,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Fetch {
    pub limit: NonZero<usize> = NonZero::new(8).unwrap(),
    pub lock: Option<Sri> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[cfg(feature = "fetch")]
pub async fn stack(
    client: &Client,
    fetch: &Fetch,
    mirrors: &BTreeMap<Url, Url>,
    main: Url,
) -> Result<NEVec<(Import, Layer)>, NEVec<IfcError>> {
    let load = async |url: &Url| -> Result<Bytes, IfcError> {
        let location = mirrors
            .range(..=url)
            .rev()
            .find_map(|(prefix, mirror)| {
                let relative = prefix.make_relative(url).filter(|relative| {
                    !relative.starts_with("../")
                        && (relative.is_empty() || prefix.path().ends_with('/'))
                })?;
                let reference = match mirror
                    .path_segments()
                    .and_then(|mut segments| segments.next_back())
                {
                    Some(last) if !last.is_empty() && !relative.is_empty() => {
                        format!("./{last}/{relative}")
                    }
                    Some(_) | None => relative,
                };
                Some(mirror.join(&reference).map_err(|source| IfcError::Url {
                    uri: reference.into_boxed_str(),
                    source,
                }))
            })
            .transpose()?
            .unwrap_or_else(|| url.clone());
        let refused = || IfcError::Refused {
            url: url.clone(),
            reason: Refusal::Scheme,
        };
        match location.scheme().parse() {
            Ok(Scheme::File) => {
                let path = location.to_file_path().map_err(|()| refused())?;
                blocking::unblock(move || fs_err::read(path))
                    .await
                    .map(Bytes::from)
                    .map_err(|source| IfcError::Read {
                        url: url.clone(),
                        source,
                    })
            }
            Ok(Scheme::Http) => {
                let unreachable = |source| IfcError::Request {
                    url: url.clone(),
                    source,
                };
                client
                    .get(location)
                    .send()
                    .await
                    .and_then(Response::error_for_status)
                    .map_err(unreachable)?
                    .bytes()
                    .await
                    .map_err(unreachable)
            }
            Err(strum::ParseError::VariantNotFound) => Err(refused()),
        }
    };
    closure(fetch, load, main, None).await
}

pub async fn closure<L, B>(
    fetch: &Fetch,
    load: L,
    main: Url,
    main_layer: Option<Layer>,
) -> Result<NEVec<(Import, Layer)>, NEVec<IfcError>>
where
    L: AsyncFn(&Url) -> Result<B, IfcError>,
    B: AsRef<[u8]> + Send + 'static,
{
    let imported = |declared: &mut IndexMap<Url, Vec<Box<str>>>,
                    importer: &Url,
                    imports: &[Import]|
     -> (Vec<usize>, Vec<IfcError>) {
        let remote = importer.origin().is_tuple();
        imports
            .iter()
            .map(|Import { uri, integrity }| match importer.join(uri) {
                Ok(target) if remote && !target.origin().is_tuple() => Err(IfcError::Refused {
                    url: target,
                    reason: Refusal::Scheme,
                }),
                Ok(target) => {
                    let entry = declared.entry(target);
                    let index = entry.index();
                    entry.or_default().extend(integrity.clone());
                    Ok(index)
                }
                Err(source) => Err(IfcError::Url {
                    uri: uri.clone(),
                    source,
                }),
            })
            .partition_result()
    };
    let retrieved = async |index: usize, url: Url| -> Result<(usize, Url, Layer, B), IfcError> {
        let bytes = load(&url).await?;
        blocking::unblock(move || {
            read(bytes.as_ref(), Some(&url)).map(|layer| (index, url, layer, bytes))
        })
        .await
    };
    let verified = |metadata: &str, bytes: &[u8]| {
        let tokens = metadata.split_whitespace().filter_map(|expression| {
            let (name, hash) = expression
                .split_once('?')
                .map_or(expression, |(hash, _)| hash)
                .split_once('-')?;
            Some((name.parse::<Sri>().ok()?, hash.trim_end_matches('=')))
        });
        tokens
            .clone()
            .map(|(sri, _)| sri)
            .max()
            .is_none_or(|strongest| {
                let digest = strongest.digest(bytes);
                let encoded =
                    [BASE64_NOPAD, BASE64URL_NOPAD].map(|encoding| encoding.encode(&digest));
                tokens
                    .filter(|&(sri, _)| sri == strongest)
                    .any(|(_, hash)| encoded.iter().any(|encoded| encoded == hash))
            })
    };
    let (head, head_bytes) = match main_layer {
        Some(layer) => (layer, None),
        None => retrieved(0, main.clone())
            .await
            .map(|(.., layer, bytes)| (layer, Some(bytes)))
            .map_err(NEVec::new)?,
    };
    let mut declared = IndexMap::from([(main.clone(), Vec::new())]);
    let (head_imports, head_refused) = imported(&mut declared, &main, &head.imports);
    let mut loaded = BTreeMap::new();
    let failures = stream::iter(head_refused)
        .chain(
            stream::unfold(
                (&mut declared, &mut loaded, FuturesUnordered::new(), 1),
                async |(register, layers, mut loading, launched)| {
                    let opened = register
                        .len()
                        .min(launched + fetch.limit.get() - loading.len());
                    loading.extend(
                        register[launched..opened]
                            .keys()
                            .cloned()
                            .zip(launched..)
                            .map(|(url, index)| retrieved(index, url)),
                    );
                    let refused = match loading.next().await? {
                        Ok((position, url, layer, bytes)) => {
                            let (targets, refused) = imported(register, &url, &layer.imports);
                            layers.insert(position, (layer, Some(bytes), targets));
                            Either::Left(refused.into_iter())
                        }
                        Err(failure) => Either::Right(iter::once(failure)),
                    };
                    Some((stream::iter(refused), (register, layers, loading, opened)))
                },
            )
            .flatten(),
        )
        .collect::<Vec<_>>()
        .await;
    let lock = fetch.lock;
    blocking::unblock(move || {
        let graph = head_imports
            .iter()
            .rev()
            .map(|&import| (0, import))
            .chain(loaded.iter().flat_map(|(&importer, (.., imports))| {
                imports.iter().rev().map(move |&import| (importer, import))
            }))
            .collect::<DiGraphMap<_, ()>>();
        let cycles = kosaraju_scc(&graph)
            .into_iter()
            .filter(|members| !matches!(members, [only] if !graph.contains_edge(*only, *only)))
            .flatten();
        let refusals = failures
            .into_iter()
            .chain(
                cycles
                    .filter_map(|index| declared.get_index(index))
                    .map(|(url, _)| IfcError::Refused {
                        url: url.clone(),
                        reason: Refusal::Cycle,
                    }),
            )
            .map(Err)
            .collect::<Validated<(), _>>();
        let resolved = |(url, metadata): (&Url, &Vec<Box<str>>), layer: Layer, bytes: Option<B>| {
            let bytes = bytes.as_ref().map(AsRef::as_ref);
            bytes
                .is_none_or(|bytes| {
                    metadata
                        .iter()
                        .all(|declaration| verified(declaration, bytes))
                })
                .ok_or_else(|| IfcError::Refused {
                    url: url.clone(),
                    reason: Refusal::Integrity,
                })
                .map(|()| {
                    (
                        Import {
                            uri: url.as_str().into(),
                            integrity: bytes.zip(lock).map(|(bytes, sri)| {
                                format!("{sri}-{}", BASE64.encode_display(&sri.digest(bytes)))
                                    .into_boxed_str()
                            }),
                        },
                        layer,
                    )
                })
        };
        let dependencies = DfsPostOrder::new(&graph, 0)
            .iter(&graph)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .filter_map(|index| declared.get_index(index).zip(loaded.remove(&index)))
            .map(|(entry, (layer, bytes, _))| resolved(entry, layer, bytes))
            .collect::<Validated<Vec<_>, _>>();
        Validated::from(resolved((&main, &declared[0]), head, head_bytes))
            .map3(refusals, dependencies, |first, (), rest| {
                NEVec::from((first, rest))
            })
            .ok()
    })
    .await
}
