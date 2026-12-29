use indexmap::IndexMap;
use serde::{Deserialize, Serialize};
use serde_with::DefaultOnNull;
use url::Url;

use crate::schemas::Schema;
use crate::{IfcError, Name, Path};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Layer {
    pub header: Header,
    pub imports: Vec<Import>,
    pub schemas: IndexMap<Box<str>, Schema>,
    pub data: Vec<Node>,
}

impl Layer {
    pub fn read(bytes: &[u8], url: Option<&Url>) -> Result<Self, IfcError> {
        let mut json = serde_json::Deserializer::from_slice(bytes);
        serde_path_to_error::deserialize(&mut json)
            .and_then(|layer| json.end().map(|()| layer).map_err(|source| serde_path_to_error::Error::new(serde_path_to_error::Track::new().path(), source)))
            .map_err(|source| IfcError::Decode { url: url.cloned(), source })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Header {
    pub id: Box<str>,
    pub ifcx_version: IfcxVersion,
    pub data_version: Box<str>,
    pub author: Box<str>,
    pub timestamp: Box<str>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum IfcxVersion {
    #[serde(rename = "ifcx_alpha")]
    Alpha,
}

#[serde_with::skip_serializing_none]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Import {
    pub uri: Box<str>,
    pub integrity: Option<Box<str>> = None,
}

#[serde_with::apply(IndexMap => #[serde_as(as = "DefaultOnNull")] #[serde(default, skip_serializing_if = "IndexMap::is_empty")])]
#[serde_with::serde_as]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(bound(serialize = "V: Serialize", deserialize = "V: Deserialize<'de>"))]
pub struct Node<V = serde_json::Value> {
    pub path: Path,
    pub children: IndexMap<Name, Option<Path>>,
    pub inherits: IndexMap<Name, Option<Path>>,
    pub attributes: IndexMap<Box<str>, Option<V>>,
}

impl<V> Node<V> {
    #[must_use]
    pub fn new(path: Path) -> Self { Self { path, children: IndexMap::new(), inherits: IndexMap::new(), attributes: IndexMap::new() } }

    pub(crate) fn apply(&mut self, Self { children, mut inherits, attributes, path: _ }: Self) {
        self.children.extend(children);
        self.attributes.extend(attributes);
        inherits.retain(|name, target| match self.inherits.get_mut(name) {
            Some(stated @ Some(_)) if target.is_some() => {
                *stated = target.take();
                false
            }
            Some(_) | None => true,
        });
        inherits.keys().any(|name| self.inherits.contains_key(name)).then(|| self.inherits.retain(|name, _| !inherits.contains_key(name)));
        self.inherits.extend(inherits);
    }
}
