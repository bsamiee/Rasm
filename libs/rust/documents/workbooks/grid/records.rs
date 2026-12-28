use std::sync::Arc;

use formualizer_common::{ExcelError, ExcelErrorKind, LiteralValue};

use super::{Area, Binding, Grid, GridError, Input, LinkedTable, Shape, Source, index_headings, single_value};
use crate::views::Selection;
use crate::{Content, FieldId, RecordId};

impl Grid {
    pub fn publish_selection(&mut self, symbol: &str, revision: u64, selection: &Selection<'_>) -> Result<(), GridError> {
        self.publish_selection_with(symbol, revision, selection, |_, _, _| {
            Err(ExcelError::new(ExcelErrorKind::NImpl).with_message("select an explicit scalar rendering for links and arrays"))
        })
    }

    pub fn publish_selection_with(
        &mut self, symbol: &str, revision: u64, selection: &Selection<'_>,
        mut render: impl FnMut(RecordId, FieldId, Content<'_>) -> Result<LiteralValue, ExcelError>,
    ) -> Result<(), GridError> {
        let workspace = selection.workspace;
        let sheet = selection.sheet;
        let workbook = workspace.owner(sheet)?;
        let source = Source { workbook, sheet, area: Area::Records };
        self.check_revision(workbook, revision, true)?;
        match self.sources.read().get(symbol) {
            Some(binding) if binding.shape != Shape::Table => return Err(GridError::SourceKind(symbol.to_owned())),
            _ => (),
        }
        let width = selection.fields.len();
        (width != 0).then_some(()).ok_or(GridError::Fields)?;
        self.check_budget(workbook, selection.rows.len().max(1).saturating_cast::<u64>().saturating_mul(width.saturating_cast::<u64>()))?;
        let fields = selection.fields.iter().map(|&id| Ok((id, workspace.field(sheet, id)?))).collect::<Result<Vec<_>, GridError>>()?;
        let headings = Arc::new(index_headings(fields.iter().map(|(_, field)| field.name.as_str()))?);
        let rows = selection.rows.iter().map(|&record| {
            let row = workspace.record(record)?;
            fields.iter().map(|&(field, definition)| {
                let content = workspace.state.content_from((record, row), (field, definition));
                match content {
                    Content::Value(value) if !matches!(value, LiteralValue::Array(_)) => Ok(value.clone()),
                    content => render(record, field, content),
                }.and_then(single_value).map_err(|source| GridError::Record { record, field, source })
            }).collect()
        }).collect::<Result<Vec<_>, GridError>>()?;
        let input = Input::Table(LinkedTable { headings, rows: rows.into(), column: None });
        self.replace(symbol, Binding { shape: Shape::Table, source: Some(source), revision: Some(revision), headings: Arc::default(), input: Some(input) })?;
        let _ = self.revisions.insert(workbook, (revision, true));
        Ok(())
    }
}
