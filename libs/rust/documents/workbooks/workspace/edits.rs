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
    pending: IndexMap<RecordId, Option<Record>>,
    positions: Vec<(RecordId, usize)>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Workspace {
    pub fn upsert(
        &mut self, field: FieldId, rows: impl IntoIterator<Item = impl IntoIterator<Item = (FieldId, LiteralValue)>>, allocate: impl FnMut() -> RecordId,
    ) -> Result<(Vec<RecordId>, Changes), ModelError> {
        self.try_upsert(field, rows.into_iter().map(Ok), allocate)
    }

    pub fn try_upsert<R, E>(
        &mut self, field: FieldId, rows: impl IntoIterator<Item = Result<R, E>>, mut allocate: impl FnMut() -> RecordId,
    ) -> Result<(Vec<RecordId>, Changes), E>
    where R: IntoIterator<Item = (FieldId, LiteralValue)>, E: From<ModelError> {
        let mut matched = Vec::new();
        let changes = self.try_edit(|draft| {
            let definition = draft.before.schema.definition(field)?;
            definition.unique.then_some(()).ok_or(ModelError::NotUnique(field))?;
            let sheet = draft.before.schema.fields[&field];
            let mut seen = IndexSet::new();
            for (row, values) in rows.into_iter().enumerate() {
                let values = distinct(values?)?;
                let key = values.get(&field).cloned().and_then(|input| definition.kind.normalized(input))
                    .filter(|key| !matches!(key, LiteralValue::Empty)).ok_or(ModelError::Key { field, row })?;
                let existing = draft.before.state.keys[&field].get(&key).and_then(imbl::OrdSet::get_min);
                let (first, inserted) = seen.insert_full(key);
                inserted.then_some(()).ok_or(ModelError::DuplicateKey { field, first, row })?;
                matched.push(match existing {
                    Some(&id) => {
                        draft.row(id)?.values.extend(values);
                        id
                    }
                    None => {
                        let id = allocate();
                        draft.create(sheet, id, values)?;
                        id
                    }
                });
            }
            Ok::<(), E>(())
        })?;
        Ok((matched, changes))
    }
}

fn distinct(values: impl IntoIterator<Item = (FieldId, LiteralValue)>) -> Result<IndexMap<FieldId, LiteralValue>, ModelError> {
    let mut supplied = IndexMap::new();
    values.into_iter().try_for_each(|(field, value)| supplied.insert(field, value).is_none().then_some(()).ok_or(ModelError::DuplicateField(field)))?;
    Ok(supplied)
}

