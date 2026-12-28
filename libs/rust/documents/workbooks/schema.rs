use formualizer_common::{DateSystem, ExcelError, ExcelErrorKind, LiteralValue, days_fraction_to_duration, fraction_to_time, try_serial_to_date_for, try_serial_to_datetime_subsec_for};
use indexmap::IndexMap;
use itertools::Itertools as _;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::formulas::{Formula, FormulaError};
use crate::views::{Filter, Sort};

// --- [IDENTITY] ------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize, derive_more::Display)]
#[repr(transparent)]
pub struct WorkbookId(pub Uuid);

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize, derive_more::Display)]
#[repr(transparent)]
pub struct SheetId(pub Uuid);

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize, derive_more::Display)]
#[repr(transparent)]
pub struct FieldId(pub Uuid);

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize, derive_more::Display)]
#[repr(transparent)]
pub struct RecordId(pub Uuid);

// --- [DEFINITIONS] ---------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Workbook {
    pub name: String,
    pub sheets: IndexMap<SheetId, Sheet>,
}

impl Workbook {
    pub fn new(name: impl Into<String>, sheets: impl Into<IndexMap<SheetId, Sheet>>) -> Self { Self { name: name.into(), sheets: sheets.into() } }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Sheet {
    pub name: String,
    pub fields: IndexMap<FieldId, Field>,
    pub primary: Option<FieldId>,
}

impl Sheet {
    pub fn new(name: impl Into<String>, fields: impl Into<IndexMap<FieldId, Field>>) -> Self { Self { name: name.into(), fields: fields.into(), primary: None } }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Field {
    pub name: String,
    pub kind: FieldKind,
    pub required: bool,
    pub unique: bool,
    pub default: Option<LiteralValue>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<Box<FieldKind>>,
}

impl Field {
    pub fn new(name: impl Into<String>, kind: FieldKind) -> Self { Self { name: name.into(), kind, required: false, unique: false, default: None, result: None } }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum FieldKind {
    Text,
    Number,
    Integer,
    Boolean,
    Date,
    DateTime,
    Time,
    Duration,
    Select(IndexMap<String, String>),
    MultiSelect(IndexMap<String, String>),
    Link { sheet: SheetId, many: bool },
    Lookup { relation: Relation, field: FieldId },
    Count(Relation),
    Rollup { relation: Relation, formula: Formula },
    Formula(Formula),
}

impl FieldKind {
    #[must_use]
    pub const fn choices(&self) -> Option<&IndexMap<String, String>> {
        match self {
            Self::Select(choices) | Self::MultiSelect(choices) => Some(choices),
            _ => None,
        }
    }

    #[must_use]
    pub const fn computed(&self) -> bool { matches!(self, Self::Lookup { .. } | Self::Count(_) | Self::Rollup { .. } | Self::Formula(_)) }

    pub(super) const fn relation(&self) -> Option<&Relation> {
        match self {
            Self::Lookup { relation, .. } | Self::Count(relation) | Self::Rollup { relation, .. } => Some(relation),
            _ => None,
        }
    }

    pub(super) fn normalized(&self, value: LiteralValue) -> Option<LiteralValue> {
        match (self, value) {
            (_, LiteralValue::Empty) => Some(LiteralValue::Empty),
            (Self::Integer, value @ LiteralValue::Int(_))
            | (Self::Text, value @ LiteralValue::Text(_))
            | (Self::Boolean, value @ LiteralValue::Boolean(_))
            | (Self::Date, value @ LiteralValue::Date(_))
            | (Self::DateTime, value @ LiteralValue::DateTime(_))
            | (Self::Time, value @ LiteralValue::Time(_))
            | (Self::Duration, value @ LiteralValue::Duration(_)) => Some(value),
            (Self::Integer, LiteralValue::Number(number)) if number.fract() == 0.0 => number.to_int_checked().map(LiteralValue::Int),
            (Self::Number, LiteralValue::Int(integer)) => exact_number(integer).map(LiteralValue::Number),
            (Self::Number, LiteralValue::Number(number)) if number.is_finite() => Some(LiteralValue::Number(number)),
            (Self::Date, LiteralValue::DateTime(moment)) if moment.time() == chrono::NaiveTime::MIN => Some(LiteralValue::Date(moment.date())),
            (Self::Time, LiteralValue::Duration(elapsed)) if (chrono::TimeDelta::zero()..chrono::TimeDelta::days(1)).contains(&elapsed) => Some(LiteralValue::Time(chrono::NaiveTime::MIN + elapsed)),
            (Self::Select(options), LiteralValue::Text(text)) if options.contains_key(&text) => Some(LiteralValue::Text(text)),
            (Self::MultiSelect(options), LiteralValue::Array(rows)) => {
                let choice = |row: &Vec<LiteralValue>| matches!(row.as_slice(), [LiteralValue::Text(text)] if options.contains_key(text));
                (rows.iter().all(choice) && rows.iter().all_unique()).then_some(LiteralValue::Array(rows))
            }
            _ => None,
        }
    }

