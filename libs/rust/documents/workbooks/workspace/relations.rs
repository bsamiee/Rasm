use core::{iter, mem};
use std::collections::HashSet;

use formualizer_common::LiteralValue;
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, Itertools};

use super::calculation::Schema;
use super::{Record, State};
use crate::views::{Filter, Input, ordered};
use crate::{Field, FieldId, FieldKind, Link, ModelError, RecordId, Relation, SheetId};

// --- [BINDING] -------------------------------------------------------------------------

impl Link {
    pub(super) fn inverse(self) -> Self {
        match self {
            Self::Forward(id) => Self::Reverse(id),
            Self::Reverse(id) => Self::Forward(id),
            Self::Match { from, to } => Self::Match { from: to, to: from },
        }
    }
}

impl Schema {
    pub(super) fn resolve(&self, sheet: SheetId, relation: &Relation, mut watch: impl FnMut(FieldId, usize)) -> Result<SheetId, ModelError> {
        let target = relation.via.iter().enumerate().try_fold(sheet, |current, (depth, &link)| {
            match link {
                Link::Forward(id) => {
                    watch(id, depth);
                    match self.field(current, id)?.kind {
                        FieldKind::Link { sheet, .. } => Ok(sheet),
                        _ => Err(ModelError::ExpectedLink(id)),
                    }
                }
                Link::Reverse(id) => {
                    watch(id, depth + 1);
                    match self.definition(id)?.kind {
                        FieldKind::Link { sheet, .. } if sheet == current => Ok(self.fields[&id]),
                        FieldKind::Link { .. } => Err(ModelError::WrongField { sheet: current, field: id }),
                        _ => Err(ModelError::ExpectedLink(id)),
                    }
                }
                Link::Match { from, to } => {
                    let source = &self.scalar(current, from)?.kind;
                    let target = &self.definition(to)?.kind;
                    let textual = |kind: &FieldKind| matches!(kind, FieldKind::Text | FieldKind::Select(_));
                    let compatible = mem::discriminant(source) == mem::discriminant(target) || textual(source) && textual(target);
                    (compatible && !source.computed() && !matches!(source, FieldKind::MultiSelect(_))).then_some(()).ok_or(ModelError::Keys { from, to })?;
                    watch(from, depth);
                    watch(to, depth + 1);
                    Ok(self.fields[&to])
                }
            }
        })?;
        relation.filter.validate(|input| {
            let (scope, field, depth) = match input {
                Input::Candidate(field) => (target, field, relation.via.len()),
                Input::Origin(field) => (sheet, field, 0),
            };
            watch(field, depth);
            self.field(scope, field)
        })?;
        relation.sort.iter().try_for_each(|sort| {
            self.scalar(target, sort.field)?;
            watch(sort.field, relation.via.len());
            Ok::<_, ModelError>(())
        })?;
        Ok(target)
    }
}

// --- [TRAVERSAL] -----------------------------------------------------------------------

pub(super) struct Traversal<'schema> {
    schema: &'schema Schema,
    current: IndexSet<RecordId>,
    next: IndexSet<RecordId>,
}

impl<'schema> Traversal<'schema> {
    pub(super) fn new(schema: &'schema Schema) -> Self { Self { schema, current: IndexSet::new(), next: IndexSet::new() } }

    fn walk(&mut self, state: &State, rows: impl IntoIterator<Item = RecordId>, path: &[Link]) -> &IndexSet<RecordId> {
        self.current.clear();
        let mut remaining = match path {
            [] => {
                self.current.extend(rows);
                path
            }
            [first, rest @ ..] => {
                state.extend_hop(rows.into_iter(), *first, self.schema, &mut self.current);
                rest
            }
        };
        while let [link, rest @ ..] = remaining && !self.current.is_empty() {
            self.next.clear();
            state.extend_hop(self.current.iter().copied(), *link, self.schema, &mut self.next);
            mem::swap(&mut self.current, &mut self.next);
            remaining = rest;
        }
        &self.current
    }
}

impl State {
    pub(super) fn related(&self, row: RecordId, relation: &Relation, schema: &Schema) -> Vec<RecordId> {
        self.related_rows(row, relation, &mut Traversal::new(schema)).collect()
    }

