use core::iter;

use formualizer_common::LiteralValue;
use indexmap::map::Entry;
use indexmap::{IndexMap, IndexSet};
use itertools::Itertools as _;
use serde::ser::SerializeStruct as _;
use serde::{Serialize, Serializer};
use uuid::Uuid;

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

#[derive(Debug)]
pub struct Pivot<'workspace> {
    pub mut(self) revision: Uuid,
    pub mut(self) sheet: SheetId,
    pub mut(self) row_dimensions: Vec<GroupBy>,
    pub mut(self) column_dimensions: Vec<GroupBy>,
    pub mut(self) row_keys: IndexSet<Vec<Content<'workspace>>>,
    pub mut(self) column_keys: IndexSet<Vec<Content<'workspace>>>,
    pub mut(self) measures: Vec<String>,
    pub mut(self) cells: IndexMap<(usize, usize), Cell>,
    row_parents: Vec<Option<usize>>,
    column_parents: Vec<Option<usize>>,
}

#[derive(Debug, Serialize)]
pub struct Cell {
    pub records: Vec<RecordId>,
    pub values: Vec<LiteralValue>,
}

#[derive(Debug, Clone, Copy)]
pub struct Context<'pivot> {
    pub row: &'pivot [Content<'pivot>],
    pub column: &'pivot [Content<'pivot>],
    pub cell: &'pivot Cell,
    pub row_total: &'pivot Cell,
    pub column_total: &'pivot Cell,
    pub row_parent: Option<&'pivot Cell>,
    pub column_parent: Option<&'pivot Cell>,
    pub grand_total: &'pivot Cell,
}

struct Axis<'workspace> {
    children: Vec<IndexMap<Content<'workspace>, usize>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<'workspace> Selection<'workspace> {
    pub fn pivot<'measure>(&self, row_levels: usize, measures: impl IntoIterator<Item = (&'measure str, &'measure Compiled)>) -> Result<Pivot<'workspace>, PivotError> {
        let (row_dimensions, column_dimensions) = self.dimensions.split_at_checked(row_levels).ok_or(PivotError::Axis { row_levels, dimensions: self.dimensions.len() })?;
        let (measures, programs): (Vec<_>, Vec<_>) = measures.into_iter().map(|(name, formula)| (name.to_owned(), formula)).unzip();
        programs.iter().flat_map(|program| program.dependencies()).unique().try_for_each(|id| self.workspace.scalar(self.sheet, id).map(drop))?;

        let mut rows = Axis::new();
        let mut columns = Axis::new();
        let groups = (!self.groups.is_empty()).then(|| self.memberships(row_levels, &mut rows, &mut columns));
        let (row_keys, row_indices, row_parents) = rows.outline();
        let (column_keys, column_indices, column_parents) = columns.outline();
        let totals = (!self.rows.is_empty()).then(|| ((0, 0), self.rows.clone()));
        let cells = totals
            .into_iter()
            .chain(groups.into_iter().flatten().map(|((row, column), members)| ((row_indices[row], column_indices[column]), members)).sorted_unstable_by_key(|&(index, _)| index))
            .map(|(index, records)| {
                let values = programs.iter().map(|formula| self.workspace.aggregate_bound(&records, formula)).collect();
                (index, Cell { records, values })
            })
            .collect();
        Ok(Pivot {
            revision: self.workspace.revision(),
            sheet: self.sheet,
            row_dimensions: row_dimensions.to_vec(),
            column_dimensions: column_dimensions.to_vec(),
            row_keys,
            column_keys,
            row_parents,
            column_parents,
            measures,
            cells,
        })
    }

    fn memberships(&self, row_levels: usize, rows: &mut Axis<'workspace>, columns: &mut Axis<'workspace>) -> impl Iterator<Item = ((usize, usize), Vec<RecordId>)> + use<> {
        let mut heads = self.rows.iter().map(|record| (record, None::<usize>)).collect::<IndexMap<_, _>>();
        let mut links = Vec::with_capacity(self.rows.len());
        let mut indices = IndexSet::new();
        let mut row_path = Vec::with_capacity(row_levels + 1);
        let mut column_path = Vec::with_capacity(self.dimensions.len() - row_levels + 1);
        let paths = self
            .groups
            .iter()
            .enumerate()
            .map(|(leaf, (keys, records))| {
                let (row, column) = keys.split_at(row_levels);
                rows.path(row, &mut row_path);
                columns.path(column, &mut column_path);
                records.iter().for_each(|record| links.push((leaf, heads[record].replace(links.len()))));
                row_path.iter().copied().cartesian_product(column_path.iter().copied()).skip(1).map(|index| indices.insert_full(index).0).collect::<Vec<_>>()
            })
            .collect::<Vec<_>>();
        let mut members = vec![Vec::new(); indices.len()];
        heads.into_iter().for_each(|(&record, head)| {
            iter::successors(head, |&link| links[link].1).flat_map(|link| &paths[links[link].0]).for_each(|&index| {
                let records = &mut members[index];
                (records.last() != Some(&record)).then(|| records.push(record));
            });
        });
        indices.into_iter().zip(members)
    }
}

impl Serialize for Pivot<'_> {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error> where S: Serializer {
        let mut pivot = serializer.serialize_struct("Pivot", 8)?;
        pivot.serialize_field("revision", &self.revision)?;
        pivot.serialize_field("sheet", &self.sheet)?;
        pivot.serialize_field("row_dimensions", &self.row_dimensions)?;
        pivot.serialize_field("column_dimensions", &self.column_dimensions)?;
        pivot.serialize_field("row_keys", &self.row_keys)?;
        pivot.serialize_field("column_keys", &self.column_keys)?;
        pivot.serialize_field("measures", &self.measures)?;
        pivot.serialize_field("cells", self.cells.as_slice())?;
        pivot.end()
    }
}

impl Pivot<'_> {
    pub fn entries(&self) -> impl ExactSizeIterator<Item = Context<'_>> {
        self.cells.iter().map(|(&(row, column), cell)| Context {
            row: &self.row_keys[row],
            column: &self.column_keys[column],
            cell,
            row_total: &self.cells[&(row, 0)],
            column_total: &self.cells[&(0, column)],
            row_parent: self.row_parents[row].map(|parent| &self.cells[&(parent, column)]),
            column_parent: self.column_parents[column].map(|parent| &self.cells[&(row, parent)]),
            grand_total: &self.cells[&(0, 0)],
        })
    }

    #[must_use]
    pub fn with_measure(mut self, name: String, evaluate: impl Fn(Context<'_>) -> LiteralValue) -> Self {
        let values = self.entries().map(evaluate).collect::<Vec<_>>();
        self.measures.push(name);
        self.cells.values_mut().zip(values).for_each(|(cell, value)| cell.values.push(value));
        self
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

    fn outline(self) -> (IndexSet<Vec<Content<'workspace>>>, Vec<usize>, Vec<Option<usize>>) {
        let mut keys = IndexSet::with_capacity(self.children.len());
        let mut positions = vec![0; self.children.len()];
        let mut parents = Vec::with_capacity(self.children.len());
        let mut pending = vec![(0, 0, None, None)];
        let mut prefix = Vec::new();
        while let Some((depth, node, key, parent)) = pending.pop() {
            prefix.truncate(depth);
            prefix.extend(key);
            let index = keys.len();
            positions[node] = index;
            parents.push(parent);
            keys.insert(prefix.clone());
            pending.extend(self.children[node].iter().rev().map(|(&key, &child)| (prefix.len(), child, Some(key), Some(index))));
        }
        (keys, positions, parents)
    }
}
