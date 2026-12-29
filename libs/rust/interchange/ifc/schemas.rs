use core::cell::{LazyCell, OnceCell};
use core::marker::PhantomData;
use core::ops::RangeInclusive;
use core::{fmt, iter};
use std::borrow::Cow;
use std::rc::Rc;

use indexmap::IndexMap;
use itertools::{Either, Itertools as _};
use jiff::fmt::temporal::Pieces;
use serde::de::{self, DeserializeOwned, DeserializeSeed, Deserializer, IntoDeserializer as _, MapAccess, SeqAccess, Unexpected, Visitor};
use serde::{Deserialize, Serialize};
use serde_json::value::Serializer;
use serde_with::DeserializeAs;
use serde_with::base64::Base64;
use uom::si;

use crate::model::reached;
use crate::value::stored;
use crate::{Composed, Fault, IfcError, Path, QuantityKind, Value};

// --- [VALUES] --------------------------------------------------------------------------

macro_rules! properties {
    ($namespace:literal { $($name:ident($wire:literal, $value:ty)),+ $(,)? }) => {$(
        pub const $name: Property<$value> = Property::new(concat!($namespace, "::", $wire));
    )+};
}

properties! {
    "bsi::ifc::prop" {
        NAME("Name", Box<str>),
        DESCRIPTION("Description", Box<str>),
        USAGE_TYPE("UsageType", Box<str>),
        TYPE_NAME("TypeName", Box<str>),

        IS_EXTERNAL("IsExternal", bool),
        NUMBER_OF_STOREYS("NumberOfStoreys", i64),

        STATION("Station", si::f64::Length),
        REF_ELEVATION("RefElevation", si::f64::Length),
        ELEVATION_OF_REF_HEIGHT("ElevationOfRefHeight", si::f64::Length),
        ELEVATION_OF_TERRAIN("ElevationOfTerrain", si::f64::Length),

        HEIGHT("Height", si::f64::Length),
        WIDTH("Width", si::f64::Length),
        LENGTH("Length", si::f64::Length),
        DEPTH("Depth", si::f64::Length),

        NET_AREA("NetArea", si::f64::Area),
        NET_SIDE_AREA("NetSideArea", si::f64::Area),
        CROSS_SECTION_AREA("CrossSectionArea", si::f64::Area),
        VOLUME("Volume", si::f64::Volume),
        NET_VOLUME("NetVolume", si::f64::Volume),
    }
}

properties! {
    "bsi::ifc-mat::prop" {
        STRENGTH_CLASS("StrengthClass", Box<str>),
        MOISTURE_CONTENT("MoistureContent", f64),
        MASS_DENSITY("MassDensity", f64),
        GLOBAL_WARMING_POTENTIAL("GWP", IndexMap<Box<str>, f64>),
    }
}

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ATTRIBUTES]

pub trait Attribute: DeserializeOwned {
    const ID: &'static str;

    fn read(node: &Composed) -> Result<Option<Self>, IfcError> { record(node, Self::ID) }

    fn encode(&self, node: &Path) -> Result<(Box<str>, Option<Value>), IfcError>
    where Self: Serialize {
        encoded_value(node, Self::ID, self)
    }
}

