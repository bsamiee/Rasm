#![feature(default_field_values, deref_patterns)]

use indexmap::IndexMap;
use nonempty_collections::{NEVec, nev};
use rasm_drawing::{PositiveLength, PositiveLengthError};
use rasm_ifc::{DataType, Header, IfcError, IfcxVersion, Layer, Name, Node, ObjectRestrictions, Path, Schema, ValueDescription};
use uom::si::f64::Length;
use uom::si::length::meter;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    EndStation,
    MidStation,
    NonZero,
    ClothoidEnd,
    TransitionStation,
    CantStation,
    CubicEnd,
    AlignmentPolyline,
    AlignmentEndpoints,
    Station25,
    ClampedStart,
    ClampedEnd,
    AttributeOpinions,
    CrossHeadCycleRefusal,
    ChainRoot,
    IndependentlyComposedChainRoot,
    TriangleMesh,
    Curve,
    Mesh,
    SinglePointsInstance,
    ShapePoints,
    SinglePcdInstance,
    PcdPoints,
    ColoredPcdPoints,
    SinglePcdRecord,
    SingleChildInstance,
    InheritedColorWithChildOpacity,
    ScopedChildInstance,
    InheritedMaterial,
    PbrMaterial,
    CyclicImportRefusal,
    Quantity,
    ValueQuantity,
    Gwp,
    Epsg4326,
    Geographic,
    Height,
    EpsgProjectionCode,
    ProjectedCoordinates,
    EpsgVerticalCode,
    VerticalCoordinate,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Ifc(#[from] IfcError),
    #[error("multiple IFC errors: {0:?}")]
    IfcMany(NEVec<IfcError>),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Url(#[from] url::ParseError),
    #[error(transparent)]
    Length(#[from] PositiveLengthError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

impl From<NEVec<IfcError>> for Failure {
    fn from(value: NEVec<IfcError>) -> Self { Self::IfcMany(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn header(id: &str) -> Header { Header { id: id.into(), ifcx_version: IfcxVersion::Alpha, data_version: "1.0".into(), author: "tester".into(), timestamp: "2026-03-15T00:00:00Z".into() } }

fn path(raw: &str) -> Result<Path, Failure> { Ok(raw.parse()?) }

fn name(raw: &str) -> Result<Name, Failure> { Ok(Name::try_new(raw.into())?) }

fn meters(value: f64) -> Result<PositiveLength, Failure> { Ok(PositiveLength::try_new(Length::new::<meter>(value))?) }

fn schema(data_type: DataType) -> Schema { Schema { uri: None, value: ValueDescription { data_type, optional: false, inherits: Vec::new() } } }

fn obj_schema(fields: Vec<(&str, ValueDescription)>) -> Schema {
    schema(DataType::Object { restrictions: Some(ObjectRestrictions { values: fields.into_iter().map(|(key, value)| (key.into(), value)).collect() }) })
}

fn vd(optional: bool, data_type: DataType) -> ValueDescription { ValueDescription { data_type, optional, inherits: Vec::new() } }

fn layer(id: &str, schemas: IndexMap<Box<str>, Schema>, data: Vec<Node>) -> Layer { Layer { header: header(id), imports: Vec::new(), schemas, data } }

fn composed(input_layer: Layer) -> Result<rasm_ifc::Model, Failure> { Ok(rasm_ifc::composition::compose(nev![input_layer])?) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod alignment;
mod composition;
mod edits;
mod geometry;
mod imports;
mod schemas;
mod spatial;
mod viewpoints;
