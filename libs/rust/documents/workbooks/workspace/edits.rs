use std::sync::Arc;

use formualizer_common::LiteralValue;
use indexmap::map::Entry;
use indexmap::{IndexMap, IndexSet};
use itertools::Itertools;

use super::calculation::Schema;
use super::{Changes, Record, State, Workspace};
use crate::formulas::Evaluation;
use crate::{FieldId, FieldKind, ModelError, RecordId, SheetId};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
struct Pending {
    record: Record,
    touched: Option<IndexSet<FieldId>>,
}

impl Pending {
    fn normalize(&mut self, id: RecordId, schema: &Schema, deleted: &IndexSet<RecordId>) -> Result<(), ModelError> {
        let Record { sheet, values, links } = &mut self.record;
        let table = schema.sheet(*sheet)?;
        let definition = |field| table.fields.get(&field).ok_or(ModelError::WrongField { sheet: *sheet, field });
        let scalar = |field, value: &mut LiteralValue| {
            let spec = definition(field)?.scalar(field)?;
            (!spec.kind.computed()).ok_or(ModelError::Field { field, reason: crate::FieldViolation::Computed })?;
            let input = core::mem::replace(value, LiteralValue::Empty);
            *value = spec.kind.normalized(input).ok_or(ModelError::Cell { record: id, field, reason: crate::CellViolation::Invalid })?;
            (!spec.required || !matches!(value, LiteralValue::Empty)).ok_or(ModelError::Cell { record: id, field, reason: crate::CellViolation::Required })
        };
        let relation = |field, targets: &mut Vec<RecordId>| {
            let spec = definition(field)?;
            let (_, many) = spec.kind.link().ok_or(ModelError::Field { field, reason: crate::FieldViolation::ExpectedLink })?;
            targets.retain(|target| !deleted.contains(target));
            (many || targets.len() <= 1).ok_or(ModelError::Cell { record: id, field, reason: crate::CellViolation::Cardinality })?;
            (targets.len() <= 1 || Itertools::all_unique(&mut targets.iter())).ok_or(ModelError::Cell { record: id, field, reason: crate::CellViolation::RepeatedLink })?;
            (!spec.required || !targets.is_empty()).ok_or(ModelError::Cell { record: id, field, reason: crate::CellViolation::Required })
        };
        match &self.touched {
            Some(fields) => fields.iter().try_for_each(|&field| {
                values.get_mut(&field).map(|value| scalar(field, value)).transpose()?;
                links.get_mut(&field).map(|targets| relation(field, targets)).transpose()?;
                matches!(values.get(&field), Some(LiteralValue::Empty)).then(|| values.shift_remove(&field));
                links.get(&field).is_some_and(Vec::is_empty).then(|| links.shift_remove(&field));
                Ok(())
            }),
            None => {
                values.iter_mut().try_for_each(|(&field, value)| scalar(field, value))?;
                links.iter_mut().try_for_each(|(&field, targets)| relation(field, targets))?;
                values.retain(|_, value| !matches!(value, LiteralValue::Empty));
                links.retain(|_, targets| !targets.is_empty());
                schema
                    .required(*sheet)
                    .try_for_each(|field| (values.contains_key(&field) || links.contains_key(&field)).ok_or(ModelError::Cell { record: id, field, reason: crate::CellViolation::Required }))
            }
        }
    }
}

#[derive(Debug)]
pub struct Edit<'workspace> {
    pub(super) before: &'workspace Workspace,
    pending: IndexMap<RecordId, Option<Pending>>,
    positions: Vec<(RecordId, usize)>,
}

