#![feature(default_field_values)]

use indexmap::IndexMap;
use nonempty_collections::{NEVec, nev};
use rasm_drawing::{PositiveLength, PositiveLengthError};
use rasm_ifc::schemas::{DataType, ObjectRestrictions, Schema, ValueDescription};
use rasm_ifc::{Header, IfcError, IfcxVersion, Layer, Name, Node, Path};
use uom::si::f64::Length;
use uom::si::length::meter;

// --- [MODULES] -------------------------------------------------------------------------

mod alignment;
mod composition;
mod edits;
mod geometry;
mod imports;
mod schemas;
mod spatial;
mod viewpoints;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
enum Failure {
    Ifc(IfcError),
    #[display("multiple IFC errors: {_0:?}")]
    IfcMany(#[error(not(source))] NEVec<IfcError>),
    Json(serde_json::Error),
    Url(url::ParseError),
    Length(PositiveLengthError),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static core::panic::Location<'static>),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn name(raw: &str) -> Result<Name, Failure> { Name::try_new(raw.into()).map_err(Failure::from) }

fn path(raw: &str) -> Result<Path, Failure> { raw.parse().map_err(Failure::from) }

fn meters(value: f64) -> Result<PositiveLength, Failure> { PositiveLength::try_new(Length::new::<meter>(value)).map_err(Failure::from) }

// --- [FIXTURES] ------------------------------------------------------------------------

fn composed(input: Layer) -> Result<rasm_ifc::Model, Failure> { rasm_ifc::composition::compose(nev![input]).map_err(Failure::from) }

fn layer(id: &str, schemas: IndexMap<Box<str>, Schema>, data: Vec<Node>) -> Layer { Layer { header: header(id), imports: Vec::new(), schemas, data } }

fn header(id: &str) -> Header { Header { id: id.into(), ifcx_version: IfcxVersion::Alpha, data_version: "1.0".into(), author: "tester".into(), timestamp: "2026-03-15T00:00:00Z".into() } }

fn schemas<'id>(entries: impl IntoIterator<Item = (&'id str, DataType)>) -> IndexMap<Box<str>, Schema> { definitions(entries.into_iter().map(|(id, data_type)| (id, described(data_type)))) }

fn definitions<'id>(entries: impl IntoIterator<Item = (&'id str, ValueDescription)>) -> IndexMap<Box<str>, Schema> {
    entries.into_iter().map(|(id, value)| (id.into(), Schema { uri: None, value })).collect()
}

fn described(data_type: DataType) -> ValueDescription { ValueDescription { data_type, optional: false, inherits: Vec::new() } }

fn object<'field>(fields: impl IntoIterator<Item = (&'field str, ValueDescription)>) -> DataType {
    DataType::Object { restrictions: Some(ObjectRestrictions { values: fields.into_iter().map(|(key, value)| (key.into(), value)).collect() }) }
}

fn objects<'id>(ids: impl IntoIterator<Item = &'id str>) -> impl Iterator<Item = (&'id str, DataType)> { ids.into_iter().map(|id| (id, DataType::Object { restrictions: None })) }

fn node<'id, V>(path: Path, attributes: impl IntoIterator<Item = (&'id str, V)>) -> Node<V> {
    Node { attributes: attributes.into_iter().map(|(id, value)| (id.into(), Some(value))).collect(), ..Node::new(path) }
}

fn links<'id, 'target>(entries: impl IntoIterator<Item = (&'id str, &'target str)>) -> Result<IndexMap<Name, Option<Path>>, Failure> {
    entries.into_iter().map(|(id, target)| Ok((name(id)?, Some(path(target)?)))).collect()
}
