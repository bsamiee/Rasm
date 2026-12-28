use calamine::{CellErrorType, CellType, DataType, Range};
use chrono::{NaiveDate, TimeDelta};
use jiff::{SignedDuration, civil};
use spreadsheet_ods::text::{TextP, TextS, TextTab};
use spreadsheet_ods::{CellRange, Sheet};

use crate::WorkbooksError;
use crate::cells::{Value, values};
use crate::schema::exact_number;

// --- [ERRORS] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum Refusal {
    #[error("the block extends past the addressable sheet")]
    Extent,
    #[error("integer {0} cannot be represented exactly")]
    Integer(i64),
    #[error("number {0} is not finite")]
    Number(f64),
    #[error("date and time {0} cannot be represented")]
    DateTime(civil::DateTime),
    #[error("duration {0} cannot be encoded exactly by the OpenDocument writer")]
    Duration(SignedDuration),
    #[error("the OpenDocument writer cannot encode the cell error {0}")]
    CellError(CellErrorType),
    #[error("text contains characters the OpenDocument writer cannot preserve")]
    Text,
    #[error("cell belongs to a merged, repeated or array range anchored at row {}, column {}", anchor.0, anchor.1)]
    Linked { anchor: (u32, u32) },
}

// --- [OPERATIONS] -----------------------------------------------------------------------

pub fn block<D>(sheet: &mut Sheet, origin: (u32, u32), block: &Range<D>) -> Result<Option<CellRange>, WorkbooksError>
where D: CellType + DataType {
    block
        .start()
        .zip(block.end())
        .map(|((first_row, first_col), (last_row, last_col))| {
            let (top, left) = origin;
            let end = (u64::from(top) + u64::from(last_row - first_row), u64::from(left) + u64::from(last_col - first_col));
            let (bottom, right) = u32::try_from(end.0).and_then(|row| u32::try_from(end.1).map(|col| (row, col))).map_err(|source| WorkbooksError::Coordinate { cell: end, source })?;
            (bottom < u32::MAX && right < u32::MAX).then_some(()).ok_or(WorkbooksError::OpenDocument { cell: (bottom, right), source: Refusal::Extent })?;
            let changes = values(block, origin)
                .map(|placed| {
                    let (cell, value) = placed?;
                    encode(value).map(|value| (cell, value)).map_err(|source| WorkbooksError::OpenDocument { cell, source })
                })
                .collect::<Result<Vec<_>, _>>()?;
            let conflict = linked(sheet, &changes);
            conflict.map_or(Ok(()), |(cell, anchor)| Err(WorkbooksError::OpenDocument { cell, source: Refusal::Linked { anchor } }))?;
            changes.into_iter().for_each(|((row, col), value)| {
                sheet.clear_formula(row, col);
                sheet.set_value(row, col, value);
            });
            Ok(CellRange::local(top, left, bottom, right))
        })
        .transpose()
}

fn linked(sheet: &Sheet, changes: &[((u32, u32), spreadsheet_ods::Value)]) -> Option<((u32, u32), (u32, u32))> {
    let &((bottom, _), _) = changes.last()?;
    let intersects = |((row, col), (height, width), excluded)| {
        changes[changes.partition_point(|&((at, _), _)| at < row)..]
            .iter()
            .take_while(|&&((at, _), _)| at - row < height)
            .find_map(|&(at @ (_, column), _)| (column >= col && column - col < width && Some(at) != excluded).then_some(at))
    };
    let shared_cells = sheet.range(..=(bottom, u32::MAX)).find_map(|(anchor @ (row, _), cell)| {
        let repeat = sheet.row_repeat(row);
        [
            (repeat > 1).then_some(((row, 0), (repeat, u32::MAX), None)),
            (cell.repeat() > 1).then_some((anchor, (1, cell.repeat()), None)),
            (cell.row_span() > 1 || cell.col_span() > 1).then_some((anchor, (cell.row_span(), cell.col_span()), Some(anchor))),
            (cell.matrix_row_span() > 1 || cell.matrix_col_span() > 1).then_some((anchor, (cell.matrix_row_span(), cell.matrix_col_span()), None)),
        ]
        .into_iter()
        .flatten()
        .find_map(intersects)
        .map(|at| (at, anchor))
    });
    shared_cells.or_else(|| changes.iter().find_map(|&(cell @ (row, _), _)| (sheet.row_repeat(row) > 1).then_some((cell, cell))))
}

fn encode(value: Value<'_>) -> Result<spreadsheet_ods::Value, Refusal> {
    match value {
        Value::Integer(value) => exact_number(value).map(spreadsheet_ods::Value::Number).ok_or(Refusal::Integer(value)),
        Value::Number(value) => value.is_finite().then_some(spreadsheet_ods::Value::Number(value)).ok_or(Refusal::Number(value)),
        Value::Text(value) => text(value),
        Value::Boolean(value) => Ok(value.into()),
        Value::Date(value) => encode(Value::DateTime(value.at(0, 0, 0, 0))),
        Value::Time(value) => encode(Value::Duration(value.duration_since(civil::Time::MIN))),
        Value::DateTime(value) => NaiveDate::from_ymd_opt(i32::from(value.year()), u32::from(value.month().cast_unsigned()), u32::from(value.day().cast_unsigned()))
            .and_then(|date| {
                date.and_hms_nano_opt(value.hour().cast_unsigned().into(), value.minute().cast_unsigned().into(), value.second().cast_unsigned().into(), value.subsec_nanosecond().cast_unsigned())
            })
            .map(spreadsheet_ods::Value::DateTime)
            .ok_or(Refusal::DateTime(value)),
        Value::Duration(value) => i64::try_from(value.as_millis())
            .ok()
            .filter(|&millis| millis >= 0 && value == SignedDuration::from_millis(millis) && matches!(millis % 1_000, 0 | 100..=999))
            .and_then(TimeDelta::try_milliseconds)
            .map(spreadsheet_ods::Value::TimeDuration)
            .ok_or(Refusal::Duration(value)),
        Value::Error(value) => Err(Refusal::CellError(value.clone())),
        Value::Empty => Ok(spreadsheet_ods::Value::Empty),
    }
}

fn text(value: &str) -> Result<spreadsheet_ods::Value, Refusal> {
    let paragraphs = value.split('\n');
    let mark_spaces = |line: &str| line.starts_with(' ') || line.ends_with(' ') || line.contains("  ") || line.contains('\t');
    value.chars().all(|ch| matches!(ch, '\t' | '\n') || (ch >= ' ' && !matches!(ch, '\u{fffe}' | '\u{ffff}'))).then_some(()).ok_or(Refusal::Text)?;
    Ok(match paragraphs.clone().find(|line| mark_spaces(line)) {
        None => value.into(),
        Some(_) => spreadsheet_ods::Value::TextXml(
            paragraphs
                .map(|line| {
                    line.split_inclusive([' ', '\t'])
                        .fold(TextP::new(), |paragraph, part| match (part.strip_suffix(' '), part.strip_suffix('\t')) {
                            (Some(literal), _) => paragraph.text(literal).tag(TextS::new()),
                            (_, Some(literal)) => paragraph.text(literal).tag(TextTab::new()),
                            _ => paragraph.text(part),
                        })
                        .into_xmltag()
                })
                .collect(),
        ),
    })
}