    pub(super) fn result(&self, value: LiteralValue, system: DateSystem) -> LiteralValue {
        let number = match value {
            LiteralValue::Error(_) | LiteralValue::Empty => return value,
            LiteralValue::Number(number) => Some(number),
            LiteralValue::Int(number) => exact_number(number),
            _ => None,
        };
        match (self, number) {
            (Self::Date, Some(days)) if days.fract() == 0.0 => try_serial_to_date_for(system, days).map_or_else(LiteralValue::Error, LiteralValue::Date),
            (Self::DateTime, Some(days)) => try_serial_to_datetime_subsec_for(system, days).map_or_else(LiteralValue::Error, LiteralValue::DateTime),
            (Self::Time, Some(days)) => fraction_to_time(days).map_or_else(|| LiteralValue::Error(ExcelError::new(ExcelErrorKind::Num)), LiteralValue::Time),
            (Self::Duration, Some(days)) => days_fraction_to_duration(days).map_or_else(|| LiteralValue::Error(ExcelError::new(ExcelErrorKind::Num)), LiteralValue::Duration),
            _ => self.normalized(value).unwrap_or_else(|| LiteralValue::Error(ExcelError::new(ExcelErrorKind::Value))),
        }
    }
}

pub(super) fn exact_number(value: i64) -> Option<f64> {
    let number = value as f64;
    (number.to_int_checked::<i64>() == Some(value)).then_some(number)
}

// --- [RELATIONSHIPS] -------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum Link {
    Forward(FieldId),
    Reverse(FieldId),
    Match { from: FieldId, to: FieldId },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Relation {
    pub via: Vec<Link>,
    pub filter: Filter,
    #[serde(default)]
    pub sort: Vec<Sort>,
}

impl From<Link> for Relation {
    fn from(value: Link) -> Self { Self { via: vec![value], filter: Filter::default(), sort: Vec::new() } }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum ModelError {
    #[error("duplicate workbook {0}")]
    DuplicateWorkbook(WorkbookId),
    #[error("duplicate sheet {0}")]
    DuplicateSheet(SheetId),
    #[error("duplicate field {0}")]
    DuplicateField(FieldId),
    #[error("duplicate record {0}")]
    DuplicateRecord(RecordId),
    #[error("sheet {0} does not exist")]
    MissingSheet(SheetId),
    #[error("field {0} does not exist")]
    MissingField(FieldId),
    #[error("record {0} does not exist")]
    MissingRecord(RecordId),
    #[error("source {0} does not exist")]
    MissingSource(Uuid),
    #[error("field {field} does not belong to sheet {sheet}")]
    WrongField { sheet: SheetId, field: FieldId },
    #[error("filter needs an origin record for field {0}")]
    Origin(FieldId),
    #[error("record {record} does not belong to sheet {sheet}")]
    WrongSheet { record: RecordId, sheet: SheetId },
    #[error("the options or default of field {0} are incompatible with its type")]
    Definition(FieldId),
    #[error("field {0} requires a record link")]
    ExpectedLink(FieldId),
    #[error("link field {0} must be traversed or projected")]
    Link(FieldId),
    #[error("field {0} is calculated")]
    Computed(FieldId),
    #[error("invalid value in field {field} of record {record}")]
    Invalid { record: RecordId, field: FieldId },
    #[error("field {field} of record {record} is required")]
    Required { record: RecordId, field: FieldId },
    #[error("field {field} of record {record} accepts one linked record")]
    Cardinality { record: RecordId, field: FieldId },
    #[error("record {record} repeats a link in field {field}")]
    RepeatedLink { record: RecordId, field: FieldId },
    #[error("field {field} must be unique across records {first} and {second}")]
    Conflict { field: FieldId, first: RecordId, second: RecordId },
    #[error("field {0} is not a unique key")]
    NotUnique(FieldId),
    #[error("row {row} has no valid key in field {field}")]
    Key { field: FieldId, row: usize },
    #[error("rows {first} and {row} have the same key in field {field}")]
    DuplicateKey { field: FieldId, first: usize, row: usize },
    #[error("cannot match fields {from} and {to} with incompatible keys")]
    Keys { from: FieldId, to: FieldId },
    #[error("field {field} has an invalid formula")]
    Formula { field: FieldId, source: Box<FormulaError> },
    #[error("circular field dependencies {0:?}")]
    Cycle(Vec<FieldId>),
    #[error("row position {index} is outside sheet {sheet}")]
    Position { sheet: SheetId, index: usize },
}
