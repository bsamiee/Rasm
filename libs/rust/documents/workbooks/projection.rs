use core::iter::{self, FusedIterator};
use std::collections::{HashMap, HashSet};

use calamine::{CellErrorType, CellLimitExceeded, CellType, Data, DataType, Dimensions, MAX_CELLS, Range};
use chrono::{Datelike as _, NaiveDate, NaiveDateTime, NaiveTime, TimeDelta, Timelike as _};
use formualizer_common::{ExcelError, ExcelErrorKind, LiteralValue};
use itertools::{Either, Itertools as _};
use jiff::civil;

use crate::cells::{Value, excel_error};
use crate::{Content, Field, FieldId, ModelError, RecordId, SheetId, WorkbooksError, Workspace};

// --- [TYPES] ----------------------------------------------------------------------------

#[derive(Debug)]
pub struct Columns<'workspace> {
    workspace: &'workspace Workspace,
    sheet: SheetId,
    fields: Vec<(FieldId, &'workspace Field)>,
}

#[derive(Debug, Clone, Copy)]
pub struct Cell<'record> {
    pub record: RecordId,
    pub field: FieldId,
    pub content: Content<'record>,
}

#[derive(Debug)]
pub struct Import {
    columns: Vec<(u32, FieldId)>,
    positions: HashMap<u32, Vec<usize>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Coverage {
    Overlay(Option<Dimensions>),
    Replace(Dimensions),
}

impl Coverage {
    const fn extent(self) -> Option<Dimensions> {
        match self {
            Self::Overlay(area) => area,
            Self::Replace(area) => Some(area),
        }
    }
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum ProjectionError {
    #[error(transparent)]
    Model(#[from] ModelError),
    #[error(transparent)]
    Workbook(#[from] WorkbooksError),
    #[error(transparent)]
    Range(#[from] CellLimitExceeded),
    #[error("worksheet row {row} arrived after row {previous}")]
    RowOrder { previous: u32, row: u32 },
    #[error("worksheet row {row} supplies column {column} more than once")]
    RepeatedCell { row: u32, column: u32 },
    #[error("cannot import worksheet row {row}, column {column}")]
    Import { row: u32, column: u32, source: Refusal },
    #[error("cannot export record {record}, field {field}")]
    Export { record: RecordId, field: FieldId, source: Refusal },
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum Refusal {
    #[error("a single worksheet cell needs a scalar value")]
    NonScalar,
    #[error("the value is still pending")]
    Pending,
    #[error("the number {0} is not finite")]
    Number(f64),
    #[error("the date or time is outside the range of the target type")]
    Moment,
    #[error("cannot represent the date or time")]
    Civil(#[from] jiff::Error),
    #[error("the duration is outside the range of the target type")]
    Duration,
    #[error("the formula engine cannot represent worksheet error {0}")]
    ErrorCode(String),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<'workspace> Columns<'workspace> {
    pub fn new(workspace: &'workspace Workspace, sheet: SheetId, fields: impl IntoIterator<Item = FieldId>) -> Result<Self, ModelError> {
        let definition = workspace.sheet(sheet)?;
        let fields = fields.into_iter().map(|field| definition.fields.get(&field).map(|definition| (field, definition)).ok_or(ModelError::WrongField { sheet, field })).collect::<Result<_, _>>()?;
        Ok(Self { workspace, sheet, fields })
    }

    pub fn headers(&self) -> impl ExactSizeIterator<Item = &str> { self.fields.iter().map(|&(_, field)| field.name.as_str()) }

    pub fn rows(
        &self,
        records: impl IntoIterator<Item = RecordId>,
        mut render: impl FnMut(Cell<'workspace>) -> Result<Data, ProjectionError>,
    ) -> impl Iterator<Item = Result<Vec<Data>, ProjectionError>> {
        records.into_iter().map(move |record| self.cells(record)?.map(&mut render).collect())
    }

    pub fn range(
        &self,
        records: impl IntoIterator<Item = RecordId, IntoIter: ExactSizeIterator>,
        mut render: impl FnMut(Cell<'workspace>) -> Result<Data, ProjectionError>,
    ) -> Result<Range<Data>, ProjectionError> {
        let Some(right) = self.fields.len().checked_sub(1) else {
            return Ok(Range::empty());
        };
        let records = records.into_iter();
        let bottom = records.len();
        let requested = self.fields.len().saturating_mul(bottom.saturating_add(1));
        let max = MAX_CELLS.min(u32::MAX.saturating_cast());
        (requested <= max).then_some(()).ok_or(CellLimitExceeded { requested, max })?;
        let mut range = Range::new((0, 0), (bottom.saturating_cast(), right.saturating_cast()));
        range[0].iter_mut().zip(self.headers()).for_each(|(cell, header)| *cell = Data::from(header));
        records.enumerate().try_for_each(|(index, record)| {
            range[index + 1].iter_mut().zip(self.cells(record)?).try_for_each(|(target, cell)| {
                *target = render(cell)?;
                Ok::<_, ProjectionError>(())
            })
        })?;
        Ok(range)
    }

    fn cells(&self, record: RecordId) -> Result<impl ExactSizeIterator<Item = Cell<'workspace>>, ModelError> {
        let workspace = self.workspace;
        let row = workspace.record(record)?;
        (row.sheet == self.sheet).then_some(()).ok_or(ModelError::WrongSheet { record, sheet: self.sheet })?;
        Ok(self.fields.iter().map(move |&(field, definition)| {
            let content = workspace.state.content_from((record, row), (field, definition));
            Cell { record, field, content }
        }))
    }
}

impl Cell<'_> {
    pub fn to_data(self) -> Result<Data, ProjectionError> {
        let converted = match self.content {
            Content::Links(_) | Content::Value(LiteralValue::Array(_)) => Err(Refusal::NonScalar),
            Content::Value(LiteralValue::Pending) => Err(Refusal::Pending),
            Content::Value(LiteralValue::Empty) => Ok(Data::Empty),
            Content::Value(LiteralValue::Int(value)) => Ok(Data::Int(*value)),
            Content::Value(LiteralValue::Number(value)) => value.is_finite().then_some(Data::Float(*value)).ok_or(Refusal::Number(*value)),
            Content::Value(LiteralValue::Boolean(value)) => Ok(Data::Bool(*value)),
            Content::Value(LiteralValue::Text(value)) => Ok(Data::String(value.clone())),
            Content::Value(LiteralValue::Date(value)) => date(*value).map(|value| Data::DateTimeIso(value.to_string())),
            Content::Value(LiteralValue::DateTime(value)) =>
                date(value.date()).and_then(|date| time(value.time()).map(|time| date.to_datetime(time))).map(|value| Data::DateTimeIso(value.to_string())),
            Content::Value(LiteralValue::Time(value)) => time(*value).map(|value| Data::DateTimeIso(value.to_string())),
            Content::Value(LiteralValue::Duration(value)) => Ok(Data::DurationIso(value.to_string())),
            Content::Value(LiteralValue::Error(value)) => Ok(Data::Error(match value.kind {
                ExcelErrorKind::Div => CellErrorType::Div0,
                ExcelErrorKind::Na => CellErrorType::NA,
                ExcelErrorKind::Name => CellErrorType::Name,
                ExcelErrorKind::Null => CellErrorType::Null,
                ExcelErrorKind::Num => CellErrorType::Num,
                ExcelErrorKind::Ref => CellErrorType::Ref,
                ExcelErrorKind::Value => CellErrorType::Value,
                ExcelErrorKind::Spill => CellErrorType::Spill,
                ExcelErrorKind::Calc => CellErrorType::Calc,
                kind => CellErrorType::Other(kind.to_string()),
            })),
        };
        converted.map_err(|source| ProjectionError::Export { record: self.record, field: self.field, source })
    }
}

impl Import {
    pub fn new(columns: impl IntoIterator<Item = (u32, FieldId)>) -> Result<Self, ModelError> {
        let columns = columns.into_iter().collect::<Vec<_>>();
        let mut fields = HashSet::with_capacity(columns.len());
        columns.iter().try_for_each(|&(_, field)| fields.insert(field).then_some(()).ok_or(ModelError::DuplicateField(field)))?;
        let positions = columns.iter().enumerate().map(|(index, &(column, _))| (column, index)).into_group_map();
        Ok(Self { columns, positions })
    }

    pub fn range<'range, D>(&'range self, range: &'range Range<D>, coverage: Coverage) -> impl FusedIterator<Item = Result<(u32, Vec<(FieldId, LiteralValue)>), ProjectionError>>
    where D: CellType + DataType {
        let extent = coverage.extent();
        let bounds = match coverage {
            Coverage::Replace(area) => Some((area.start.0, area.end.0)),
            Coverage::Overlay(_) => range.start().zip(range.end()).map(|(start, end)| extent.map_or((start.0, end.0), |area| (start.0.max(area.start.0), end.0.min(area.end.0)))),
        };
        let columns = self.in_extent(extent).collect::<Vec<_>>();
        bounds
            .into_iter()
            .flat_map(|(first, last)| first..=last)
            .filter_map(move |row| {
                let values = columns.iter().filter_map(|&position| {
                    let (column, _) = self.columns[position];
                    let value = range.get_value((row, column));
                    match coverage {
                        Coverage::Overlay(_) => value.filter(|value| !value.is_empty()).map(|value| (position, Some(value))),
                        Coverage::Replace(_) => Some((position, value)),
                    }
                });
                self.projected(row, coverage, values).transpose()
            })
            .fuse()
    }

    pub fn cells<D>(
        &self,
        cells: impl IntoIterator<Item = Result<calamine::Cell<D>, calamine::Error>>,
        coverage: Coverage,
    ) -> impl FusedIterator<Item = Result<(u32, Vec<(FieldId, LiteralValue)>), ProjectionError>>
    where
        D: CellType + DataType,
    {
        let extent = coverage.extent();
        let (mut padding, columns) = match coverage {
            Coverage::Replace(area) => (Some(area.start.0..=area.end.0), self.in_extent(extent).collect::<Vec<_>>()),
            Coverage::Overlay(_) => (None, Vec::new()),
        };
        let mut cells = cells
            .into_iter()
            .filter(move |cell| match (extent, cell) {
                (Some(area), Ok(cell)) => cell.get_position().0 >= area.start.0,
                _ => true,
            })
            .fuse()
            .peekable();
        let mut previous = None;
        let mut selected = Vec::new();
        let mut projected = Vec::new();
        iter::from_fn(move || {
            let declared = match &mut padding {
                Some(rows) => Some(rows.next()?),
                None => None,
            };
            match cells.next_if(Result::is_err).and_then(Result::err) {
                Some(error) => Some(Err(WorkbooksError::from(error).into())),
                None => {
                    let found = cells.peek().and_then(|cell| cell.as_ref().ok()).map(|cell| cell.get_position().0).filter(|&row| extent.is_none_or(|area| row <= area.end.0));
                    let row = declared.or(found)?;
                    Some((|| {
                        let prior = previous.replace(row);
                        found.zip(prior).filter(|&(row, previous)| row <= previous).map_or(Ok(()), |(row, previous)| Err(ProjectionError::RowOrder { previous, row }))?;
                        selected.clear();
                        projected.clear();
                        iter::from_fn(|| cells.next_if(|cell| cell.as_ref().is_ok_and(|cell| cell.get_position().0 == row)).and_then(Result::ok)).for_each(|cell| {
                            let (_, column) = cell.get_position();
                            let positions = self.positions.get(&column).filter(|_| extent.is_none_or(|area| area.contains(row, column)));
                            match positions {
                                Some(positions) => {
                                    let index = selected.len();
                                    projected.extend(positions.iter().map(|&position| (position, index)));
                                    selected.push(cell);
                                }
                                None => (),
                            }
                        });
                        cells.next_if(Result::is_err).and_then(Result::err).map_or(Ok(()), |error| Err(WorkbooksError::from(error)))?;
                        projected.sort_unstable_by_key(|&(position, _)| position);
                        projected
                            .array_windows()
                            .find(|[(first, _), (second, _)]| first == second)
                            .map_or(Ok(()), |&[(position, _), _]| Err(ProjectionError::RepeatedCell { row, column: self.columns[position].0 }))?;
                        let values = projected.iter().map(|&(position, index)| (position, Some(selected[index].get_value())));
                        let values = match coverage {
                            Coverage::Overlay(_) => Either::Left(values),
                            Coverage::Replace(_) => {
                                let mut values = values.peekable();
                                Either::Right(columns.iter().map(move |&position| (position, values.next_if(|&(observed, _)| observed == position).and_then(|(_, value)| value))))
                            }
                        };
                        self.projected(row, coverage, values)
                    })())
                }
            }
        })
        .take_while_inclusive(|result| !matches!(result, Err(ProjectionError::Workbook(WorkbooksError::Read(_)) | ProjectionError::RowOrder { .. })))
        .filter_map(Result::transpose)
        .fuse()
    }

    fn in_extent(&self, extent: Option<Dimensions>) -> impl Iterator<Item = usize> {
        self.columns.iter().enumerate().filter_map(move |(position, &(column, _))| extent.is_none_or(|area| (area.start.1..=area.end.1).contains(&column)).then_some(position))
    }

    fn projected<'cell, D>(&self, row: u32, coverage: Coverage, values: impl Iterator<Item = (usize, Option<&'cell D>)>) -> Result<Option<(u32, Vec<(FieldId, LiteralValue)>)>, ProjectionError>
    where D: DataType + 'cell {
        let fields = values
            .map(|(position, value)| {
                let (column, field) = self.columns[position];
                value.map_or(Ok(LiteralValue::Empty), |value| decode((row, column), value)).map(|value| (field, value))
            })
            .collect::<Result<Vec<_>, _>>()?;
        Ok((!fields.is_empty() || matches!(coverage, Coverage::Replace(_))).then_some((row, fields)))
    }
}

fn decode((row, column): (u32, u32), cell: &impl DataType) -> Result<LiteralValue, ProjectionError> {
    let temporal = cell.get_datetime_iso().and_then(|text| {
        text.parse::<NaiveDate>().map(LiteralValue::Date).or_else(|_| text.parse::<NaiveTime>().map(LiteralValue::Time)).or_else(|_| text.parse::<NaiveDateTime>().map(LiteralValue::DateTime)).ok()
    });
    temporal.map_or_else(
        || {
            let value = match Value::from_cell((row, column), cell)? {
                Value::Empty => Ok(LiteralValue::Empty),
                Value::Integer(value) => Ok(LiteralValue::Int(value)),
                Value::Number(value) => value.is_finite().then_some(LiteralValue::Number(value)).ok_or(Refusal::Number(value)),
                Value::Boolean(value) => Ok(LiteralValue::Boolean(value)),
                Value::Text(value) => Ok(LiteralValue::Text(value.to_owned())),
                Value::Error(value) => {
                    let code = excel_error(value);
                    ExcelErrorKind::try_parse(&code).map(|kind| ExcelError::new(kind).into()).ok_or_else(|| Refusal::ErrorCode(code.into_owned()))
                }
                Value::Date(value) => NaiveDate::from_ymd_opt(i32::from(value.year()), value.month().saturating_cast(), value.day().saturating_cast()).map(LiteralValue::Date).ok_or(Refusal::Moment),
                Value::Time(value) =>
                    NaiveTime::from_hms_nano_opt(value.hour().saturating_cast(), value.minute().saturating_cast(), value.second().saturating_cast(), value.subsec_nanosecond().cast_unsigned())
                        .map(LiteralValue::Time)
                        .ok_or(Refusal::Moment),
                Value::DateTime(value) => NaiveDate::from_ymd_opt(i32::from(value.year()), value.month().saturating_cast(), value.day().saturating_cast())
                    .and_then(|date| {
                        date.and_hms_nano_opt(value.hour().saturating_cast(), value.minute().saturating_cast(), value.second().saturating_cast(), value.subsec_nanosecond().cast_unsigned())
                    })
                    .map(LiteralValue::DateTime)
                    .ok_or(Refusal::Moment),
                Value::Duration(value) => TimeDelta::try_seconds(value.as_secs())
                    .and_then(|seconds| seconds.checked_add(&TimeDelta::nanoseconds(i64::from(value.subsec_nanos()))))
                    .map(LiteralValue::Duration)
                    .ok_or(Refusal::Duration),
            };
            value.map_err(|source| ProjectionError::Import { row, column, source })
        },
        Ok,
    )
}

fn date(value: NaiveDate) -> Result<civil::Date, Refusal> { Ok(civil::Date::new(value.year().saturating_cast(), value.month().saturating_cast(), value.day().saturating_cast())?) }

fn time(value: NaiveTime) -> Result<civil::Time, Refusal> {
    Ok(civil::Time::new(value.hour().saturating_cast(), value.minute().saturating_cast(), value.second().saturating_cast(), value.nanosecond().saturating_cast())?)
}
