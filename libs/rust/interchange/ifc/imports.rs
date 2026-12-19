use core::num::NonZero;
use core::{convert, iter};
#[cfg(feature = "fetch")]
use std::collections::BTreeMap;
use std::collections::HashMap;

#[cfg(feature = "fetch")]
use bytes::Bytes;
use data_encoding::{BASE64, BASE64_NOPAD, BASE64URL_NOPAD};
use futures::StreamExt as _;
use futures::stream::{self, FuturesUnordered};
use indexmap::IndexSet;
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

use crate::{IfcError, Import, Layer, Refusal};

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

impl Fetch {
    #[cfg(feature = "fetch")]
    pub async fn stack(&self, client: &Client, mirrors: &BTreeMap<Url, Url>, main: Url) -> Result<NEVec<(Import, Layer)>, NEVec<IfcError>> {
        let load = async |url: &Url| -> Result<Bytes, IfcError> {
            let location = mirrors
                .range(..=url)
                .rev()
                .find_map(|(prefix, mirror)| {
                    let relative = prefix.make_relative(url).filter(|relative| !relative.starts_with("../") && (relative.is_empty() || prefix.path().ends_with('/')))?;
                    let reference = match mirror.path_segments().and_then(|mut segments| segments.next_back()) {
                        Some(last) if !(last.is_empty() || relative.is_empty()) => format!("./{last}/{relative}"),
                        Some(_) | None => relative,
                    };
                    Some(mirror.join(&reference).map_err(|source| IfcError::Url { uri: reference.into_boxed_str(), source }))
                })
                .transpose()?
                .unwrap_or_else(|| url.clone());
            let unreachable = |source| IfcError::Request { url: url.clone(), source };
            match location.scheme().parse() {
                Ok(Scheme::File) if let Ok(path) = location.to_file_path() =>
                    blocking::unblock(move || fs_err::read(path)).await.map(Bytes::from).map_err(|source| IfcError::Read { url: url.clone(), source }),
                Ok(Scheme::Http) => client.get(location).send().await.and_then(Response::error_for_status).map_err(unreachable)?.bytes().await.map_err(unreachable),
                Ok(Scheme::File) | Err(strum::ParseError::VariantNotFound) => Err(IfcError::Refused { url: url.clone(), reason: Refusal::Scheme }),
            }
        };
        self.resolve(load, main, None).await
    }

