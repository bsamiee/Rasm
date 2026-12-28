use core::cmp::Ordering;
use core::iter;
use std::collections::HashSet;

use imbl::{HashMap, Vector};
use indexmap::IndexSet;
use serde::Serialize;

use super::{GroupBy, Selection, SortColumn, View, grouped};
use crate::{Changes, FieldId, ModelError, RecordId, SheetId, Workspace};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct Placement {
    pub record: RecordId,
    pub before: Option<RecordId>,
    pub inserted: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct Delta {
    pub fields_changed: bool,
    pub removed: IndexSet<RecordId>,
    pub edited: IndexSet<RecordId>,
    pub placements: Vec<Placement>,
}

#[derive(Debug, Clone)]
pub struct SelectionIndex {
    view: View,
    workspace: Workspace,
    sheet: SheetId,
    fields: Vec<FieldId>,
    criteria: HashSet<FieldId>,
    visible: HashSet<FieldId>,
    ranks: HashMap<RecordId, usize>,
    next_rank: usize,
    rows: Vector<RecordId>,
}

impl SelectionIndex {
    pub(super) fn new(view: &View, workspace: &Workspace, sheet: SheetId) -> Result<Self, ModelError> {
        let mut ranks = HashMap::new();
        let candidates = workspace.rows(sheet)?.enumerate().map(|(position, id)| {
            ranks.insert(id, position);
            id
        });
        let Selection { fields, rows, .. } = view.project(workspace, sheet, candidates, None)?;
        let criteria = view.filter.fields().chain(view.sort.iter().map(|sort| sort.field)).collect();
        let visible = fields.iter().copied().chain(view.group.iter().copied().map(GroupBy::field)).collect();
        let next_rank = ranks.len();
        Ok(Self { view: view.clone(), workspace: workspace.clone(), sheet, fields, criteria, visible, ranks, next_rank, rows: rows.into() })
    }

    // --- [SELECTION]

    pub fn rows(&self) -> impl DoubleEndedIterator<Item = RecordId> + ExactSizeIterator + '_ { self.rows.iter().copied() }

    #[must_use]
    pub fn fields(&self) -> &[FieldId] { &self.fields }

    pub fn selection(&self) -> Result<Selection<'_>, ModelError> {
        let data = &self.workspace;
        let dimensions = self.view.group.iter().copied().map(|group| data.field(self.sheet, group.field()).map(|definition| (group, definition))).collect::<Result<Vec<_>, _>>()?;
        let (rows, groups) = grouped(data, self.rows().map(|id| data.record(id).map(|row| (id, row))), &dimensions)?;
        Ok(Selection { workspace: data, sheet: self.sheet, fields: self.fields.clone(), rows, dimensions: self.view.group.clone(), groups })
    }

    // --- [UPDATES]

    pub fn update(&mut self, workspace: &Workspace, changes: &Changes) -> Result<Delta, ModelError> {
        let previous = self.workspace.revision();
        let current = workspace.revision();
        match (changes.before, changes.after, self.next_rank.checked_add(changes.inserted.len())) {
            _ if previous == current => Ok(Delta::default()),
            (before, after, Some(_)) if (before, after) == (previous, current) && !changes.reordered.contains(&self.sheet) => self.apply(workspace, changes),
            _ => self.rebind(workspace),
        }
    }

    pub fn rebind(&mut self, workspace: &Workspace) -> Result<Delta, ModelError> {
        let next = self.view.live(workspace, self.sheet)?;
        let positions = self.rows().enumerate().map(|(index, id)| (id, index)).collect::<std::collections::HashMap<_, _>>();
        let retained = next.rows().filter_map(|record| positions.get(&record).map(|&former| (record, former)));
        let stable = increasing(retained);
        let selected = next.rows().collect::<HashSet<_>>();
        let removed = self.rows().filter(|id| !selected.contains(id)).collect();
        let placements = next
            .rows()
            .enumerate()
            .rev()
            .filter(|(_, record)| !stable.contains(record))
            .map(|(index, record)| Placement { record, before: next.rows.get(index + 1).copied(), inserted: !positions.contains_key(&record) })
            .collect();
        let edited = next
            .rows()
            .filter(|&record| positions.contains_key(&record) && next.visible.iter().any(|&field| self.workspace.content(record, field).ok() != workspace.content(record, field).ok()))
            .collect();
        let fields_changed = self.fields != next.fields || next.visible.iter().copied().any(|field| self.workspace.output(self.sheet, field).ok() != workspace.output(self.sheet, field).ok());
        *self = next;
        Ok(Delta { fields_changed, removed, edited, placements })
    }

    fn apply(&mut self, workspace: &Workspace, changes: &Changes) -> Result<Delta, ModelError> {
        let binding = self.view.bind_sort(workspace, self.sheet)?;
        let columns = &workspace.sheet(self.sheet)?.fields;
        let mut ranks = self.ranks.clone();
        let mut affected = changes.removed.iter().copied().filter(|id| self.ranks.contains_key(id)).collect::<IndexSet<_>>();
        affected.iter().for_each(|id| {
            ranks.remove(id);
        });
        let inserted = changes.inserted.iter().copied().filter(|&id| workspace.state.record(id).is_some_and(|record| record.sheet == self.sheet));
        let first_rank = self.next_rank;
        let first_inserted = affected.len();
        inserted.enumerate().for_each(|(offset, id)| {
            ranks.insert(id, first_rank + offset);
            affected.insert(id);
        });
        let next_rank = first_rank + (affected.len() - first_inserted);
        self.view.source.is_some().then(|| affected.extend(changes.members.iter().copied().filter(|id| ranks.contains_key(id))));
        let mut edited = IndexSet::new();
        changes.cells.iter().for_each(|(field, ids)| {
            self.criteria.contains(field).then(|| affected.extend(ids.iter().copied().filter(|id| ranks.contains_key(id))));
            self.visible.contains(field).then(|| edited.extend(ids.iter().copied().filter(|id| ranks.contains_key(id))));
        });
        let mut removals = Vec::new();
        let mut additions = Vec::new();
        let mut delta = Delta::default();
        affected.into_iter().try_for_each(|id| {
            let old = self.ranks.contains_key(&id).then(|| position(&self.rows, &self.workspace, &binding, &self.ranks, id).1).flatten();
            let qualifies = ranks.contains_key(&id) && self.view.in_scope(workspace, id) && {
                let row = workspace.record(id)?;
                self.view.filter.candidate_matches(|field| workspace.state.content_from((id, row), (field, &columns[&field])))?
            };
            match (old, qualifies) {
                (Some(index), true) if compare(&binding, (&self.workspace, id), (workspace, id)).is_ne() => {
                    removals.push(index);
                    additions.push((id, Some(index)));
                }
                (Some(index), false) => {
                    removals.push(index);
                    delta.removed.insert(id);
                }
                (None, true) => {
                    edited.shift_remove(&id);
                    additions.push((id, None));
                }
                _ => (),
            }
            Ok::<_, ModelError>(())
        })?;
        let mut rows = self.rows.clone();
        removals.sort_unstable();
        removals.iter().rev().for_each(|&index| {
            rows.remove(index);
        });
        additions.iter().for_each(|&(id, _)| {
            let index = position(&rows, workspace, &binding, &ranks, id).0;
            rows.insert(index, id);
        });
        let mut placed = additions.into_iter().filter_map(|(record, previous)| position(&rows, workspace, &binding, &ranks, record).1.map(|index| (index, record, previous))).collect::<Vec<_>>();
        placed.sort_unstable_by_key(|&(index, ..)| index);
        let stable = increasing(placed.iter().enumerate().filter_map(|(offset, &(index, record, previous))| {
            let previous = previous?;
            let unchanged_before = previous - removals.partition_point(|&removed| removed < previous);
            (unchanged_before == index - offset).then_some((record, previous))
        }));
        delta.placements = placed
            .into_iter()
            .rev()
            .filter(|(_, record, _)| !stable.contains(record))
            .map(|(index, record, previous)| Placement { record, before: rows.get(index + 1).copied(), inserted: previous.is_none() })
            .collect();
        edited.retain(|&id| position(&rows, workspace, &binding, &ranks, id).1.is_some());
        delta.edited = edited;
        self.rows = rows;
        self.ranks = ranks;
        self.next_rank = next_rank;
        self.workspace = workspace.clone();
        Ok(delta)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn position(rows: &Vector<RecordId>, workspace: &Workspace, sort: &[SortColumn<'_>], ranks: &HashMap<RecordId, usize>, id: RecordId) -> (usize, Option<usize>) {
    match rows.binary_search_by(|&row| compare(sort, (workspace, row), (workspace, id)).then_with(|| ranks[&row].cmp(&ranks[&id]))) {
        Ok(index) => (index, Some(index)),
        Err(insertion) => (insertion, None),
    }
}

fn compare(sort: &[SortColumn<'_>], (left, left_id): (&Workspace, RecordId), (right, right_id): (&Workspace, RecordId)) -> Ordering {
    let pair = left.state.record(left_id).zip(right.state.record(right_id));
    pair.and_then(|(left_row, right_row)| {
        sort.iter()
            .map(|column| {
                let bound = (column.spec.field, column.output.field);
                column.compare(left.state.value_from((left_id, left_row), bound), right.state.value_from((right_id, right_row), bound))
            })
            .find(|order| order.is_ne())
    })
    .unwrap_or(Ordering::Equal)
}

fn increasing(positions: impl Iterator<Item = (RecordId, usize)>) -> HashSet<RecordId> {
    let mut tails = Vec::<(usize, usize)>::new();
    let mut entries = Vec::<(RecordId, Option<usize>)>::new();
    positions.for_each(|(new, old)| {
        let place = tails.partition_point(|&(position, _)| position < old);
        let previous = place.checked_sub(1).map(|position| tails[position].1);
        let current = (old, entries.len());
        entries.push((new, previous));
        match tails.get_mut(place) {
            Some(tail) => *tail = current,
            None => tails.push(current),
        }
    });
    iter::successors(tails.last().map(|&(_, last)| last), |&index| entries[index].1).map(|index| entries[index].0).collect()
}