macro_rules! id {
    attr($id:expr) ($(#[$meta:meta])* $vis:vis $kind:ident $name:ident $($rest:tt)*) => {
        $(#[$meta])* $vis $kind $name $($rest)*

        impl $crate::schemas::Attribute for $name {
            const ID: &'static str = $id;
        }
    };
}

#[derive(Debug)]
pub struct Property<T> {
    pub mut(self) id: &'static str,
    value: PhantomData<fn() -> T>,
}

impl<T> Property<T> {
    #[must_use]
    pub const fn new(id: &'static str) -> Self { Self { id, value: PhantomData } }

    pub fn read<'node>(&self, node: &'node Composed) -> Result<Option<T>, IfcError>
    where T: Deserialize<'node> {
        record(node, self.id)
    }

    pub fn encode(&self, node: &Path, value: &T) -> Result<(Box<str>, Option<Value>), IfcError>
    where T: Serialize {
        encoded_value(node, self.id, value)
    }
}

#[derive(Debug, Deserialize)]
pub(crate) struct Target {
    #[serde(rename = "ref")]
    pub(crate) reference: Path,
}

// --- [SCHEMAS]

#[serde_with::skip_serializing_none]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Schema {
    pub uri: Option<Box<str>>,
    pub value: ValueDescription,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ValueDescription {
    #[serde(flatten)]
    pub data_type: DataType,
    #[serde(default, skip_serializing_if = "core::ops::Not::not")]
    pub optional: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub inherits: Vec<Box<str>>,
}

#[serde_with::skip_serializing_none]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, derive_more::Display)]
#[serde(tag = "dataType", rename_all_fields = "camelCase")]
pub enum DataType {
    #[display("a real number")]
    Real { quantity_kind: Option<QuantityKind> },
    #[display("a boolean")]
    Boolean,
    #[display("an integer")]
    Integer,
    #[display("a string")]
    String,
    #[display("an ISO 8601 date")]
    DateTime,
    #[display("one of {}", restrictions.options.iter().format(", "))]
    Enum {
        #[serde(rename = "enumRestrictions")]
        restrictions: EnumRestrictions,
    },
    #[display("an array of {} to {} items", restrictions.min.unwrap_or_default(), restrictions.max.map_or(Either::Left("any"), Either::Right))]
    Array {
        #[serde(rename = "arrayRestrictions")]
        restrictions: Box<ArrayRestrictions>,
    },
    #[display("an object")]
    Object {
        #[serde(rename = "objectRestrictions")]
        restrictions: Option<ObjectRestrictions>,
    },
    #[display("a node path")]
    Reference,
    #[display("base64 text")]
    Blob,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EnumRestrictions {
    pub options: Vec<Box<str>>,
}

#[serde_with::skip_serializing_none]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ArrayRestrictions {
    pub min: Option<usize>,
    pub max: Option<usize>,
    pub value: ValueDescription,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ObjectRestrictions {
    pub values: IndexMap<Box<str>, ValueDescription>,
}

// --- [DECODING]

pub(crate) struct Decoder<'schema> {
    scope: Rc<IndexMap<&'schema str, &'schema Schema>>,
    seeds: Box<[OnceCell<Descriptions<'schema>>]>,
}

impl<'schema> Decoder<'schema> {
    pub(crate) fn new(described: impl IntoIterator<Item = (&'schema str, &'schema Schema)>) -> Self {
        let scope = Rc::new(described.into_iter().collect::<IndexMap<_, _>>());
        let seeds = iter::repeat_with(OnceCell::new).take(scope.len()).collect();
        Self { scope, seeds }
    }

    pub(crate) fn decode<'de>(&self, node: &Path, id: &str, value: impl Deserializer<'de, Error = serde_json::Error>) -> Result<Value, IfcError> {
        let (index, _, schema) = self.scope.get_full(id).ok_or_else(|| IfcError::Attribute { node: node.clone(), attribute: id.into(), reason: Fault::Undeclared })?;
        let seed = self.seeds[index].get_or_init(|| Descriptions::new(vec![&schema.value], &self.scope));
        seed.decode(node, id, value)
    }
}

enum Structure<'schema> {
    Untyped,
    Scalar,
    Array { element: Box<Descriptions<'schema>>, lengths: RangeInclusive<usize> },
    Object(IndexMap<&'schema str, (Descriptions<'schema>, bool)>),
}

struct Descriptions<'schema> {
    described: Vec<&'schema ValueDescription>,
    undefined: Option<&'schema str>,
    scope: Rc<IndexMap<&'schema str, &'schema Schema>>,
    structure: OnceCell<Structure<'schema>> = OnceCell::new(),
}

impl<'schema> Descriptions<'schema> {
    fn new(mut described: Vec<&'schema ValueDescription>, scope: &Rc<IndexMap<&'schema str, &'schema Schema>>) -> Self {
        let parents = |description: &'schema ValueDescription| description.inherits.iter().map(|id| (&**id, scope.get(&**id).map(|schema| &schema.value)));
        let direct = described.iter().copied().flat_map(parents).collect::<Vec<_>>();
        let undefined = reached(direct, |(id, _)| id, |(_, description)| description.into_iter().flat_map(parents)).find_map(|(id, description)| match description {
            Some(parent) => {
                described.push(parent);
                None
            }
            None => Some(id),
        });
        Self { described, undefined, scope: scope.clone(), .. }
    }

