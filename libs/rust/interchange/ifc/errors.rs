use core::num::ParseIntError;
#[cfg(feature = "geometry")]
use core::num::TryFromIntError;
use std::sync::Arc;

use nonempty_collections::NEVec;
use url::Url;

use crate::composition::Subject;
#[cfg(feature = "pcd")]
use crate::geometry::Column;
use crate::{Name, Path};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Refusal {
    #[display("unsupported scheme")]
    Scheme,
    #[display("integrity mismatch")]
    Integrity,
    #[display("cyclic import dependency")]
    Cycle,
}

#[derive(Debug, Clone, Copy, PartialEq, thiserror::Error)]
#[non_exhaustive]
pub enum Fault {
    #[error("has no schema")]
    Undeclared,
    #[error("is absent")]
    Absent,
    #[cfg(feature = "pcd")]
    #[error("lacks PCD field {0}")]
    Column(Column),
    #[cfg(feature = "geometry")]
    #[error("holds {colors} colors for {points} points")]
    Colors { colors: usize, points: usize },
    #[error("holds {count} values outside whole tuples")]
    Partial { count: usize },
    #[cfg(feature = "geometry")]
    #[error("counts curve vertices other than its {points} points")]
    Counts { points: usize },
    #[cfg(feature = "geometry")]
    #[error("names vertex {index} of {points} points")]
    Face { index: u32, points: usize },
    #[error("holds {value} outside its range")]
    Range { value: f64 },
    #[cfg(feature = "geometry")]
    #[error("is singular or projective")]
    Singular,
    #[error("cants {cant} past rail head distance {distance}")]
    Cant { cant: f64, distance: f64 },
    #[error("names a segment type IFC 4.3 does not define")]
    Unknown,
    #[error("lacks the values that determine its geometry")]
    Underdetermined,
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum IfcError {
    #[error("{} holds no IFCX layer", .url.as_ref().map_or("input", Url::as_str))]
    Decode { url: Option<Url>, source: serde_path_to_error::Error<serde_json::Error> },
    #[cfg(feature = "fetch")]
    #[error("import {url} is unreachable")]
    Request { url: Url, source: reqwest::Error },
    #[cfg(feature = "fetch")]
    #[error("import {url} is unreadable")]
    Read { url: Url, source: std::io::Error },
    #[error("import {uri} is no URL")]
    Url { uri: Box<str>, source: url::ParseError },
    #[error("import {url}: {reason}")]
    Refused { url: Url, reason: Refusal },

    #[error("{head} composes through itself")]
    Cycle { head: Name },
    #[error("no node at {path}")]
    Missing { path: Path },
    #[error("{attribute} on {node} {reason}")]
    Attribute { node: Path, attribute: Box<str>, reason: Fault },
    #[error("{node} holds {attribute} outside its schema")]
    Invalid { node: Path, attribute: Box<str>, source: serde_path_to_error::Error<serde_json::Error> },
    #[error("node name {name} is empty or holds a slash")]
    Name { name: Arc<str> },
    #[error("{node} names {attribute} with no EPSG code")]
    Epsg { node: Path, attribute: Box<str>, source: ParseIntError },
    #[cfg(feature = "geometry")]
    #[error("{node} holds a curve of {count} vertices, past the u32 vertex count range")]
    Vertices { node: Path, count: usize, source: TryFromIntError },
    #[error("{path} holds conflicting opinions on {opinion}")]
    Conflict { path: Path, opinion: Subject },
    #[cfg(feature = "geometry")]
    #[error("{node} holds no triangle mesh")]
    Mesh { node: Path, source: parry3d_f64::shape::TriMeshBuilderError },
    #[cfg(feature = "pcd")]
    #[error("{node} holds an unreadable PCD point cloud")]
    Cloud { node: Path, source: pcd_rs::Error },
}

impl From<IfcError> for NEVec<IfcError> {
    fn from(value: IfcError) -> Self { Self::new(value) }
}
