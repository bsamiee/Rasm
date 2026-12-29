use core::fmt::Display;
use core::iter;

use serde_content::{Data, Number};
use serde_core::de::value::Error;
use serde_path_to_error::Segment;
use typst::foundations::{Decimal, Dict, Str, Value};

use crate::TypstError;

// --- [TYPES] ---------------------------------------------------------------------------

struct InputError {
    path: Vec<Segment>,
    source: Error,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALUES_AND_FIELDS]

pub(super) fn input(value: serde_content::Value<'_>) -> Result<Dict, TypstError> {
    native(value)
        .and_then(|value| match value {
            Value::Dict(dict) => Ok(dict),
            other => Err(refuse(format_args!("expected a dictionary, found {}", other.ty()))),
        })
        .map_err(|InputError { mut path, source }| {
            path.reverse();
            TypstError::Input { path, source }
        })
}

fn native(input: serde_content::Value<'_>) -> Result<Value, InputError> {
    match input {
        serde_content::Value::Number(Number::U64(value)) => integer(value),
        serde_content::Value::Number(Number::I128(value)) => integer(value),
        serde_content::Value::Number(Number::U128(value)) => integer(value),
        serde_content::Value::Seq(values) | serde_content::Value::Tuple(values) => sequence(values),
        serde_content::Value::Map(entries) => object(entries.into_iter().map(|(key, value)| string_key(key).map(|key| (key, value)))),
        serde_content::Value::Option(Some(value)) => native(*value),
        serde_content::Value::Struct(value) => data(value.data),
        serde_content::Value::Enum(value) => {
            let key = Str::from(value.variant);
            match value.data {
                Data::Unit => Ok(Value::Str(key)),
                payload => at(|| Segment::Enum { variant: key.as_str().to_owned() }, data(payload)).map(|item| Value::Dict(iter::once((key, item)).collect())),
            }
        }
        scalar => serde_content::Deserializer::new(scalar).deserialize().map_err(refuse),
    }
}

fn data(data: Data<'_>) -> Result<Value, InputError> {
    match data {
        Data::Unit => Ok(Value::None),
        Data::NewType { value } => native(value),
        Data::Tuple { values } => sequence(values),
        Data::Struct { fields } => object(fields.into_iter().map(|(key, value)| Ok((key.into(), value)))),
    }
}

fn sequence(values: Vec<serde_content::Value<'_>>) -> Result<Value, InputError> {
    values.into_iter().enumerate().map(|(index, value)| at(|| Segment::Seq { index }, native(value))).collect::<Result<_, _>>().map(Value::Array)
}

fn object<'value>(entries: impl Iterator<Item = Result<(Str, serde_content::Value<'value>), InputError>>) -> Result<Value, InputError> {
    entries
        .map(|entry| {
            let (key, value) = entry?;
            let value = at(|| Segment::Map { key: key.as_str().to_owned() }, native(value))?;
            Ok((key, value))
        })
        .collect::<Result<_, _>>()
        .map(Value::Dict)
}

fn string_key(key: serde_content::Value<'_>) -> Result<Str, InputError> {
    at(
        || Segment::Unknown,
        native(key).and_then(|key| match key {
            Value::Str(key) => Ok(key),
            other => Err(refuse(format_args!("expected a string dictionary key, found {}", other.ty()))),
        }),
    )
}

// --- [NUMBERS]

fn integer(value: impl Copy + Display + TryInto<i64>) -> Result<Value, InputError> {
    match value.try_into() {
        Ok(value) => Ok(Value::Int(value)),
        Err(_) => value.to_string().parse::<Decimal>().map(Value::Decimal).map_err(|error| refuse(format_args!("integer {value} exceeds Typst's exact numeric range ({error})"))),
    }
}

// --- [ERRORS]

fn at<T>(segment: impl FnOnce() -> Segment, result: Result<T, InputError>) -> Result<T, InputError> {
    result.map_err(|mut error| {
        error.path.push(segment());
        error
    })
}

fn refuse(message: impl Display) -> InputError { InputError { path: Vec::new(), source: serde_core::de::Error::custom(message) } }
