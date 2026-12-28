use std::collections::HashMap;

use formualizer_common::LiteralValue;
use indexmap::map::Entry;
use indexmap::{IndexMap, IndexSet};
use itertools::Itertools as _;
use serde::Serialize;

use super::{GroupBy, Selection};
use crate::formulas::Compiled;
use crate::{Content, ModelError, RecordId, SheetId};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum PivotError {
    #[error("cannot put {row_levels} grouping levels on the row axis of a selection with {dimensions} dimensions")]
    Axis { row_levels: usize, dimensions: usize },
    #[error(transparent)]
    Model(#[from] ModelError),
}

#[derive(Debug, Serialize)]
pub struct Pivot<'workspace> {
    pub sheet: SheetId,
    pub row_dimensions: Vec<GroupBy>,
    pub column_dimensions: Vec<GroupBy>,
    pub row_keys: IndexSet<Vec<Content<'workspace>>>,
    pub column_keys: IndexSet<Vec<Content<'workspace>>>,
    pub measures: Vec<String>,
    #[serde(serialize_with = "indexmap::map::serde_seq::serialize")]
    pub cells: IndexMap<(usize, usize), Cell>,
}

#[derive(Debug, Serialize)]
pub struct Cell {
    pub records: Vec<RecordId>,
    pub values: Vec<LiteralValue>,
}

struct Axis<'workspace> {
    children: Vec<IndexMap<Content<'workspace>, usize>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<'workspace> Selection<'workspace> {
    pub fn pivot<'measure>(
        &self, row_levels: usize, measures: impl IntoIterator<Item = (&'measure str, &'measure Compiled)>,
    ) -> Result<Pivot<'workspace>, PivotError> {
        let (row_dimensions, column_dimensions) = self.dimensions.split_at_checked(row_levels)
            .ok_or(PivotError::Axis { row_levels, dimensions: self.dimensions.len() })?;
        let (measures, programs): (Vec<_>, Vec<_>) = measures.into_iter().map(|(name, formula)| (name.to_owned(), formula)).unzip();
        programs.iter().flat_map(|program| program.dependencies()).unique().try_for_each(|id| self.workspace.scalar(self.sheet, id).map(drop))?;

        let mut rows = Axis::new();
        let mut columns = Axis::new();
        let groups = self.memberships(row_levels, &mut rows, &mut columns);
        let (row_keys, row_indices) = rows.outline();
        let (column_keys, column_indices) = columns.outline();
        let summarize = |records: Vec<_>| {
            let values = programs.iter().map(|program| self.workspace.aggregate(records.iter().copied(), program)).collect::<Result<Vec<_>, _>>()?;
            Ok::<_, ModelError>(Cell { records, values })
        };
        let totals = (!self.rows.is_empty()).then(|| summarize(self.rows.clone()).map(|cell| ((0, 0), cell)));
        let cells = totals.into_iter().chain(groups
            .into_iter()
            .map(|((row, column), members)| ((row_indices[row], column_indices[column]), members))
            .sorted_unstable_by_key(|&(index, _)| index)
            .map(|(index, members)| {
                let records = members.into_iter().sorted_unstable().map(|rank| self.rows[rank]).collect::<Vec<_>>();
                summarize(records).map(|cell| (index, cell))
            }))
            .collect::<Result<_, ModelError>>()?;
        Ok(Pivot {
            sheet: self.sheet,
            row_dimensions: row_dimensions.to_vec(),
            column_dimensions: column_dimensions.to_vec(),
            row_keys,
            column_keys,
            measures,
            cells,
        })
    }

    fn memberships(
        &self, row_levels: usize, rows: &mut Axis<'workspace>, columns: &mut Axis<'workspace>,
    ) -> HashMap<(usize, usize), IndexSet<usize>> {
        let ranks = (!self.groups.is_empty()).then(|| self.rows.iter().copied().zip(0..).collect::<HashMap<_, _>>()).unwrap_or_default();
        let mut memberships = HashMap::<_, IndexSet<_>>::new();
        let mut row_path = Vec::with_capacity(row_levels + 1);
        let mut column_path = Vec::with_capacity(self.dimensions.len() - row_levels + 1);
        let mut members = Vec::new();
        for (keys, records) in &self.groups {
            let (row, column) = keys.split_at(row_levels);
            rows.path(row, &mut row_path);
            columns.path(column, &mut column_path);
            members.clear();
            members.extend(records.iter().map(|record| ranks[record]));
            row_path.iter().copied().cartesian_product(column_path.iter().copied()).filter(|&index| index != (0, 0)).for_each(|index| {
                memberships.entry(index).or_default().extend(members.iter().copied());
            });
        }
        memberships
    }
}

// --- [AXES] ----------------------------------------------------------------------------

impl<'workspace> Axis<'workspace> {
    fn new() -> Self { Self { children: vec![IndexMap::new()] } }

    fn path(&mut self, keys: &[Content<'workspace>], indices: &mut Vec<usize>) {
        indices.clear();
        indices.push(0);
        for &key in keys {
            let next = self.children.len();
            let parent = indices[indices.len() - 1];
            let index = match self.children[parent].entry(key) {
                Entry::Occupied(entry) => *entry.get(),
                Entry::Vacant(entry) => {
                    entry.insert(next);
                    self.children.push(IndexMap::new());
                    next
                }
            };
            indices.push(index);
        }
    }

    fn outline(self) -> (IndexSet<Vec<Content<'workspace>>>, Vec<usize>) {
        let mut keys = IndexSet::with_capacity(self.children.len());
        let mut positions = vec![0; self.children.len()];
        let mut pending = vec![(0, 0, None)];
        let mut prefix = Vec::new();
        while let Some((depth, node, key)) = pending.pop() {
            prefix.truncate(depth);
            prefix.extend(key);
            positions[node] = keys.len();
            keys.insert(prefix.clone());
            pending.extend(self.children[node].iter().rev().map(|(&key, &child)| (prefix.len(), child, Some(key))));
        }
        (keys, positions)
    }
}