    fn structure(&self) -> &Structure<'schema> {
        let array = |arrays: Vec<&'schema ArrayRestrictions>| {
            let (min, max) = arrays.iter().fold((0, usize::MAX), |(min, max), range| (min.max(range.min.unwrap_or_default()), max.min(range.max.unwrap_or(usize::MAX))));
            Structure::Array { element: Box::new(Self::new(arrays.into_iter().map(|range| &range.value).collect(), &self.scope)), lengths: min..=max }
        };
        let object = |objects: Vec<Option<&'schema ObjectRestrictions>>| {
            let mut fields = IndexMap::<&str, Vec<_>>::new();
            objects.into_iter().flatten().flat_map(|object| &object.values).for_each(|(key, description)| fields.entry(key).or_default().push(description));
            Structure::Object(
                fields
                    .into_iter()
                    .map(|(key, field)| {
                        let required = field.iter().any(|description| !description.optional);
                        (key, (Self::new(field, &self.scope), required))
                    })
                    .collect(),
            )
        };
        let restrictions = |description: &&'schema ValueDescription| match &description.data_type {
            DataType::Array { restrictions } => Some(Either::Left(restrictions.as_ref())),
            DataType::Object { restrictions } => Some(Either::Right(restrictions.as_ref())),
            DataType::Real { .. } | DataType::Boolean | DataType::Integer | DataType::String | DataType::DateTime | DataType::Enum { .. } | DataType::Reference | DataType::Blob => None,
        };
        self.structure.get_or_init(|| {
            let types = || self.described.iter().map(restrictions);
            match self.described.first().map(restrictions) {
                None => Structure::Untyped,
                Some(Some(Either::Left(_))) => types().map(|kind| kind.and_then(Either::left)).collect::<Option<Vec<_>>>().map_or(Structure::Scalar, array),
                Some(Some(Either::Right(_))) => types().map(|kind| kind.and_then(Either::right)).collect::<Option<Vec<_>>>().map_or(Structure::Scalar, object),
                Some(None) => Structure::Scalar,
            }
        })
    }

    fn decode<'de>(&self, node: &Path, id: &str, json: impl Deserializer<'de, Error = serde_json::Error>) -> Result<Value, IfcError> {
        let mut track = serde_path_to_error::Track::new();
        self.deserialize(serde_path_to_error::Deserializer::new(json, &mut track)).map_err(|source| IfcError::Invalid {
            node: node.clone(),
            attribute: id.into(),
            source: serde_path_to_error::Error::new(track.path(), source),
        })
    }

    fn text<E>(&self, text: Cow<'_, str>) -> Result<Value, E>
    where E: de::Error {
        let visited = Unexpected::Str(&text);
        let parsed = self.described.iter().try_fold(None, |kept, description| {
            let next = match &description.data_type {
                DataType::String => Ok(None),
                DataType::Enum { restrictions } => restrictions.options.iter().any(|option| **option == *text).then_some(None).ok_or_else(|| E::invalid_value(visited, &self)),
                DataType::DateTime if matches!(kept, Some(Value::DateTime(_))) => Ok(None),
                DataType::DateTime => Pieces::parse(&*text).map(|pieces| Some(Value::DateTime(Box::new(pieces.into_owned())))).map_err(E::custom),
                DataType::Reference if matches!(kept, Some(Value::Reference(_))) => Ok(None),
                DataType::Reference => text.parse().map(|path| Some(Value::Reference(path))).map_err(E::custom),
                DataType::Blob if matches!(kept, Some(Value::Blob(_))) => Ok(None),
                DataType::Blob => <Base64 as DeserializeAs<'_, Box<[u8]>>>::deserialize_as(text.as_ref().into_deserializer()).map(|bytes| Some(Value::Blob(bytes))),
                DataType::Real { .. } | DataType::Boolean | DataType::Integer | DataType::Array { .. } | DataType::Object { .. } => Err(E::invalid_type(visited, &self)),
            }?;
            match (kept, next) {
                (kept, None) => Ok(kept),
                (None, next) => Ok(next),
                _ => Err(E::invalid_value(visited, &self)),
            }
        })?;
        Ok(parsed.unwrap_or_else(|| Value::String(text.into_owned().into_boxed_str())))
    }

    fn number<E>(&self, visited: Unexpected<'_>, value: f64) -> Result<Value, E>
    where E: de::Error {
        let (integer, quantity) = self.described.iter().try_fold((self.described.is_empty(), None), |(integer, quantity), description| match (&description.data_type, visited) {
            (DataType::Integer, Unexpected::Signed(_)) => Ok((true, quantity)),
            (DataType::Integer, Unexpected::Unsigned(_)) => Err(E::invalid_value(visited, &self)),
            (DataType::Real { quantity_kind: Some(kind) }, _) if quantity.is_some_and(|held| held != *kind) => Err(E::invalid_value(visited, &self)),
            (DataType::Real { quantity_kind }, _) => Ok((integer, quantity.or(*quantity_kind))),
            (
                DataType::Integer
                | DataType::Boolean
                | DataType::String
                | DataType::DateTime
                | DataType::Enum { .. }
                | DataType::Array { .. }
                | DataType::Object { .. }
                | DataType::Reference
                | DataType::Blob,
                _,
            ) => Err(E::invalid_type(visited, &self)),
        })?;
        Ok(match (quantity, integer, visited) {
            (Some(kind), ..) => Value::Quantity(stored(kind, value)),
            (None, true, Unexpected::Signed(raw)) => Value::Integer(raw),
            (None, ..) => Value::Real(value),
        })
    }
}

impl<'de> DeserializeSeed<'de> for &Descriptions<'_> {
    type Value = Value;

    fn deserialize<D>(self, deserializer: D) -> Result<Value, D::Error>
    where D: Deserializer<'de> {
        match self.undefined {
            Some(id) => Err(de::Error::custom(format_args!("inherits {id}, which no schema defines"))),
            None => deserializer.deserialize_any(self),
        }
    }
}

