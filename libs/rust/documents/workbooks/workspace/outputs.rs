use formualizer_common::LiteralValue;
use itertools::Itertools as _;

use crate::{Field, FieldKind};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Output<'schema> {
    pub mut(super) field: &'schema Field,
    pub mut(super) kind: &'schema FieldKind,
    pub mut(super) depth: usize,
}

impl Output<'_> {
    pub(super) fn render(self, value: &LiteralValue, separator: &str) -> String {
        match value {
            LiteralValue::Array(rows) => rows.iter().flatten().map(|item| self.render(item, separator)).join(separator),
            LiteralValue::Text(id) => self.kind.choices().and_then(|choices| choices.get(id)).unwrap_or(id).clone(),
            _ => value.to_string(),
        }
    }
}
