use formualizer_common::{ExcelError, ExcelErrorKind, LiteralValue};

use super::{Area, Binding, Grid, GridError, Headings, Input, Shape, Source, single_value};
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
        let binding = match self.bindings.get(symbol) {
            Some(binding) if binding.shape != Shape::Table => return Err(GridError::SourceKind(symbol.to_owned())),
            Some(binding) if binding.source.as_ref() == Some(&source) && binding.revision == Some(revision) => return Ok(()),
            binding => binding,
        };
        let width = selection.fields.len();
        (width != 0).then_some(()).ok_or(GridError::Fields)?;
        self.check_budget(workbook, selection.rows.len().max(1).saturating_cast::<u64>().saturating_mul(width.saturating_cast::<u64>()))?;
        let fields = selection.fields.iter().map(|&id| Ok((id, workspace.field(sheet, id)?))).collect::<Result<Vec<_>, GridError>>()?;
        let headings = Headings::new(fields.iter().map(|(_, field)| field.name.as_str()))?;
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
        let input = Input::table(headings, rows, width);
        match binding {
            Some(binding) if binding.source.as_ref() == Some(&source) => (),
            other => {
                match other {
                    Some(binding) if binding.revision == Some(revision) => self.engine.invalidate_source(symbol)?,
                    Some(_) => (),
                    None => Shape::Table.define(&mut self.engine, symbol)?,
                }
                let _ = self.bindings.insert(symbol.to_owned(), Binding { shape: Shape::Table, source: Some(source), revision: None, headings: Headings::default() });
            }
        };
        self.install(workbook, revision, true, vec![(symbol.to_owned(), Some(input))])
    }
}
