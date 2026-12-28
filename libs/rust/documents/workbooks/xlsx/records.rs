use core::ops::RangeInclusive;
use std::collections::{HashMap, HashSet};
use std::io::Cursor;
use std::sync::Arc;

use calamine::{Data, Dimensions, Range, open_workbook_auto_from_rs};
use formualizer_common::{ExcelError, ExcelErrorKind, LiteralValue};
use formualizer_workbook::{IoError, Workbook, XlsxRecalculateOptions, XlsxRecalculateResult};
use indexmap::IndexMap;

use crate::projection::{Cell, Coverage, Import, ProjectionError};
use crate::{Changes, Content, FieldId, ModelError, RecordId, WorkbooksError, Workspace};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Binding<'fields> {
    pub worksheet: &'fields str,
    pub rows: RangeInclusive<u32>,
    pub key: (u32, FieldId),
    pub inputs: &'fields [(u32, FieldId)],
    pub outputs: &'fields [(u32, FieldId)],
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum RevisionError {
    #[error(transparent)]
    Model(#[from] ModelError),
    #[error(transparent)]
    Projection(#[from] ProjectionError),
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Binding<'_> {
    pub fn revise(
        &self, workspace: &mut Workspace, source: Arc<[u8]>, mut options: XlsxRecalculateOptions,
        edits: impl IntoIterator<Item = (RecordId, FieldId, LiteralValue)>,
    ) -> Result<(XlsxRecalculateResult, Changes), RevisionError> {
        let (key_column, key) = self.key;
        let mut columns = HashSet::from([key_column]);
        self.inputs.iter().chain(self.outputs).try_for_each(|&(column, _)| {
            columns.insert(column).then_some(()).ok_or(RevisionError::Column(column))
        })?;
        workspace.find(key, LiteralValue::Empty)?;
        let readback = Import::new(core::iter::once(self.key).chain(self.inputs.iter().chain(self.outputs).copied()))?;
        let cancel = options.cancel.clone();
        let available = || (!cancel.as_ref().is_some_and(formualizer_eval::engine::CancelToken::is_cancelled))
            .then_some(()).ok_or_else(|| WorkbooksError::from(IoError::from(ExcelError::new(ExcelErrorKind::Cancelled))));
        available()?;
        options.require_complete |= !self.outputs.is_empty();
        let mut native = Workbook::open_preserving(Arc::clone(&source), options).map_err(WorkbooksError::from)?;

        let mut before = open_workbook_auto_from_rs(Cursor::new(&*source)).map_err(WorkbooksError::from)?;
        let area = |first, last| Dimensions { start: (*self.rows.start(), first), end: (*self.rows.end(), last) };
        let keys = Import::new([self.key])?;
        let mut records = IndexMap::new();
        let key_area = area(key_column, key_column);
        keys.cells(crate::reading::cells(&mut before, self.worksheet, Some(key_area))?, Coverage::Overlay(Some(key_area))).try_for_each(|row| {
            available()?;
            let (row, mut key_values) = row?;
            let (_, value) = key_values.pop().ok_or(ModelError::Key { field: key, row: row.saturating_cast() })?;
            workspace.find(key, value.clone())?.map_or(Ok::<_, RevisionError>(()), |record| {
                records.insert(record, (row, value)).map_or(Ok(()), |(first, _)| {
                    Err(ModelError::DuplicateKey { field: key, first: first.saturating_cast(), row: row.saturating_cast() }.into())
                })
            })
        })?;
        drop(before);

        let inputs = self.inputs.iter().map(|&(column, field)| (field, column)).collect::<HashMap<_, _>>();
        let mut patches = IndexMap::new();
        edits.into_iter().try_for_each(|(record, field, value)| {
            available()?;
            let &(row, _) = records.get(&record).ok_or(RevisionError::Record(record))?;
            let column = *inputs.get(&field).ok_or(RevisionError::Input(field))?;
            let definition = workspace.field(workspace.record(record)?.sheet, field)?;
            let value = definition.kind.normalized(value).ok_or(ModelError::Invalid { record, field })?;
            let mut cell = Range::<Data>::new((0, 0), (0, 0));
            cell[(0, 0)] = Cell { record, field, content: Content::Value(&value) }.to_data()?;
            patches.insert((record, field), ((row, column), cell)).is_none().then_some(()).ok_or(RevisionError::RepeatedEdit { record, field })
        })?;
        super::replace_ranges(&mut native, patches.values().map(|(at, cell)| (self.worksheet, *at, cell)))?;
        native.evaluate_all().map_err(WorkbooksError::from)?;
        let revision = native.to_preserved_xlsx_bytes().map_err(WorkbooksError::from)?;
        drop(native);
        available()?;

        let outputs = self.outputs.iter().map(|&(column, _)| column).collect::<HashSet<_>>();
        let tracked = records.values().map(|&(row, _)| row).collect::<HashSet<_>>();
        let changes = {
        let mut after = open_workbook_auto_from_rs(Cursor::new(revision.bytes.as_slice())).map_err(WorkbooksError::from)?;
        let area = area(0, u32::MAX);
        let touched = patches.values().map(|&(at, _)| at).collect::<HashSet<_>>();
        let source = crate::reading::cells(&mut after, self.worksheet, Some(area))?.filter(|cell| match cell {
            Ok(cell) => {
                let at @ (row, column) = cell.get_position();
                tracked.contains(&row) && (column == key_column || outputs.contains(&column) || touched.contains(&at))
            }
            Err(_) => true,
        });
        let mut projected = readback.cells(source, Coverage::Overlay(Some(area)));
        workspace.try_edit(|draft| {
            let mut next = projected.next().transpose()?;
            records.into_iter().try_for_each(|(record, (row, key_value))| {
                available()?;
                let mut values = match next {
                    Some((found, _)) if found == row => core::mem::replace(&mut next, projected.next().transpose()?),
                    _ => None,
                }.into_iter().flat_map(|(_, values)| values).peekable();
                matches!(values.next(), Some((field, value)) if field == key && value == key_value).then_some(()).ok_or(RevisionError::KeyChanged { record, row })?;
                self.inputs.iter().chain(self.outputs).filter(|&&(column, _)| outputs.contains(&column) || touched.contains(&(row, column))).try_for_each(|&(_, field)| {
                    let value = values.next_if(|&(found, _)| found == field).map_or(LiteralValue::Empty, |(_, value)| value);
                    let before = draft.record(record)?.values.get(&field).unwrap_or(&LiteralValue::Empty);
                    (before != &value).then(|| draft.set(record, field, value)).transpose().map(drop)
                })?;
                Ok::<_, RevisionError>(())
            })?;
            available()?;
            Ok::<_, RevisionError>(())
        })?
        };
        Ok((revision, changes))
    }
}