    pub async fn resolve<L, B>(&self, load: L, main: Url, main_layer: Option<Layer>) -> Result<NEVec<(Import, Layer)>, NEVec<IfcError>>
    where
        L: AsyncFn(&Url) -> Result<B, IfcError>,
        B: AsRef<[u8]> + Send + 'static,
    {
        let imported = |declared: &mut IndexSet<Url>, url: &Url, imports: &[Import]| -> (Vec<(usize, Option<Box<str>>)>, Vec<IfcError>) {
            let remote = url.origin().is_tuple();
            imports
                .iter()
                .map(|Import { uri, integrity }| match url.join(uri) {
                    Ok(target) if remote && !target.origin().is_tuple() => Err(IfcError::Refused { url: target, reason: Refusal::Scheme }),
                    Ok(target) => Ok((declared.insert_full(target).0, integrity.clone())),
                    Err(source) => Err(IfcError::Url { uri: uri.clone(), source }),
                })
                .partition_result()
        };
        let retrieved = async |index: usize, url: Url| -> Result<(usize, Url, Layer, B), IfcError> {
            let bytes = load(&url).await?;
            blocking::unblock(move || Layer::read(bytes.as_ref(), Some(&url)).map(|layer| (index, url, layer, bytes))).await
        };
        let verified = |metadata: &str, bytes: &[u8]| {
            let tokens = metadata.split_whitespace().filter_map(|expression| {
                let (name, hash) = expression.split_once('?').map_or(expression, |(hash, _)| hash).split_once('-')?;
                Some((name.parse::<Sri>().ok()?, hash.trim_end_matches('=')))
            });
            tokens.clone().map(|(sri, _)| sri).max().is_none_or(|strongest| {
                let digest = strongest.digest(bytes);
                let encoded = [BASE64_NOPAD, BASE64URL_NOPAD].map(|encoding| encoding.encode(&digest));
                tokens.filter(|&(sri, _)| sri == strongest).cartesian_product(&encoded).any(|((_, hash), encoded)| encoded == hash)
            })
        };
        let (head, head_bytes) = match main_layer {
            Some(layer) => (layer, None),
            None => retrieved(0, main.clone()).await.map(|(.., layer, bytes)| (layer, Some(bytes)))?,
        };
        let mut declared = IndexSet::from([main.clone()]);
        let (head_targets, head_refused) = imported(&mut declared, &main, &head.imports);
        let (loaded, failures): (Vec<_>, Vec<_>) = stream::unfold((&mut declared, FuturesUnordered::new(), 1), async |(register, mut loading, launched)| {
            let opened = launched + (register.len() - launched).min(self.limit.get() - loading.len());
            loading.extend(register[launched..opened].iter().cloned().zip(launched..).map(|(url, index)| retrieved(index, url)));
            let settled = match loading.next().await? {
                Ok((position, url, layer, bytes)) => {
                    let (targets, refused) = imported(register, &url, &layer.imports);
                    Either::Left(iter::once(Either::Left((position, url, layer, bytes, targets))).chain(refused.into_iter().map(Either::Right)))
                }
                Err(failure) => Either::Right(iter::once(Either::Right(failure))),
            };
            Some((stream::iter(settled), (register, loading, opened)))
        })
        .flatten()
        .collect::<Vec<_>>()
        .await
        .into_iter()
        .partition_map(convert::identity);
        let lock = self.lock;
        blocking::unblock(move || {
            let (mut nodes, imports): (HashMap<_, _>, Vec<_>) = loaded.into_iter().map(|(position, url, layer, bytes, targets)| ((position, (url, layer, bytes)), (position, targets))).unzip();
            let imports = iter::once((0, head_targets)).chain(imports).collect::<Vec<_>>();
            let graph = imports.iter().flat_map(|(importer, targets)| targets.iter().rev().map(move |&(target, _)| (*importer, target))).collect::<DiGraphMap<usize, ()>>();
            let declarations = imports.into_iter().flat_map(|(_, targets)| targets).filter_map(|(target, integrity)| integrity.map(|integrity| (target, integrity))).into_group_map();
            let cycles = kosaraju_scc(&graph).into_iter().filter(|members| !matches!(members, [only] if !graph.contains_edge(*only, *only))).flatten();
            let refusals = head_refused
                .into_iter()
                .chain(failures)
                .chain(cycles.filter_map(|index| declared.get_index(index)).map(|url| IfcError::Refused { url: url.clone(), reason: Refusal::Cycle }))
                .map(Err)
                .collect::<Validated<(), _>>();
            let resolved = |index: usize, url: &Url, layer: Layer, bytes: Option<B>| {
                let bytes = bytes.as_ref().map(AsRef::as_ref);
                let integrity = bytes.zip(lock).map(|(bytes, sri)| format!("{sri}-{}", BASE64.encode_display(&sri.digest(bytes))).into_boxed_str());
                bytes
                    .into_iter()
                    .cartesian_product(declarations.get(&index).into_iter().flatten())
                    .all(|(bytes, declaration)| verified(declaration, bytes))
                    .ok_or_else(|| IfcError::Refused { url: url.clone(), reason: Refusal::Integrity })
                    .map(|()| (Import { uri: url.as_str().into(), integrity }, layer))
            };
            let dependencies = DfsPostOrder::new(&graph, 0)
                .iter(&graph)
                .collect::<Vec<_>>()
                .into_iter()
                .rev()
                .filter_map(|position| nodes.remove(&position).map(|(url, layer, bytes)| resolved(position, &url, layer, Some(bytes))))
                .collect();
            Validated::from(resolved(0, &main, head, head_bytes)).map3(refusals, dependencies, |first, (), rest: Vec<_>| NEVec::from((first, rest))).ok()
        })
        .await
    }
}
