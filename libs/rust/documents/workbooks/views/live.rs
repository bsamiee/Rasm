use core::cmp::Ordering;
use core::iter;
use std::collections::HashSet;

use imbl::{HashMap, Vector};
use indexmap::IndexSet;
use serde::Serialize;

use super::{GroupBy, Input, Selection, SortColumn, View};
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
    pub(super) fn new(view: &View, workspace: &Workspace, sheet: SheetId, fields: Vec<FieldId>, rows: Vector<RecordId>, ranks: HashMap<RecordId, usize>) -> Self {
        let criteria = view.filter.fields().chain(view.sort.iter().map(|sort| sort.field)).collect();
        let visible = fields.iter().copied().chain(view.group.iter().copied().map(GroupBy::field)).collect();
        let next_rank = ranks.len();
        Self { view: view.clone(), workspace: workspace.clone(), sheet, fields, criteria, visible, ranks, next_rank, rows }
    }

    // --- [SELECTION]

    pub fn rows(&self) -> impl DoubleEndedIterator<Item = RecordId> + ExactSizeIterator + '_ { self.rows.iter().copied() }

    #[must_use]
    pub fn fields(&self) -> &[FieldId] { &self.fields }

    pub fn selection(&self) -> Result<Selection<'_>, ModelError> { self.view.selection(&self.workspace, self.sheet, self.fields.clone(), self.rows().collect()) }

    // --- [UPDATES]

    pub fn update(&mut self, workspace: &Workspace, changes: &Changes) -> Result<Delta, ModelError> {
        let previous = self.workspace.revision;
        let current = workspace.revision;
        match (changes.before, changes.after, self.next_rank.checked_add(changes.inserted.len())) {
            _ if previous == current => Ok(Delta::default()),
            (before, after, Some(_)) if (before, after) == (previous, current) && !changes.reordered.contains(&self.sheet) => self.apply(workspace, changes),
            _ => self.rebind(workspace),
        }
    }

    pub fn rebind(&mut self, workspace: &Workspace) -> Result<Delta, ModelError> {
        let next = self.view.live(workspace, self.sheet)?;
        let previous = self.rows().collect::<IndexSet<_>>();
        let selected = next.rows().collect::<IndexSet<_>>();
        let removed = previous.difference(&selected).copied().collect();
        let placements = placements(&next.rows, selected.iter().enumerate().map(|(index, &record)| (index, record, previous.get_index_of(&record))), None);
        let edited =
            selected.intersection(&previous).copied().filter(|&record| next.visible.iter().any(|&field| self.workspace.content(record, field).ok() != workspace.content(record, field).ok())).collect();
        let fields_changed = self.fields != next.fields || next.visible.iter().copied().any(|field| self.workspace.output(self.sheet, field).ok() != workspace.output(self.sheet, field).ok());
        *self = next;
        Ok(Delta { fields_changed, removed, edited, placements })
    }

    fn apply(&mut self, workspace: &Workspace, changes: &Changes) -> Result<Delta, ModelError> {
        let binding = self.view.bind_sort(workspace, self.sheet)?;
        let columns = &workspace.sheet(self.sheet)?.fields;
        let mut ranks = self.ranks.clone();
        let mut affected = changes.removed.iter().copied().filter(|id| ranks.remove(id).is_some()).collect::<IndexSet<_>>();
        let inserted = changes.inserted.iter().copied().filter(|&id| workspace.state.record(id).is_some_and(|record| record.sheet == self.sheet));
        let mut available = self.next_rank..;
        inserted.zip(&mut available).for_each(|(id, rank)| {
            ranks.insert(id, rank);
            affected.insert(id);
        });
        self.view.source.is_some().then(|| affected.extend(changes.members.iter().copied().filter(|id| ranks.contains_key(id))));
        let mut edited = IndexSet::new();
        changes.cells.iter().for_each(|(field, ids)| {
            self.criteria.contains(field).then(|| affected.extend(ids.iter().copied().filter(|id| ranks.contains_key(id))));
            self.visible.contains(field).then(|| edited.extend(ids.iter().copied().filter(|id| ranks.contains_key(id))));
        });
        let order = |data: &Workspace, tie_break: &HashMap<RecordId, usize>, left: RecordId, right: RecordId| {
            compare(&binding, (data, left), (data, right)).then_with(|| tie_break[&left].cmp(&tie_break[&right]))
        };
        let position = |rows: &Vector<RecordId>, data: &Workspace, tie_break: &HashMap<RecordId, usize>, id| rows.binary_search_by(|&row| order(data, tie_break, row, id)).ok();
        let mut removals = Vec::new();
        let mut additions = Vec::new();
        let mut delta = Delta::default();
        affected.into_iter().try_for_each(|id| {
            let old = self.ranks.get(&id).and_then(|_| position(&self.rows, &self.workspace, &self.ranks, id));
            let qualifies = ranks.contains_key(&id) && self.view.in_scope(workspace, id) && {
                let row = workspace.record(id)?;
                self.view.filter.try_matches(|input| match input {
                    Input::Candidate(field) => Ok(workspace.state.content_from((id, row), (field, &columns[&field]))),
                    Input::Origin(field) => Err(ModelError::Field { field, reason: crate::FieldViolation::OriginRequired }),
                })?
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
        additions.sort_unstable_by(|&(left, _), &(right, _)| order(workspace, &ranks, left, right));
        let placed = additions
            .into_iter()
            .map(|(record, previous)| {
                let index = rows.binary_search_by(|&row| order(workspace, &ranks, row, record)).unwrap_or_else(core::convert::identity);
                rows.insert(index, record);
                (index, record, previous)
            })
            .collect::<Vec<_>>();
        delta.placements = placements(&rows, placed.iter().copied(), Some(&removals));
        edited.retain(|&id| position(&rows, workspace, &ranks, id).is_some());
        delta.edited = edited;
        self.rows = rows;
        self.ranks = ranks;
        self.next_rank = available.start;
        self.workspace = workspace.clone();
        Ok(delta)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

fn placements(rows: &Vector<RecordId>, candidates: impl DoubleEndedIterator<Item = (usize, RecordId, Option<usize>)> + Clone, removals: Option<&[usize]>) -> Vec<Placement> {
    let positions = candidates.clone().enumerate().filter_map(|(offset, (index, record, previous))| {
        let previous = previous?;
        let eligible = removals.is_none_or(|removed| previous - removed.partition_point(|&old| old < previous) == index - offset);
        eligible.then_some((record, previous))
    });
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
    let stable = iter::successors(tails.last().map(|&(_, last)| last), |&index| entries[index].1).map(|index| entries[index].0).collect::<HashSet<_>>();
    candidates
        .rev()
        .filter(|(_, record, _)| !stable.contains(record))
        .map(|(index, record, previous)| Placement { record, before: rows.get(index + 1).copied(), inserted: previous.is_none() })
        .collect()
}
