use core::{iter, mem};
use std::collections::HashSet;

use formualizer_common::LiteralValue;
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, Itertools as _};

use super::calculation::Schema;
use super::{Content, Record, State};
use crate::views::{Input, ordered};
use crate::{Field, FieldId, Link, ModelError, RecordId, Relation};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Traversal<'schema> {
    schema: &'schema Schema,
    current: IndexSet<RecordId>,
    next: IndexSet<RecordId>,
}

impl<'schema> Traversal<'schema> {
    pub(super) fn new(schema: &'schema Schema) -> Self { Self { schema, current: IndexSet::new(), next: IndexSet::new() } }

    fn walk(&mut self, state: &State, rows: impl IntoIterator<Item = RecordId>, path: &[Link]) -> &IndexSet<RecordId> {
        self.current.clear();
        let remaining = match path {
            [] => {
                self.current.extend(rows);
                path
            }
            [first, rest @ ..] => {
                state.extend_hop(rows.into_iter(), *first, self.schema, &mut self.current);
                rest
            }
        };
        remaining.iter().try_for_each(|&link| {
            (!self.current.is_empty()).then_some(())?;
            self.next.clear();
            state.extend_hop(self.current.iter().copied(), link, self.schema, &mut self.next);
            mem::swap(&mut self.current, &mut self.next);
            Some(())
        });
        &self.current
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Link {
    pub(super) const fn inverse(self) -> Self {
        match self {
            Self::Forward(id) => Self::Reverse(id),
            Self::Reverse(id) => Self::Forward(id),
            Self::Match { from, to } => Self::Match { from: to, to: from },
        }
    }
}

impl State {
    pub(crate) fn record(&self, id: RecordId) -> Option<&Record> { self.records.get(&id).map(AsRef::as_ref) }

    pub(crate) fn content_from<'state>(&'state self, row: (RecordId, &'state Record), field: (FieldId, &Field)) -> Content<'state> {
        match field.1.kind.link() {
            Some(_) => Content::Links(row.1.links.get(&field.0).map_or(&[], Vec::as_slice)),
            None => Content::Value(self.value_from(row, field)),
        }
    }

    pub(crate) fn value_from<'state>(&'state self, row: (RecordId, &'state Record), field: (FieldId, &Field)) -> &'state LiteralValue { self.present_from(row, field).unwrap_or(&LiteralValue::Empty) }

    pub(super) fn present_from<'state>(&'state self, (row, record): (RecordId, &'state Record), (id, field): (FieldId, &Field)) -> Option<&'state LiteralValue> {
        field.kind.computed().then_some((row, id)).map_or_else(|| record.values.get(&id), |key| self.computed.get(&key).map(AsRef::as_ref))
    }

    pub(super) fn value(&self, record: RecordId, field: FieldId) -> &LiteralValue {
        self.computed.get(&(record, field)).map(AsRef::as_ref).or_else(|| self.records.get(&record)?.values.get(&field)).unwrap_or(&LiteralValue::Empty)
    }

    pub(super) fn column(&self, rows: &[RecordId], field: FieldId) -> LiteralValue { LiteralValue::Array(rows.iter().map(|&row| vec![self.value(row, field).clone()]).collect()) }

    // --- [TRAVERSAL]

    pub(super) fn related_rows<'state>(&'state self, origin: RecordId, relation: &'state Relation, traversal: &'state mut Traversal<'_>) -> impl Iterator<Item = RecordId> + use<'state> {
        let schema: &'state Schema = traversal.schema;
        let rows = match relation.via.as_slice() {
            [] => Either::Left(iter::once(origin)),
            [link] if !matches!(link, Link::Match { to, .. } if !self.keys.contains_key(to)) => Either::Right(Either::Left(self.neighbors(origin, *link))),
            path => Either::Right(Either::Right(traversal.walk(self, [origin], path).iter().copied())),
        };
        let filter = &relation.filter;
        let select = move |row: (RecordId, &'state Record), origins: &IndexMap<FieldId, Content<'state>>| {
            filter.matches(|input| match input {
                Input::Candidate(field) => self.content_from(row, (field, schema.known(field))),
                Input::Origin(field) => origins[&field],
            })
        };
        match relation.sort.as_slice() {
            [] if filter.is_unrestricted() => Either::Left(rows),
            sort => {
                let sort = sort.iter().copied().map(|spec| spec.bind(schema.output(schema.known(spec.field)))).collect::<Vec<_>>();
                let origins = filter.origin_fields().map(|field| (field, self.content_from((origin, &self.records[&origin]), (field, schema.known(field))))).collect::<IndexMap<_, _>>();
                let rows = rows.map(move |row| (row, self.records[&row].as_ref())).filter(move |&row| select(row, &origins));
                Either::Right(ordered(rows, &sort, move |row, column| self.value_from(row, column)).map(|(row, _)| row))
            }
        }
    }

    pub(super) fn extend_reachable(&self, rows: impl IntoIterator<Item = RecordId>, path: &[Link], traversal: &mut Traversal<'_>, output: &mut IndexSet<RecordId>) {
        match path {
            [] => output.extend(rows),
            [link] => self.extend_hop(rows.into_iter(), *link, traversal.schema, output),
            _ => output.extend(traversal.walk(self, rows, path).iter().copied()),
        }
    }

    fn neighbors(&self, row: RecordId, link: Link) -> impl Iterator<Item = RecordId> + '_ {
        match link {
            Link::Forward(id) => Either::Left(self.records.get(&row).and_then(|record| record.links.get(&id)).into_iter().flatten()),
            Link::Reverse(id) => Either::Right(self.incoming.get(&row).and_then(|fields| fields.get(&id)).into_iter().flatten()),
            Link::Match { from, to } => Either::Right(self.key(row, from).and_then(|value| self.keys.get(&to)?.get(value)).into_iter().flatten()),
        }
        .copied()
    }

    fn key(&self, row: RecordId, field: FieldId) -> Option<&LiteralValue> { self.records.get(&row)?.values.get(&field) }

    fn extend_hop(&self, rows: impl Iterator<Item = RecordId>, link: Link, schema: &Schema, output: &mut IndexSet<RecordId>) {
        match link {
            Link::Match { from, to } => {
                let values = rows.filter_map(|row| self.key(row, from));
                match self.keys.get(&to) {
                    Some(index) => output.extend(values.unique().filter_map(|value| index.get(value)).flatten().copied()),
                    None => self.scan_keys(values, to, schema, output),
                }
            }
            Link::Forward(_) | Link::Reverse(_) => output.extend(rows.flat_map(|row| self.neighbors(row, link))),
        }
    }

    fn scan_keys<'state>(&'state self, values: impl Iterator<Item = &'state LiteralValue>, field: FieldId, schema: &Schema, output: &mut IndexSet<RecordId>) {
        let mut matching = values.map(|key| (key, Vec::new())).collect::<IndexMap<_, _>>();
        (!matching.is_empty()).then(|| {
            self.rows[&schema.fields[&field]].iter().copied().for_each(|row| {
                self.key(row, field).and_then(|key| matching.get_mut(key)).into_iter().for_each(|group| group.push(row));
            });
            output.extend(matching.into_values().flat_map(|mut group| {
                group.sort_unstable();
                group
            }));
        });
    }

    // --- [INDEXES]

    pub(super) fn detach(&mut self, id: RecordId, field: FieldId, record: &Record, next: Option<&Record>) {
        removed_links(record, field, next).for_each(|target| {
            let empty = self.incoming.get_mut(&target).is_some_and(|fields| {
                let unused = fields.get_mut(&field).is_some_and(|sources| {
                    sources.remove(&id);
                    sources.is_empty()
                });
                unused.then(|| fields.remove(&field));
                fields.is_empty()
            });
            empty.then(|| self.incoming.remove(&target));
        });
        record.values.get(&field).zip(self.keys.get_mut(&field)).into_iter().for_each(|(value, keys)| {
            let empty = keys.get_mut(value).is_some_and(|rows| {
                rows.remove(&id);
                rows.is_empty()
            });
            empty.then(|| keys.remove(value));
        });
    }

    pub(super) fn attach(&mut self, id: RecordId, field: FieldId, definition: &Field, previous: Option<&Record>) -> Result<(), ModelError> {
        let record = &self.records[&id];
        match definition.kind.link() {
            Some((sheet, _)) => removed_links(record, field, previous).try_for_each(|target| {
                let linked = self.records.get(&target).ok_or(ModelError::MissingRecord(target))?;
                (linked.sheet == sheet).ok_or(ModelError::WrongSheet { record: target, sheet, actual: linked.sheet })?;
                self.incoming.entry(target).or_default().entry(field).or_default().insert(id);
                Ok(())
            }),
            None => self.keys.get_mut(&field).zip(record.values.get(&field)).into_iter().try_for_each(|(keys, value)| {
                let rows = keys.entry(value.clone()).or_default();
                match (definition.unique, rows.get_min()) {
                    (true, Some(&first)) => Err(ModelError::Conflict { field, first, second: id }),
                    _ => {
                        rows.insert(id);
                        Ok(())
                    }
                }
            }),
        }
    }
}

fn removed_links<'record>(record: &'record Record, field: FieldId, replacement: Option<&'record Record>) -> impl Iterator<Item = RecordId> + 'record {
    let old = record.links.get(&field).map_or(&[][..], Vec::as_slice);
    let new = replacement.and_then(|row| row.links.get(&field)).map_or(&[][..], Vec::as_slice);
    let retained = match (old, new) {
        ([_, _, ..], [_, _, ..]) => Some(new.iter().copied().collect::<HashSet<_>>()),
        _ => None,
    };
    old.iter().copied().filter(move |id| !retained.as_ref().map_or_else(|| new.contains(id), |members| members.contains(id)))
}