impl<'de> Visitor<'de> for &Descriptions<'_> {
    type Value = Value;

    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.described.as_slice() {
            [] => formatter.write_str("an IFCX value"),
            described => write!(formatter, "{}", described.iter().map(|description| &description.data_type).format(" and ")),
        }
    }

    fn visit_bool<E>(self, v: bool) -> Result<Value, E>
    where E: de::Error {
        self.described.iter().all(|description| matches!(description.data_type, DataType::Boolean)).then_some(Value::Boolean(v)).ok_or_else(|| E::invalid_type(Unexpected::Bool(v), &self))
    }

    fn visit_i64<E>(self, v: i64) -> Result<Value, E>
    where E: de::Error {
        self.number(Unexpected::Signed(v), v as f64)
    }

    fn visit_u64<E>(self, v: u64) -> Result<Value, E>
    where E: de::Error {
        v.checked_cast_signed().map_or_else(|| self.number(Unexpected::Unsigned(v), v as f64), |value| self.visit_i64(value))
    }

    fn visit_f64<E>(self, v: f64) -> Result<Value, E>
    where E: de::Error {
        self.number(Unexpected::Float(v), v)
    }

    fn visit_str<E>(self, v: &str) -> Result<Value, E>
    where E: de::Error {
        self.text(Cow::Borrowed(v))
    }

    fn visit_string<E>(self, v: String) -> Result<Value, E>
    where E: de::Error {
        self.text(Cow::Owned(v))
    }

    fn visit_seq<A>(self, mut seq: A) -> Result<Value, A::Error>
    where A: SeqAccess<'de> {
        let (element, lengths) = match self.structure() {
            Structure::Untyped => Ok((self, None)),
            Structure::Array { element, lengths } => Ok((&**element, Some(lengths))),
            Structure::Scalar | Structure::Object(_) => Err(de::Error::invalid_type(Unexpected::Seq, &self)),
        }?;
        let mut values = Vec::with_capacity(seq.size_hint().unwrap_or_default());
        iter::from_fn(|| seq.next_element_seed(element).transpose()).try_for_each(|value| value.map(|value| values.push(value)))?;
        lengths.is_none_or(|lengths| lengths.contains(&values.len())).ok_or_else(|| de::Error::invalid_length(values.len(), &self)).map(|()| Value::Array(values))
    }

    fn visit_map<A>(self, mut map: A) -> Result<Value, A::Error>
    where A: MapAccess<'de> {
        let fields = match self.structure() {
            Structure::Untyped => Ok(None),
            Structure::Object(fields) => Ok(Some(fields)),
            Structure::Scalar | Structure::Array { .. } => Err(de::Error::invalid_type(Unexpected::Map, &self)),
        }?;
        let untyped = LazyCell::new(|| Descriptions::new(Vec::new(), &self.scope));
        let seed = |key: &str| fields.map_or(self, |fields| fields.get(key).map_or_else(|| &*untyped, |(field, _)| field));
        let mut decoded = IndexMap::with_capacity(map.size_hint().unwrap_or_default());
        iter::from_fn(|| {
            let key = map.next_key::<Box<str>>().transpose()?;
            Some(key.and_then(|key| map.next_value_seed(seed(&key)).map(|value| (key, value))))
        })
        .try_for_each(|entry| entry.map(|(key, value)| drop(decoded.insert(key, value))))?;
        let missing = fields.into_iter().flatten().filter_map(|(&key, (_, required))| (*required && !decoded.contains_key(key)).then_some(key)).collect::<Vec<_>>();
        missing.is_empty().ok_or_else(|| de::Error::custom(format_args!("missing `{}`", missing.iter().format("`, `")))).map(|()| Value::Object(Box::new(decoded)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn record<'node, T>(node: &'node Composed, id: &str) -> Result<Option<T>, IfcError>
where T: Deserialize<'node> {
    node.attributes.get(id).map(|value| decode(node, id, value)).transpose()
}

pub(crate) fn decode<'value, T>(node: &Composed, id: &str, value: &'value Value) -> Result<T, IfcError>
where T: Deserialize<'value> {
    serde_path_to_error::deserialize(value).map_err(|source| IfcError::Invalid { node: node.path.clone(), attribute: id.into(), source })
}

fn encoded_value<T>(node: &Path, id: &str, value: &T) -> Result<(Box<str>, Option<Value>), IfcError>
where T: Serialize {
    let json = serde_path_to_error::serialize(value, Serializer).map_err(|source| IfcError::Invalid { node: node.clone(), attribute: id.into(), source })?;
    Descriptions::new(Vec::new(), &Rc::new(IndexMap::new())).decode(node, id, json).map(|decoded| (id.into(), Some(decoded)))
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use id;
