use core::iter;

use formualizer_common::LiteralValue;
use itertools::Itertools as _;

use super::Workspace;
use super::calculation::Schema;
use crate::{Content, Field, FieldId, FieldKind, Link, ModelError, RecordId, Relation, SheetId};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Output<'schema> {
    pub mut(self) field: &'schema Field,
    pub mut(self) kind: &'schema FieldKind,
    pub mut(self) depth: usize,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Schema {
    pub(super) fn single(&self, relation: &Relation) -> bool {
        relation.via.iter().all(|&link| match link {
            Link::Forward(field) => matches!(self.known(field).kind, FieldKind::Link { many: false, .. }),
            Link::Reverse(_) => false,
            Link::Match { to, .. } => self.known(to).unique,
        })
    }

    pub(super) fn output<'schema>(&'schema self, field: &'schema Field) -> Output<'schema> {
        let next = |&(source, depth): &(&Field, usize)| match &source.kind {
            FieldKind::Lookup { relation, field } => Some((self.known(*field), depth + usize::from(!self.single(relation)))),
            _ => None,
        };
        let (source, depth) = iter::successors(next(&(field, 0)), next).last().unwrap_or((field, 0));
        let kind = match &source.kind {
            FieldKind::Count(_) => &FieldKind::Integer,
            kind => source.result.as_deref().unwrap_or(kind),
        };
        Output { field, kind, depth }
    }
}

impl Workspace {
    pub fn output(&self, sheet: SheetId, field: FieldId) -> Result<Output<'_>, ModelError> { self.field(sheet, field).map(|field| self.schema.output(field)) }

    pub(crate) fn sortable(&self, sheet: SheetId, field: FieldId) -> Result<Output<'_>, ModelError> { self.scalar(sheet, field).map(|field| self.schema.output(field)) }

    pub fn display(&self, record: RecordId, field: FieldId, separator: &str) -> Result<String, ModelError> {
        let row = self.record(record)?;
        let output = self.output(row.sheet, field)?;
        match self.state.content_from((record, row), (field, output.field)) {
            Content::Value(value) => Ok(output.render(value, separator)),
            Content::Links(ids) => {
                let FieldKind::Link { sheet, .. } = output.kind else { return Err(ModelError::ExpectedLink(field)) };
                let Some(primary) = self.sheet(*sheet)?.primary else { return Ok(ids.iter().join(separator)) };
                let label = self.output(*sheet, primary)?;
                Ok(ids.iter().map(|&id| label.render(self.state.value(id, primary), separator)).join(separator))
            }
        }
    }

    pub fn value_if_present(&self, record: RecordId, field: FieldId) -> Result<Option<&LiteralValue>, ModelError> {
        let row = self.record(record)?;
        Ok(self.state.present_from((record, row), (field, self.scalar(row.sheet, field)?)))
    }
}

impl Output<'_> {
    fn render(self, value: &LiteralValue, separator: &str) -> String {
        match value {
            LiteralValue::Array(rows) => rows.iter().flatten().map(|item| self.render(item, separator)).join(separator),
            LiteralValue::Text(id) => self.kind.choices().and_then(|choices| choices.get(id)).unwrap_or(id).clone(),
            _ => value.to_string(),
        }
    }
}
