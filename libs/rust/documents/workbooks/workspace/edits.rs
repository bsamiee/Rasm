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
pub struct Edit<'workspace> {
    before: &'workspace Workspace,
    pending: IndexMap<RecordId, Option<Pending>>,
    positions: Vec<(RecordId, usize)>,
}

#[derive(Debug)]
struct Pending {
    record: Record,
    touched: Option<IndexSet<FieldId>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Workspace {
    pub fn upsert(
        &mut self,
        field: FieldId,
        rows: impl IntoIterator<Item = impl IntoIterator<Item = (FieldId, LiteralValue)>>,
        allocate: impl FnMut() -> RecordId,
    ) -> Result<(Vec<RecordId>, Changes), ModelError> {
        self.try_upsert(field, rows.into_iter().map(Ok), allocate)
    }

    pub fn try_upsert<R, E>(&mut self, field: FieldId, rows: impl IntoIterator<Item = Result<R, E>>, mut allocate: impl FnMut() -> RecordId) -> Result<(Vec<RecordId>, Changes), E>
    where
        R: IntoIterator<Item = (FieldId, LiteralValue)>,
        E: From<ModelError>,
    {
        let mut matched = Vec::new();
        let changes = self.try_edit(|draft| {
            let definition = draft.before.schema.definition(field)?;
            definition.unique.ok_or(ModelError::NotUnique(field))?;
            let sheet = draft.before.schema.fields[&field];
            let mut seen = IndexSet::new();
            rows.into_iter().enumerate().try_for_each(|(row, values)| {
                let mut values = distinct(values?)?;
                let input = values.get_mut(&field).ok_or(ModelError::Key { field, row })?;
                let key = definition.kind.normalized(core::mem::replace(input, LiteralValue::Empty)).filter(|key| !matches!(key, LiteralValue::Empty)).ok_or(ModelError::Key { field, row })?;
                let existing = draft.before.state.keys[&field].get(&key).and_then(imbl::OrdSet::get_min);
                let (first, inserted) = seen.insert_full(key);
                inserted.ok_or(ModelError::DuplicateKey { field, first, row })?;
                let id = match existing {
                    Some(&id) => {
                        values.shift_remove(&field);
                        draft.merge(id, Record { sheet, values, links: IndexMap::new() })?;
                        id
                    }
                    None => {
                        let id = allocate();
                        *input = seen[first].clone();
                        draft.create(id, Record { sheet, values, links: IndexMap::new() })?;
                        id
                    }
                };
                matched.push(id);
                Ok::<(), E>(())
            })
        })?;
        Ok((matched, changes))
    }
}

fn distinct(values: impl IntoIterator<Item = (FieldId, LiteralValue)>) -> Result<IndexMap<FieldId, LiteralValue>, ModelError> {
    let mut supplied = IndexMap::new();
    values.into_iter().try_for_each(|(field, value)| supplied.insert(field, value).is_none().ok_or(ModelError::DuplicateField(field)))?;
    Ok(supplied)
}

impl<'workspace> Edit<'workspace> {
    pub(super) fn new(before: &'workspace Workspace) -> Self { Self { before, pending: IndexMap::new(), positions: Vec::new() } }

    pub fn record(&self, id: RecordId) -> Result<&Record, ModelError> {
        match self.pending.get(&id) {
            Some(current) => current.as_ref().map(|pending| &pending.record).ok_or(ModelError::MissingRecord(id)),
            None => self.before.record(id),
        }
    }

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
        self.create(id, Record { sheet, values: distinct(values)?, links: IndexMap::new() })
    }

    pub fn merge(&mut self, id: RecordId, mut patch: Record) -> Result<(), ModelError> {
        match self.record(id) {
            Ok(record) if record.sheet != patch.sheet => Err(ModelError::WrongSheet { record: id, sheet: patch.sheet }),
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

    fn create(&mut self, id: RecordId, mut record: Record) -> Result<(), ModelError> {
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
            _ => Err(ModelError::DuplicateRecord(id)),
        }
    }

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
}

// --- [COMMIT] --------------------------------------------------------------------------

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
            let mut publish = |field, next: Option<&Record>| {
                changes.cells.entry(field).or_default().insert(id);
                previous.filter(|old| schema.indexed.contains(&field) || old.links.contains_key(&field)).into_iter().for_each(|old| state.detach(id, field, old, next));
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
                    let modified = match old.zip(touched) {
                        Some((old, mut fields)) => {
                            fields.retain(|field| old.values.get(field) != record.values.get(field) || old.links.get(field) != record.links.get(field));
                            fields.iter().for_each(|&field| publish(field, Some(&record)));
                            !fields.is_empty()
                        }
                        None => {
                            record.fields().for_each(|field| publish(field, Some(&record)));
                            state.rows.entry(record.sheet).or_default().push_back(id);
                            changes.inserted.insert(id)
                        }
                    };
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

impl Record {
    pub(crate) fn fields(&self) -> impl Iterator<Item = FieldId> + '_ { self.values.keys().chain(self.links.keys()).copied() }
}

impl Pending {
    fn normalize(&mut self, id: RecordId, schema: &Schema, deleted: &IndexSet<RecordId>) -> Result<(), ModelError> {
        let Record { sheet, values, links } = &mut self.record;
        let table = schema.sheet(*sheet)?;
        let definition = |field| table.fields.get(&field).ok_or(ModelError::WrongField { sheet: *sheet, field });
        let scalar = |field, value: &mut LiteralValue| {
            let spec = definition(field)?;
            (!matches!(spec.kind, FieldKind::Link { .. })).ok_or(ModelError::Link(field))?;
            (!spec.kind.computed()).ok_or(ModelError::Computed(field))?;
            let input = core::mem::replace(value, LiteralValue::Empty);
            *value = spec.kind.normalized(input).ok_or(ModelError::Invalid { record: id, field })?;
            (!spec.required || !matches!(value, LiteralValue::Empty)).ok_or(ModelError::Required { record: id, field })
        };
        let relation = |field, targets: &mut Vec<RecordId>| {
            let spec = definition(field)?;
            match spec.kind {
                FieldKind::Link { many, .. } => {
                    (!deleted.is_empty()).then(|| targets.retain(|target| !deleted.contains(target)));
                    (many || targets.len() <= 1).ok_or(ModelError::Cardinality { record: id, field })?;
                    (targets.len() <= 1 || Itertools::all_unique(&mut targets.iter())).ok_or(ModelError::RepeatedLink { record: id, field })?;
                    (!spec.required || !targets.is_empty()).ok_or(ModelError::Required { record: id, field })
                }
                _ => Err(ModelError::ExpectedLink(field)),
            }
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
                schema.required(*sheet).try_for_each(|field| (values.contains_key(&field) || links.contains_key(&field)).ok_or(ModelError::Required { record: id, field }))
            }
        }
    }
}
