use core::ops::RangeInclusive;
use core::{iter, ptr};
use std::collections::{HashMap, HashSet};
use std::io::Cursor;
use std::sync::Arc;

use calamine::{Dimensions, open_workbook_auto_from_rs};
use formualizer_common::{DateSystem, ExcelError, ExcelErrorKind, LiteralValue};
use formualizer_workbook::{IoError, Workbook, XlsxCellContent, XlsxCellEdit, XlsxRecalculateOptions, XlsxRecalculateResult};
use indexmap::IndexMap;
use itertools::Itertools as _;

use crate::projection::{ConversionError, Coverage, Import};
use crate::{Changes, FieldId, FieldKind, ModelError, RecordId, WorkbooksError, Workspace};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum RevisionError {
    #[error(transparent)]
    Model(#[from] ModelError),
    #[error(transparent)]
    Projection(#[from] ConversionError),
    #[error(transparent)]
    Workbook(#[from] WorkbooksError),
    #[error("worksheet column {0} is bound more than once")]
    Column(u32),
    #[error("record {0} has no worksheet row in the bound area")]
    Record(RecordId),
    #[error("field {0} has no writable worksheet column in the bound area")]
    Input(FieldId),
    #[error("the worksheet key of record {record} changed at row {row}")]
    KeyChanged { record: RecordId, row: u32 },
    #[error("record {record}, field {field} is edited more than once")]
    RepeatedEdit { record: RecordId, field: FieldId },
    #[error("record {record}, field {field} disagrees with the worksheet at row {row}, column {column}")]
    Conflict { record: RecordId, field: FieldId, row: u32, column: u32, prior: Box<LiteralValue>, proposed: Box<LiteralValue>, observed: Box<LiteralValue> },
}

#[derive(Debug, Clone)]
pub struct Binding<'fields> {
    pub acknowledged: Workspace,
    pub worksheet: &'fields str,
    pub rows: RangeInclusive<u32>,
    pub key: (u32, FieldId),
    pub inputs: &'fields [(u32, FieldId)],
    pub outputs: &'fields [(u32, FieldId)],
}

impl Binding<'_> {
    pub fn revise(
        &mut self,
        workspace: &mut Workspace,
        source: Arc<[u8]>,
        mut options: XlsxRecalculateOptions,
        edits: impl IntoIterator<Item = (RecordId, FieldId, LiteralValue)>,
    ) -> Result<(XlsxRecalculateResult, Changes), RevisionError> {
        let (key_column, key) = self.key;
        let original = &self.acknowledged;
        let (&sheet, table) = original
            .books()
            .values()
            .flat_map(|book| &book.sheets)
            .find(|(_, sheet)| sheet.fields.contains_key(&key))
            .ok_or(ModelError::Field { field: key, reason: crate::FieldViolation::Missing })?;
        let identity = &table.fields[&key];
        (identity.unique && workspace.field(sheet, key)?.unique).ok_or(ModelError::Field { field: key, reason: crate::FieldViolation::NotUnique })?;
        let mapped = || iter::chain(self.inputs, self.outputs).copied();
        let bindings = || iter::once(self.key).chain(mapped());
        let mut columns = HashSet::new();
        bindings().try_for_each(|(column, field)| {
            let kind = &original.scalar(sheet, field)?.kind;
            (!kind.computed()).ok_or(ModelError::Field { field, reason: crate::FieldViolation::Computed })?;
            (workspace.scalar(sheet, field)?.kind == *kind).ok_or(ModelError::Field { field, reason: crate::FieldViolation::Definition })?;
            columns.insert(column).ok_or(RevisionError::Column(column))
        })?;
        let readback = Import::new(bindings())?;
        let cancel = options.cancel.clone();
        let available =
            || (!cancel.as_ref().is_some_and(formualizer_eval::engine::CancelToken::is_cancelled)).ok_or_else(|| WorkbooksError::from(IoError::from(ExcelError::new(ExcelErrorKind::Cancelled))));
        available()?;

        // --- [PROPOSALS]

        let inputs = self.inputs.iter().map(|&(column, field)| (field, column)).collect::<HashMap<_, _>>();
        let mut proposals = IndexMap::new();
        edits.into_iter().try_for_each(|(record, field, value)| {
            available()?;
            inputs.contains_key(&field).ok_or(RevisionError::Input(field))?;
            let value = table.fields[&field].kind.normalized(value).ok_or(ModelError::Cell { record, field, reason: crate::CellViolation::Invalid })?;
            proposals.insert((record, field), (value, None)).is_none().ok_or(RevisionError::RepeatedEdit { record, field })
        })?;
        let mut propose = |record| {
            available()?;
            let current = workspace.record(record)?;
            let prior = original.state.record(record).filter(|&prior| !ptr::eq(prior, current));
            let changed = |(_, field): (u32, FieldId)| {
                let value = current.values.get(&field);
                prior.filter(|row| value != row.values.get(&field)).map(|_| (field, value))
            };
            bindings().filter_map(changed).for_each(|(field, value)| {
                proposals.entry((record, field)).or_insert_with(|| (value.cloned().unwrap_or(LiteralValue::Empty), None));
            });
            Ok::<_, RevisionError>(())
        };
        (original.revision() != workspace.revision()).then(|| workspace.rows(sheet)?.try_for_each(&mut propose)).transpose()?;

        // --- [WORKSHEET_ROWS]

        options.require_complete |= !self.outputs.is_empty();
        let mut native = Workbook::open_preserving(source.clone(), options).map_err(WorkbooksError::from)?;
        let system = native.engine().config.date_system;
        let resolve_key = |entry| match entry {
            Some((field, value)) if field == key => original.find(key, identity.kind.result(value, system)),
            _ => Ok(None),
        };
        let area = Dimensions { start: (*self.rows.start(), 0), end: (*self.rows.end(), u32::MAX) };
        let observed_columns = iter::once(key_column).chain(proposals.keys().filter_map(|(_, field)| inputs.get(field).copied())).collect::<HashSet<_>>();
        let mut records = IndexMap::new();
        {
            let mut before = open_workbook_auto_from_rs(Cursor::new(source)).map_err(WorkbooksError::from)?;
            let cells = crate::reading::cells(&mut before, self.worksheet, Some(area))?.filter(|cell| match cell {
                Ok(cell) => observed_columns.contains(&cell.get_position().1),
                Err(_) => true,
            });
            let mut capture = |record: RecordId, row: u32, values: std::vec::IntoIter<(FieldId, LiteralValue)>| {
                records.insert(record, row).map_or(Ok(()), |first| Err(ModelError::DuplicateKey { field: key, first: first.saturating_cast(), row: row.saturating_cast() }))?;
                values.for_each(|(field, value)| {
                    drop(proposals.get_mut(&(record, field)).and_then(|(_, observed)| observed.replace(value)));
                });
                Ok::<_, RevisionError>(())
            };
            readback.cells(cells, Coverage::Overlay(None)).try_for_each(|row| {
                available()?;
                let (row, values) = row?;
                let mut values = values.into_iter();
                resolve_key(values.next())?.map_or(Ok(()), |record| capture(record, row, values))
            })?
        };

        // --- [EDITS]

        let conflict = |(record, field), (row, column), prior: &LiteralValue, proposed: &LiteralValue, observed| RevisionError::Conflict {
            record,
            field,
            row,
            column,
            prior: Box::new(prior.clone()),
            proposed: Box::new(proposed.clone()),
            observed: Box::new(observed),
        };
        let patches = proposals
            .iter_mut()
            .map(|(&(record, field), (proposed, observed))| {
                available()?;
                let &row = records.get(&record).ok_or(RevisionError::Record(record))?;
                match inputs.get(&field) {
                    Some(&column) => {
                        let kind = &table.fields[&field].kind;
                        let prior = original.value(record, field)?;
                        match kind.result(observed.take().unwrap_or(LiteralValue::Empty), system) {
                            value if &value == proposed => Ok(None),
                            value if &value == prior => {
                                let content = encode(kind, system, proposed).ok_or(ModelError::Cell { record, field, reason: crate::CellViolation::Invalid })?;
                                Ok(Some(XlsxCellEdit { sheet: self.worksheet.to_owned(), row: row.saturating_add(1), col: column.saturating_add(1), content }))
                            }
                            value => Err(conflict((record, field), (row, column), prior, proposed, value)),
                        }
                    }
                    None if field == key => Err(RevisionError::KeyChanged { record, row }),
                    None => Ok(None),
                }
            })
            .filter_map(Result::transpose);
        native.apply_preserving_edits(&patches.collect::<Result<Vec<_>, _>>()?).map_err(WorkbooksError::from)?;
        native.evaluate_all().map_err(WorkbooksError::from)?;
        let revision = native.to_preserved_xlsx_bytes().map_err(WorkbooksError::from)?;
        drop(native);
        available()?;

        // --- [READBACK]

        let update = |draft: &mut crate::Edit<'_>, record, row, mut values: iter::Peekable<std::vec::IntoIter<(FieldId, LiteralValue)>>| {
            mapped().try_for_each(|(column, field)| {
                let value = values.next_if(|&(candidate, _)| candidate == field).map_or(LiteralValue::Empty, |(_, value)| value);
                let value = table.fields[&field].kind.result(value, system);
                match proposals.get(&(record, field)) {
                    Some((proposed, _)) if proposed != &value => Err(conflict((record, field), (row, column), original.value(record, field)?, proposed, value)),
                    _ => draft.set(record, field, value).map_err(RevisionError::from),
                }
            })
        };
        let changes = workspace.try_edit(|draft| {
            let mut expected = records.iter().map(|(&record, &row)| (record, row)).peekable();
            let mut remaining = records.values().copied().peekable();
            let mut after = open_workbook_auto_from_rs(Cursor::new(revision.bytes.as_slice())).map_err(WorkbooksError::from)?;
            let mut tracked = |row| {
                _ = remaining.peeking_take_while(|&at| at < row).count();
                remaining.peek() == Some(&row)
            };
            let cells = crate::reading::cells(&mut after, self.worksheet, Some(area))?.filter(|cell| match cell {
                Ok(cell) => {
                    let (row, column) = cell.get_position();
                    column == key_column || tracked(row)
                }
                Err(_) => true,
            });
            readback.cells(cells, Coverage::Overlay(None)).try_for_each(|row| {
                available()?;
                let (row, values) = row?;
                let mut values = values.into_iter().peekable();
                let observed = resolve_key(values.next())?;
                match (expected.next_if(|&(_, at)| at <= row), observed) {
                    (None, None) => Ok(()),
                    (Some((record, at)), Some(id)) if (record, at) == (id, row) => update(draft, record, row, values),
                    (Some((record, at)), _) => Err(RevisionError::KeyChanged { record, row: at }),
                    (None, Some(record)) => Err(RevisionError::KeyChanged { record, row }),
                }
            })?;
            expected.next().map_or(Ok(()), |(record, row)| Err(RevisionError::KeyChanged { record, row }))?;
            available()?;
            Ok::<_, RevisionError>(())
        })?;
        self.acknowledged = workspace.clone();
        Ok((revision, changes))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn encode(kind: &FieldKind, system: DateSystem, value: &LiteralValue) -> Option<XlsxCellContent> {
    match value {
        LiteralValue::Empty => Some(XlsxCellContent::Clear),
        LiteralValue::Boolean(value) => Some(XlsxCellContent::Boolean(*value)),
        LiteralValue::Text(value) => Some(XlsxCellContent::Text(value.clone())),
        value => value.as_serial_number_for(system).filter(|&serial| &kind.result(LiteralValue::Number(serial), system) == value).map(XlsxCellContent::Number),
    }
}
