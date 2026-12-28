use core::iter;

use formualizer_common::LiteralValue;

use super::Workspace;
use super::calculation::Schema;
use crate::{Field, FieldId, FieldKind, Link, ModelError, RecordId, Relation, SheetId};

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
}

impl Workspace {
    pub fn output(&self, sheet: SheetId, field: FieldId) -> Result<Output<'_>, ModelError> {
        let field = self.field(sheet, field)?;
        let next = |&(source, depth): &(&Field, usize)| match &source.kind {
            FieldKind::Lookup { relation, field } => Some((self.schema.known(*field), depth + usize::from(!self.schema.single(relation)))),
            _ => None,
        };
        let (source, depth) = iter::successors(next(&(field, 0)), next).last().unwrap_or((field, 0));
        let kind = match &source.kind {
            FieldKind::Count(_) => &FieldKind::Integer,
            kind => source.result.as_deref().unwrap_or(kind),
        };
        Ok(Output { field, kind, depth })
    }

    pub fn value_if_present(&self, record: RecordId, field: FieldId) -> Result<Option<&LiteralValue>, ModelError> {
        let row = self.record(record)?;
        Ok(self.state.present_from((record, row), (field, self.scalar(row.sheet, field)?)))
    }
}
