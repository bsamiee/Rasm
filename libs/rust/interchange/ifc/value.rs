use indexmap::IndexMap;
use jiff::fmt::temporal::Pieces;
use serde::{Deserialize, Serialize};
use serde_core::Deserializer;
use serde_core::de::value::{BorrowedStrDeserializer, MapAccessDeserializer, MapDeserializer, SeqDeserializer};
use serde_core::de::{IntoDeserializer, Visitor};
use serde_with::DisplayFromStr;
use serde_with::base64::Base64;
use uom::si;

use crate::Path;

// --- [TYPES] ---------------------------------------------------------------------------

macro_rules! quantities {
    ($($kind:ident($quantity:ident, $module:ident::$unit:ident, $name:literal $(, $alias:literal)?)),+ $(,)?) => {
        #[derive(Debug, Clone, Copy, PartialEq, Serialize, strum::EnumDiscriminants)]
        #[serde(into = "f64")]
        #[strum_discriminants(name(QuantityKind), derive(Hash, Serialize, Deserialize))]
        pub enum Quantity {
            $(
                #[strum_discriminants(serde(rename = $name $(, alias = $alias)?))]
                $kind(si::f64::$quantity),
            )+
        }

        impl From<Quantity> for f64 {
            fn from(value: Quantity) -> Self {
                match value {
                    $(Quantity::$kind(quantity) => quantity.get::<si::$module::$unit>(),)+
                }
            }
        }

        pub(crate) fn stored(kind: QuantityKind, value: f64) -> Quantity {
            match kind {
                $(QuantityKind::$kind => Quantity::$kind(si::f64::$quantity::new::<si::$module::$unit>(value)),)+
            }
        }
    };
}

quantities! {
    PlaneAngle(Angle, angle::degree, "Plane angle", "Angle"),
    ThermodynamicTemperature(ThermodynamicTemperature, thermodynamic_temperature::kelvin, "Thermodynamic temperature", "Temperature"),
    ElectricCurrent(ElectricCurrent, electric_current::ampere, "Electric current", "ElectricCurrent"),
    Time(Time, time::second, "Time"),
    Frequency(Frequency, frequency::hertz, "Frequency"),
    Mass(Mass, mass::kilogram, "Mass"),
    Length(Length, length::meter, "Length"),
    LinearVelocity(Velocity, velocity::meter_per_second, "Linear velocity", "Velocity"),
    Force(Force, force::newton, "Force"),
    Pressure(Pressure, pressure::pascal, "Pressure"),
    Area(Area, area::square_meter, "Area"),
    Energy(Energy, energy::joule, "Energy"),
    Power(Power, power::watt, "Power"),
    Volume(Volume, volume::cubic_meter, "Volume"),
}

#[serde_with::serde_as]
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(untagged)]
pub enum Value {
    Boolean(bool),
    Integer(i64),
    Real(f64),
    Quantity(Quantity),
    String(Box<str>),
    DateTime(#[serde_as(as = "Box<DisplayFromStr>")] Box<Pieces<'static>>),
    Array(Vec<Self>),
    Object(Box<IndexMap<Box<str>, Self>>),
    Reference(Path),
    Blob(#[serde_as(as = "Base64")] Box<[u8]>),
}

impl<'de> Deserializer<'de> for &'de Value {
    type Error = serde_json::Error;

    fn deserialize_any<V>(self, visitor: V) -> Result<V::Value, Self::Error>
    where V: Visitor<'de> {
        match self {
            Value::Boolean(value) => visitor.visit_bool(*value),
            Value::Integer(value) => visitor.visit_i64(*value),
            Value::Real(value) => visitor.visit_f64(*value),
            Value::Quantity(quantity) => visitor.visit_f64(f64::from(*quantity)),
            Value::String(text) => visitor.visit_borrowed_str(text),
            Value::DateTime(pieces) => visitor.visit_string(pieces.to_string()),
            Value::Reference(path) => visitor.visit_string(path.to_string()),
            Value::Blob(bytes) => visitor.visit_borrowed_bytes(bytes),
            Value::Array(items) => SeqDeserializer::new(items.iter()).deserialize_any(visitor),
            Value::Object(entries) => object(entries).deserialize_any(visitor),
        }
    }

    fn deserialize_enum<V>(self, _: &'static str, _: &'static [&'static str], visitor: V) -> Result<V::Value, Self::Error>
    where V: Visitor<'de> {
        match self {
            Value::String(text) => visitor.visit_enum(BorrowedStrDeserializer::new(text)),
            Value::Object(entries) if entries.len() == 1 => visitor.visit_enum(MapAccessDeserializer::new(object(entries))),
            Value::Boolean(_) | Value::Integer(_) | Value::Real(_) | Value::Quantity(_) | Value::DateTime(_) | Value::Array(_) | Value::Object(_) | Value::Reference(_) | Value::Blob(_) =>
                self.deserialize_any(visitor),
        }
    }

    serde::forward_to_deserialize_any! {
        bool i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64 char str string
        bytes byte_buf unit unit_struct seq tuple tuple_struct map struct identifier ignored_any
    }

    fn deserialize_newtype_struct<V>(self, _: &'static str, visitor: V) -> Result<V::Value, Self::Error>
    where V: Visitor<'de> {
        visitor.visit_newtype_struct(self)
    }

    fn deserialize_option<V>(self, visitor: V) -> Result<V::Value, Self::Error>
    where V: Visitor<'de> {
        visitor.visit_some(self)
    }
}

impl<'de> IntoDeserializer<'de, serde_json::Error> for &'de Value {
    type Deserializer = Self;

    fn into_deserializer(self) -> Self { self }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn object(entries: &IndexMap<Box<str>, Value>) -> MapDeserializer<'_, impl Iterator<Item = (BorrowedStrDeserializer<'_, serde_json::Error>, &Value)>, serde_json::Error> {
    MapDeserializer::new(entries.iter().map(|(key, value)| (BorrowedStrDeserializer::new(key), value)))
}
