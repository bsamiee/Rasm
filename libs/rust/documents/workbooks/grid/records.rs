use std::sync::Arc;

use formualizer_common::{ExcelError, ExcelErrorKind, LiteralValue};

use super::{Area, Binding, Grid, GridError, Source, index_headings, single_value};
use crate::views::Selection;
use crate::{Content, FieldId, RecordId, WorkbookId};

impl Grid {
    pub fn publish_selection(&mut self, symbol: &str, revision: u64, selection: &Selection<'_>) -> Result<(), GridError> { self.publish_selection_with(symbol, revision, selection, unsupported) }

    pub fn publish_selection_with(
        &mut self,
        symbol: &str,
        revision: u64,
        selection: &Selection<'_>,
        render: impl FnMut(RecordId, FieldId, Content<'_>) -> Result<LiteralValue, ExcelError>,
    ) -> Result<(), GridError> {
        let workbook = selection.workspace.owner(selection.sheet)?;
        self.check_revision(workbook, revision, true)?;
        self.check_budget(workbook, cells(selection)?)?;
        match self.sources.read().get(symbol) {
            Some(binding) if binding.headings.is_none() => Err(GridError::SourceKind(symbol.to_owned())),
            _ => Ok(()),
        }?;
        self.install(workbook, revision, true, vec![(symbol.to_owned(), project(workbook, selection, render)?)])
    }
}

pub(super) fn unsupported(_: RecordId, _: FieldId, _: Content<'_>) -> Result<LiteralValue, ExcelError> {
    Err(ExcelError::new(ExcelErrorKind::NImpl).with_message("select an explicit scalar rendering for links and arrays"))
}

pub(super) fn cells(selection: &Selection<'_>) -> Result<u64, GridError> {
    let width = selection.fields.len();
    (width != 0).then(|| selection.rows.len().max(1).saturating_cast::<u64>().saturating_mul(width.saturating_cast())).ok_or(GridError::Fields)
}

pub(super) fn project(workbook: WorkbookId, selection: &Selection<'_>, mut render: impl FnMut(RecordId, FieldId, Content<'_>) -> Result<LiteralValue, ExcelError>) -> Result<Binding, GridError> {
    let workspace = selection.workspace;
    let sheet = selection.sheet;
    let fields = selection.fields.iter().map(|&id| Ok((id, workspace.field(sheet, id)?))).collect::<Result<Vec<_>, GridError>>()?;
    let headings = index_headings(fields.iter().map(|(_, field)| field.name.as_str()))?;
    let rows = selection
        .rows
        .iter()
        .map(|&record| {
            let row = workspace.record(record)?;
            fields
                .iter()
                .map(|&(field, definition)| {
                    let content = workspace.state.content_from((record, row), (field, definition));
                    match content {
                        Content::Value(value) if !matches!(value, LiteralValue::Array(_)) => Ok(value.clone()),
                        content => render(record, field, content),
                    }
                    .and_then(single_value)
                    .map_err(|source| GridError::Record { record, field, source })
                })
                .collect()
        })
        .collect::<Result<Vec<_>, GridError>>()?;
    Ok(Binding { source: Some(Arc::new(Source { workbook, sheet, area: Area::Records })), revision: None, headings: Some(headings), rows: Some(rows.into()) })
}