impl<'workspace> Edit<'workspace> {
    pub(super) fn new(before: &'workspace Workspace) -> Self { Self { before, pending: IndexMap::new(), positions: Vec::new() } }

    // --- [RECORDS]

    pub fn record(&self, id: RecordId) -> Result<&Record, ModelError> { self.find(id).ok_or(ModelError::MissingRecord(id)) }

    pub(crate) fn find(&self, id: RecordId) -> Option<&Record> { self.pending.get(&id).map_or_else(|| self.before.state.record(id), |current| current.as_ref().map(|pending| &pending.record)) }

    fn row(&mut self, id: RecordId, fields: impl IntoIterator<Item = FieldId>) -> Result<&mut Record, ModelError> {
        let pending = match self.pending.entry(id) {
            Entry::Occupied(entry) => entry.into_mut(),
            Entry::Vacant(entry) => entry.insert(Some(Pending { record: self.before.record(id)?.clone(), touched: Some(IndexSet::new()) })),
        }
        .as_mut()
        .ok_or(ModelError::MissingRecord(id))?;
        let mut fields = fields.into_iter();
        pending.touched.iter_mut().for_each(|touched| touched.extend(&mut fields));
        Ok(&mut pending.record)
    }

    pub fn insert(&mut self, sheet: SheetId, id: RecordId, values: impl IntoIterator<Item = (FieldId, LiteralValue)>) -> Result<(), ModelError> {
        self.create(id, Record::new(sheet, distinct(values)?))
    }

    pub fn merge(&mut self, id: RecordId, mut patch: Record) -> Result<(), ModelError> {
        match self.record(id) {
            Ok(record) if record.sheet != patch.sheet => Err(ModelError::WrongSheet { record: id, sheet: patch.sheet, actual: record.sheet }),
            Ok(current) => {
                patch.values.retain(|field, value| current.values.get(field) != Some(value));
                patch.links.retain(|field, links| current.links.get(field) != Some(links));
                (!patch.values.is_empty() || !patch.links.is_empty())
                    .then(|| {
                        let record = self.row(id, patch.fields())?;
                        record.values.extend(patch.values);
                        record.links.extend(patch.links);
                        Ok::<(), ModelError>(())
                    })
                    .transpose()?;
                Ok(())
            }
            Err(_) => self.create(id, patch),
        }
    }

    pub(super) fn create(&mut self, id: RecordId, mut record: Record) -> Result<(), ModelError> {
        self.before.sheet(record.sheet)?;
        self.before.schema.defaults(record.sheet).for_each(|(field, value)| {
            record.values.entry(field).or_insert_with(|| value.clone());
        });
        self.restore(id, record)
    }

    pub(super) fn restore(&mut self, id: RecordId, record: Record) -> Result<(), ModelError> {
        match self.pending.entry(id) {
            Entry::Vacant(entry) if !self.before.state.records.contains_key(&id) => {
                entry.insert(Some(Pending { record, touched: None }));
                Ok(())
            }
            _ => Err(ModelError::DuplicateRecord { record: id, sheet: record.sheet }),
        }
    }

    pub fn move_to(&mut self, record: RecordId, index: usize) -> Result<(), ModelError> {
        self.record(record)?;
        self.positions.push((record, index));
        Ok(())
    }

    pub fn remove(&mut self, record: RecordId) -> Result<(), ModelError> {
        self.record(record)?;
        self.pending.insert(record, None);
        self.positions.retain(|&(id, _)| id != record);
        Ok(())
    }

    // --- [CELLS]

    pub fn set(&mut self, record: RecordId, field: FieldId, value: LiteralValue) -> Result<(), ModelError> {
        match self.record(record)?.values.get(&field) {
            Some(current) if current == &value => Ok(()),
            _ => self.row(record, [field]).map(|row| drop(row.values.insert(field, value))),
        }
    }

    pub fn set_links(&mut self, record: RecordId, field: FieldId, targets: impl IntoIterator<Item = RecordId>) -> Result<(), ModelError> {
        let current = self.record(record)?;
        let targets = targets.into_iter().collect();
        match current.links.get(&field) {
            Some(existing) if existing == &targets => Ok(()),
            _ => self.row(record, [field]).map(|row| drop(row.links.insert(field, targets))),
        }
    }

    pub fn link(&mut self, record: RecordId, field: FieldId, target: RecordId) -> Result<(), ModelError> {
        match self.record(record)?.links.get(&field) {
            Some(targets) if targets.contains(&target) => Ok(()),
            _ => self.row(record, [field]).map(|row| row.links.entry(field).or_default().push(target)),
        }
    }

    pub fn unlink(&mut self, record: RecordId, field: FieldId, target: RecordId) -> Result<(), ModelError> {
        match self.record(record)?.links.get(&field) {
            Some(targets) if !targets.contains(&target) => Ok(()),
            _ => self.row(record, [field]).map(|row| row.links.entry(field).or_default().retain(|&id| id != target)),
        }
    }
}

impl Edit<'_> {
    pub(super) fn finish(mut self, evaluation: &Evaluation) -> Result<(State, Changes), ModelError> {
        let workspace = self.before;
        let before = &workspace.state;
        let schema = &workspace.schema;
        let mut changes = Changes::default();
        let deleted = self.pending.iter().filter_map(|(&id, row)| row.is_none().then_some(id)).collect::<IndexSet<_>>();
        deleted
            .iter()
            .filter_map(|id| before.incoming.get(id))
            .flatten()
            .try_for_each(|(&field, sources)| sources.iter().filter(|&id| !deleted.contains(id)).try_for_each(|&id| self.row(id, [field]).map(|_| ())))?;
        let mut state = before.clone();
        let mut shortened = IndexSet::new();
        self.pending.into_iter().try_for_each(|(id, next)| {
            let previous = before.record(id);
            let mut publish = |field, replacement: Option<&Record>| {
                changes.cells.entry(field).or_default().insert(id);
                previous.filter(|old| schema.indexed.contains(&field) || old.links.contains_key(&field)).into_iter().for_each(|old| state.detach(id, field, old, replacement));
            };
            match (previous, next) {
                (Some(record), None) => {
                    record.fields().for_each(|field| publish(field, None));
                    changes.removed.insert(id);
                    shortened.insert(record.sheet);
                    state.records.remove(&id);
                    state.members.remove(&id).is_some().then(|| changes.members.insert(id));
                    schema.calculated(record.sheet).for_each(|field| drop(state.computed.remove(&(id, field))));
                }
                (old, Some(mut pending)) => {
                    pending.normalize(id, schema, &deleted)?;
                    let Pending { record, touched } = pending;
                    let modified = record.publish(old, touched, &mut publish);
                    old.is_none().then(|| {
                        state.rows.entry(record.sheet).or_default().push_back(id);
                        changes.inserted.insert(id);
                    });
                    modified.then(|| state.records.insert(id, Arc::new(record)));
                }
                (None, None) => (),
            }
            Ok::<(), ModelError>(())
        })?;
        shortened.into_iter().for_each(|sheet| {
            state.rows.entry(sheet).or_default().retain(|id| !changes.removed.contains(id));
        });
        let mut original = IndexMap::new();
        self.positions.into_iter().try_for_each(|(id, index)| {
            let sheet = state.records[&id].sheet;
            let rows = state.rows.entry(sheet).or_default();
            let position = rows.iter().position(|&row| row == id).ok_or(ModelError::MissingRecord(id))?;
            (index < rows.len()).ok_or(ModelError::Position { sheet, index })?;
            (position != index).then(|| {
                original.entry(sheet).or_insert_with(|| rows.clone());
                rows.remove(position);
                rows.insert(index, id);
            });
            Ok::<(), ModelError>(())
        })?;
        changes.reordered.extend(original.into_iter().filter_map(|(sheet, rows)| (rows != state.rows[&sheet]).then_some(sheet)));
        changes
            .cells
            .iter()
            .map(|(&field, rows)| (field, rows, schema.known(field)))
            .filter(|(field, _, definition)| schema.indexed.contains(field) || matches!(definition.kind, FieldKind::Link { .. }))
            .try_for_each(|(field, rows, definition)| rows.difference(&changes.removed).try_for_each(|&id| state.attach(id, field, definition, before.record(id))))?;
        schema.calculate(before, &mut state, &mut changes, evaluation, evaluation.date_system != before.evaluation.date_system);
        state.evaluation = *evaluation;
        Ok((state, changes))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn distinct(values: impl IntoIterator<Item = (FieldId, LiteralValue)>) -> Result<IndexMap<FieldId, LiteralValue>, ModelError> {
    let mut supplied = IndexMap::new();
    values.into_iter().try_for_each(|(field, value)| supplied.insert(field, value).is_none().ok_or(ModelError::Field { field, reason: crate::FieldViolation::Duplicate }))?;
    Ok(supplied)
}

impl Record {
    #[must_use]
    pub fn new(sheet: SheetId, values: impl Into<IndexMap<FieldId, LiteralValue>>) -> Self { Self { sheet, values: values.into(), links: IndexMap::new() } }

    fn publish(&self, previous: Option<&Self>, touched: Option<IndexSet<FieldId>>, publish: &mut impl FnMut(FieldId, Option<&Self>)) -> bool {
        match previous.zip(touched) {
            Some((old, mut fields)) => {
                fields.retain(|field| old.values.get(field) != self.values.get(field) || old.links.get(field) != self.links.get(field));
                fields.iter().for_each(|&field| publish(field, Some(self)));
                !fields.is_empty()
            }
            None => {
                self.fields().for_each(|field| publish(field, Some(self)));
                true
            }
        }
    }

    pub(crate) fn fields(&self) -> impl Iterator<Item = FieldId> + '_ { self.values.keys().chain(self.links.keys()).copied() }
}