    pub(super) fn related_rows<'state>(&'state self, row: RecordId, relation: &'state Relation, traversal: &'state mut Traversal<'_>) -> impl Iterator<Item = RecordId> + use<'state> {
        let schema: &'state Schema = traversal.schema;
        let rows = match relation.via.as_slice() {
            [] => Either::Left(iter::once(row)),
            [link] if !matches!(link, Link::Match { to, .. } if !self.keys.contains_key(to)) => Either::Right(Either::Left(self.neighbors(row, *link))),
            path => Either::Right(Either::Right(traversal.walk(self, [row], path).iter().copied())),
        };
        match (&relation.filter, relation.sort.as_slice()) {
            (Filter::All(filters), []) if filters.is_empty() => Either::Left(rows),
            (filter, sort) => {
                let sort = sort.iter().copied().map(|sort| sort.bind(schema.known(sort.field))).collect::<Vec<_>>();
                let mut fields = filter.origin_fields();
                let origins = fields.next().map_or_else(IndexMap::new, |first| {
                    let record: &Record = &self.records[&row];
                    iter::once(first).chain(fields).map(|field| (field, self.content_from((row, record), (field, schema.known(field))))).collect::<IndexMap<_, _>>()
                });
                let rows = rows.map(move |row| {
                    let record: &Record = &self.records[&row];
                    (row, record)
                }).filter(move |&row| {
                    filter.matches(|input| match input {
                        Input::Candidate(field) => self.content_from(row, (field, schema.known(field))),
                        Input::Origin(field) => origins[&field],
                    })
                });
                Either::Right(ordered(rows, &sort, move |row, column| self.value_from(row, column)).map(|(row, _)| row))
            }
        }
    }

    pub(super) fn extend_reachable(
        &self, rows: impl IntoIterator<Item = RecordId>, path: &[Link], traversal: &mut Traversal<'_>, output: &mut IndexSet<RecordId>,
    ) {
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

    fn key(&self, row: RecordId, field: FieldId) -> Option<&LiteralValue> {
        self.records.get(&row)?.values.get(&field)
    }

    fn extend_hop(&self, rows: impl Iterator<Item = RecordId>, link: Link, schema: &Schema, output: &mut IndexSet<RecordId>) {
        match link {
            Link::Match { from, to } => {
                let values = rows.filter_map(|row| self.key(row, from));
                match self.keys.get(&to) {
                    Some(index) => output.extend(values.unique().filter_map(|value| index.get(value)).flatten().copied()),
                    None => {
                        let mut matching = values.map(|key| (key, Vec::new())).collect::<IndexMap<_, _>>();
                        (!matching.is_empty()).then(|| {
                            self.rows[&schema.fields[&to]].iter().copied().for_each(|row| {
                                self.key(row, to).and_then(|key| matching.get_mut(key)).into_iter().for_each(|group| group.push(row));
                            });
                            output.extend(matching.into_values().flat_map(|mut group| {
                                group.sort_unstable();
                                group
                            }));
                        });
                    }
                }
            }
            _ => output.extend(rows.flat_map(|row| self.neighbors(row, link))),
        }
    }
}

// --- [INDEXES] -------------------------------------------------------------------------

fn removed_links<'record>(record: &'record Record, field: FieldId, replacement: Option<&'record Record>) -> impl Iterator<Item = RecordId> + 'record {
    let old = record.links.get(&field).map_or(&[][..], Vec::as_slice);
    let new = replacement.and_then(|row| row.links.get(&field)).map_or(&[][..], Vec::as_slice);
    let retained = match (old, new) {
        ([_, _, ..], [_, _, ..]) => Some(new.iter().copied().collect::<HashSet<_>>()),
        _ => None,
    };
    old.iter().copied().filter(move |id| !retained.as_ref().map_or_else(|| new.contains(id), |members| members.contains(id)))
}

impl State {
    pub(super) fn detach(&mut self, id: RecordId, field: FieldId, record: &Record, next: Option<&Record>) {
        for target in removed_links(record, field, next) {
            let Some(fields) = self.incoming.get_mut(&target) else { continue };
            let Some(sources) = fields.get_mut(&field) else { continue };
            sources.remove(&id);
            sources.is_empty().then(|| fields.remove(&field));
            fields.is_empty().then(|| self.incoming.remove(&target));
        }
        let Some(value) = record.values.get(&field) else { return };
        let Some(keys) = self.keys.get_mut(&field) else { return };
        let Some(matches) = keys.get_mut(value) else { return };
        matches.remove(&id);
        matches.is_empty().then(|| keys.remove(value));
    }

    pub(super) fn attach(&mut self, id: RecordId, field: FieldId, definition: &Field, previous: Option<&Record>) -> Result<(), ModelError> {
        let record = &self.records[&id];
        match &definition.kind {
            FieldKind::Link { sheet, .. } => removed_links(record, field, previous).try_for_each(|target| {
                let linked = self.records.get(&target).ok_or(ModelError::MissingRecord(target))?;
                (linked.sheet == *sheet).then_some(()).ok_or(ModelError::WrongSheet { record: target, sheet: *sheet })?;
                self.incoming.entry(target).or_default().entry(field).or_default().insert(id);
                Ok(())
            }),
            _ => {
                let Some((keys, value)) = self.keys.get_mut(&field).zip(record.values.get(&field)) else { return Ok(()) };
                let rows = keys.entry(value.clone()).or_default();
                match (definition.unique, rows.get_min()) {
                    (true, Some(&first)) => Err(ModelError::Conflict { field, first, second: id }),
                    _ => {
                        rows.insert(id);
                        Ok(())
                    }
                }
            }
        }
    }
}