impl<'workspace> Edit<'workspace> {
    pub(super) fn new(before: &'workspace Workspace) -> Self { Self { before, pending: IndexMap::new(), positions: Vec::new() } }

    pub fn record(&self, id: RecordId) -> Result<&Record, ModelError> {
        match self.pending.get(&id) {
            Some(current) => current.as_ref().ok_or(ModelError::MissingRecord(id)),
            None => self.before.record(id),
        }
    }

    fn row(&mut self, id: RecordId) -> Result<&mut Record, ModelError> {
        match self.pending.entry(id) {
            Entry::Occupied(entry) => entry.into_mut(),
            Entry::Vacant(entry) => entry.insert(Some(self.before.record(id)?.clone())),
        }.as_mut().ok_or(ModelError::MissingRecord(id))
    }

    pub fn insert(&mut self, sheet: SheetId, id: RecordId, values: impl IntoIterator<Item = (FieldId, LiteralValue)>) -> Result<(), ModelError> {
        self.create(sheet, id, distinct(values)?)
    }

    pub fn merge(&mut self, id: RecordId, Record { sheet, values, links }: Record) -> Result<(), ModelError> {
        match self.record(id) {
            Ok(record) if record.sheet != sheet => return Err(ModelError::WrongSheet { record: id, sheet }),
            Ok(_) => self.row(id)?.values.extend(values),
            Err(_) => self.create(sheet, id, values)?,
        }
        self.row(id)?.links.extend(links);
        Ok(())
    }

    fn create(&mut self, sheet: SheetId, id: RecordId, mut supplied: IndexMap<FieldId, LiteralValue>) -> Result<(), ModelError> {
        for (&field, definition) in &self.before.sheet(sheet)?.fields {
            let Some(value) = &definition.default else { continue };
            supplied.entry(field).or_insert_with(|| value.clone());
        }
        self.restore(id, Record { sheet, values: supplied, links: IndexMap::new() })
    }

    pub(super) fn restore(&mut self, id: RecordId, record: Record) -> Result<(), ModelError> {
        (!self.before.state.records.contains_key(&id) && !self.pending.contains_key(&id)).then_some(()).ok_or(ModelError::DuplicateRecord(id))?;
        self.pending.insert(id, Some(record));
        Ok(())
    }

    pub fn set(&mut self, record: RecordId, field: FieldId, value: LiteralValue) -> Result<(), ModelError> {
        self.row(record)?.values.insert(field, value);
        Ok(())
    }

    pub fn set_links(&mut self, record: RecordId, field: FieldId, targets: impl IntoIterator<Item = RecordId>) -> Result<(), ModelError> {
        self.row(record)?.links.insert(field, targets.into_iter().collect());
        Ok(())
    }

    pub fn link(&mut self, record: RecordId, field: FieldId, target: RecordId) -> Result<(), ModelError> {
        let targets = self.row(record)?.links.entry(field).or_default();
        (!targets.contains(&target)).then(|| targets.push(target));
        Ok(())
    }

    pub fn unlink(&mut self, record: RecordId, field: FieldId, target: RecordId) -> Result<(), ModelError> {
        self.row(record)?.links.entry(field).or_default().retain(|&id| id != target);
        Ok(())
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
        let before = &self.before.state;
        let schema = &self.before.schema;
        let mut changes = Changes::default();
        let deleted = self.pending.iter().filter_map(|(&id, row)| row.is_none().then_some(id)).collect::<IndexSet<_>>();
        for id in &deleted {
            for &source in before.incoming.get(id).into_iter().flat_map(|fields| fields.values()).flatten() {
                self.pending.entry(source).or_insert_with(|| before.records.get(&source).cloned());
            }
        }
        for (&id, row) in &mut self.pending {
            let Some(record) = row else { continue };
            record.links.values_mut().for_each(|links| links.retain(|target| !deleted.contains(target)));
            record.normalize(id, schema)?;
        }
        self.pending.retain(|id, row| row.as_ref() != before.records.get(id));
        let mut state = before.clone();
        let mut shortened = IndexSet::new();
        for (id, next) in self.pending {
            let old = before.records.get(&id);
            let fields = old.into_iter().chain(&next).flat_map(|record| record.values.keys().chain(record.links.keys())).copied().unique();
            for field in fields {
                let changed = old.zip(next.as_ref()).is_none_or(|(a, b)| a.values.get(&field) != b.values.get(&field) || a.links.get(&field) != b.links.get(&field));
                changed.then(|| {
                    changes.cells.entry(field).or_default().insert(id);
                    old.into_iter().for_each(|record| state.detach(id, field, record, next.as_ref()));
                });
            }
            match (old, next) {
                (Some(record), None) => {
                    changes.removed.insert(id);
                    shortened.insert(record.sheet);
                    state.records.remove(&id);
                    schema.sheet(record.sheet)?.fields.keys().for_each(|field| drop(state.computed.remove(&(id, *field))));
                }
                (old, Some(record)) => {
                    match old {
                        None => {
                            state.rows.entry(record.sheet).or_default().push_back(id);
                            changes.inserted.insert(id);
                        }
                        Some(_) => (),
                    }
                    state.records.insert(id, record);
                }
                (None, None) => (),
            }
        }
        for sheet in shortened {
            state.rows.entry(sheet).or_default().retain(|id| !changes.removed.contains(id));
        }
        for (id, index) in self.positions {
            let sheet = state.records[&id].sheet;
            let rows = state.rows.entry(sheet).or_default();
            let position = rows.iter().position(|&row| row == id).ok_or(ModelError::MissingRecord(id))?;
            (index < rows.len()).then_some(()).ok_or(ModelError::Position { sheet, index })?;
            (position != index).then(|| {
                rows.remove(position);
                rows.insert(index, id);
                changes.reordered.insert(sheet);
            });
        }
        for (&field, rows) in &changes.cells {
            let definition = schema.definition(field)?;
            for &id in rows.difference(&changes.removed) {
                state.attach(id, field, definition, before.records.get(&id))?;
            }
        }
        schema.calculate(before, &mut state, &mut changes, evaluation, evaluation.date_system != before.evaluation.date_system);
        state.evaluation = *evaluation;
        Ok((state, changes))
    }
}

impl Record {
    fn normalize(&mut self, id: RecordId, schema: &Schema) -> Result<(), ModelError> {
        let sheet = schema.sheet(self.sheet)?;
        for (&field, value) in &mut self.values {
            let definition = schema.scalar(self.sheet, field)?;
            (!definition.kind.computed()).then_some(()).ok_or(ModelError::Computed(field))?;
            let input = core::mem::replace(value, LiteralValue::Empty);
            *value = definition.kind.normalized(input).ok_or(ModelError::Invalid { record: id, field })?;
        }
        for (&field, links) in &self.links {
            let FieldKind::Link { many, .. } = schema.field(self.sheet, field)?.kind else { return Err(ModelError::ExpectedLink(field)) };
            (many || links.len() <= 1).then_some(()).ok_or(ModelError::Cardinality { record: id, field })?;
            links.iter().all_unique().then_some(()).ok_or(ModelError::RepeatedLink { record: id, field })?;
        }
        self.values.retain(|_, value| !matches!(value, LiteralValue::Empty));
        self.links.retain(|_, links| !links.is_empty());
        sheet.fields.iter().filter(|(_, spec)| spec.required).try_for_each(|(&field, _)| {
            (self.values.contains_key(&field) || self.links.contains_key(&field)).then_some(()).ok_or(ModelError::Required { record: id, field })
        })
    }
}
