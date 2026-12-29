use core::fmt;
use core::future::ready;
use std::collections::BTreeMap;
use std::sync::Arc;

use calculation::Schema;
use formualizer_common::LiteralValue;
use futures::TryStreamExt as _;
use futures_core::TryStream;
use imbl::{HashMap, OrdSet, Vector};
use indexmap::{IndexMap, IndexSet};
use itertools::Itertools as _;
use relations::Traversal;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::formulas::{Compiled, Evaluation};
use crate::{Field, FieldId, FieldKind, ModelError, RecordId, Relation, Sheet, SheetId, Workbook, WorkbookId};

// --- [MODULES] -------------------------------------------------------------------------

mod calculation;
mod edits;
mod relations;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, derive_more::From)]
pub enum Content<'record> {
    Value(&'record LiteralValue),
    Links(&'record [RecordId]),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Output<'schema> {
    pub mut(self) field: &'schema Field,
    pub mut(self) kind: &'schema FieldKind,
    pub mut(self) depth: usize,
}

impl Output<'_> {
    fn render(self, value: &LiteralValue, separator: &str) -> impl fmt::Display {
        fmt::from_fn(move |formatter| match value {
            LiteralValue::Array(rows) => fmt::Display::fmt(&rows.iter().flatten().map(|item| self.render(item, separator)).format(separator), formatter),
            LiteralValue::Text(id) => formatter.write_str(self.kind.choices().and_then(|choices| choices.get(id)).unwrap_or(id)),
            _ => fmt::Display::fmt(value, formatter),
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Record {
    pub sheet: SheetId,
    #[serde(default)]
    pub values: IndexMap<FieldId, LiteralValue>,
    #[serde(default)]
    pub links: IndexMap<FieldId, Vec<RecordId>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Snapshot {
    pub books: IndexMap<WorkbookId, Workbook>,
    pub records: IndexMap<RecordId, Record>,
    #[serde(default)]
    pub evaluation: Evaluation,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub sources: BTreeMap<Uuid, Uuid>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub members: BTreeMap<RecordId, Uuid>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Changes {
    pub before: Uuid,
    pub after: Uuid,
    pub inserted: IndexSet<RecordId>,
    pub removed: IndexSet<RecordId>,
    pub cells: IndexMap<FieldId, IndexSet<RecordId>>,
    pub reordered: IndexSet<SheetId>,
    pub members: IndexSet<RecordId>,
}

#[derive(Debug, Clone, Default)]
pub(super) struct State {
    evaluation: Evaluation,
    rows: HashMap<SheetId, Vector<RecordId>>,
    records: HashMap<RecordId, Arc<Record>>,
    computed: HashMap<(RecordId, FieldId), Arc<LiteralValue>>,
    pub(super) sources: HashMap<Uuid, Uuid>,
    pub(super) members: HashMap<RecordId, Uuid>,
    incoming: HashMap<RecordId, HashMap<FieldId, OrdSet<RecordId>>>,
    keys: HashMap<FieldId, HashMap<LiteralValue, OrdSet<RecordId>>>,
}

#[derive(Debug, Clone)]
pub struct Workspace {
    revision: Uuid,
    schema: Arc<Schema>,
    pub(super) state: State,
}

impl Workspace {
    pub fn new(books: impl IntoIterator<Item = (WorkbookId, Workbook)>) -> Result<Self, ModelError> {
        let mut definitions = IndexMap::new();
        books.into_iter().try_for_each(|(id, book)| definitions.insert(id, book).is_none().then_some(()).ok_or(ModelError::DuplicateWorkbook(id)))?;
        let schema = Schema::compile(definitions)?;
        let rows = schema.sheets.keys().map(|&sheet| (sheet, Vector::new())).collect();
        let keys = schema.indexed.iter().map(|&field| (field, HashMap::new())).collect();
        Ok(Self { revision: Uuid::new_v4(), schema: Arc::new(schema), state: State { rows, keys, ..State::default() } })
    }

    #[must_use]
    pub const fn revision(&self) -> Uuid { self.revision }

    #[must_use]
    pub const fn evaluation(&self) -> Evaluation { self.state.evaluation }

    // --- [SCHEMA]

    #[must_use]
    pub fn books(&self) -> &IndexMap<WorkbookId, Workbook> { &self.schema.books }

    pub fn sheet(&self, sheet: SheetId) -> Result<&Sheet, ModelError> { self.schema.sheet(sheet) }

    pub fn owner(&self, sheet: SheetId) -> Result<WorkbookId, ModelError> { self.schema.sheets.get(&sheet).copied().ok_or(ModelError::MissingSheet(sheet)) }

    pub fn field(&self, sheet: SheetId, field: FieldId) -> Result<&Field, ModelError> { self.schema.field(sheet, field) }

    pub(super) fn sheet_of(&self, field: FieldId) -> Result<SheetId, ModelError> { self.schema.owner(field) }

    pub(super) fn scalar(&self, sheet: SheetId, field: FieldId) -> Result<&Field, ModelError> { self.schema.scalar(sheet, field) }

    // --- [RECORDS]

    pub fn rows(&self, sheet: SheetId) -> Result<impl ExactSizeIterator<Item = RecordId> + '_, ModelError> {
        self.state.rows.get(&sheet).map(|rows| rows.iter().copied()).ok_or(ModelError::MissingSheet(sheet))
    }

    pub fn record(&self, id: RecordId) -> Result<&Record, ModelError> { self.state.record(id).ok_or(ModelError::MissingRecord(id)) }

    pub fn find(&self, field: FieldId, value: LiteralValue) -> Result<Option<RecordId>, ModelError> {
        let definition = self.field(self.sheet_of(field)?, field)?;
        definition.unique.then_some(()).ok_or(ModelError::Field { field, reason: crate::FieldViolation::NotUnique })?;
        let key = definition.kind.normalized(value).ok_or(ModelError::Field { field, reason: crate::FieldViolation::Definition })?;
        Ok(self.state.keys.get(&field).and_then(|keys| keys.get(&key)).and_then(OrdSet::get_min).copied())
    }

    pub fn value(&self, record: RecordId, field: FieldId) -> Result<&LiteralValue, ModelError> { Ok(self.value_if_present(record, field)?.unwrap_or(&LiteralValue::Empty)) }

    pub fn value_if_present(&self, record: RecordId, field: FieldId) -> Result<Option<&LiteralValue>, ModelError> {
        let row = self.record(record)?;
        Ok(self.state.present_from((record, row), (field, self.scalar(row.sheet, field)?)))
    }

    pub fn label(&self, id: RecordId) -> Result<Option<&LiteralValue>, ModelError> {
        let row = self.record(id)?;
        let sheet = self.sheet(row.sheet)?;
        Ok(sheet.primary.map(|field| self.state.value_from((id, row), (field, &sheet.fields[&field]))))
    }

    pub fn content(&self, record: RecordId, field: FieldId) -> Result<Content<'_>, ModelError> {
        let row = self.record(record)?;
        let definition = self.field(row.sheet, field)?;
        Ok(self.state.content_from((record, row), (field, definition)))
    }

    // --- [DISPLAY]

    pub fn output(&self, sheet: SheetId, field: FieldId) -> Result<Output<'_>, ModelError> { self.field(sheet, field).map(|definition| self.schema.output(definition)) }

    pub(crate) fn sortable(&self, sheet: SheetId, field: FieldId) -> Result<Output<'_>, ModelError> { self.scalar(sheet, field).map(|definition| self.schema.output(definition)) }

    pub fn display(&self, record: RecordId, field: FieldId, separator: &str) -> Result<String, ModelError> {
        let row = self.record(record)?;
        let output = self.output(row.sheet, field)?;
        match self.state.content_from((record, row), (field, output.field)) {
            Content::Value(value) => Ok(output.render(value, separator).to_string()),
            Content::Links(ids) => {
                let (sheet, _) = output.kind.link().ok_or(ModelError::Field { field, reason: crate::FieldViolation::ExpectedLink })?;
                match self.sheet(sheet)?.primary {
                    None => Ok(ids.iter().join(separator)),
                    Some(primary) => {
                        let label = self.output(sheet, primary)?;
                        Ok(ids.iter().map(|&id| label.render(self.state.value(id, primary), separator)).join(separator))
                    }
                }
            }
        }
    }

    // --- [RELATIONS]

    pub fn target(&self, sheet: SheetId, relation: &Relation) -> Result<SheetId, ModelError> {
        self.sheet(sheet)?;
        self.schema.resolve(sheet, relation, |_, _| ())
    }

    pub fn related(&self, record: RecordId, relation: &Relation) -> Result<Vec<RecordId>, ModelError> { self.related_records(record, relation).map(|(_, rows)| rows) }

    pub(super) fn related_records(&self, record: RecordId, relation: &Relation) -> Result<(SheetId, Vec<RecordId>), ModelError> {
        let sheet = self.target(self.record(record)?.sheet, relation)?;
        Ok((sheet, self.state.related_rows(record, relation, &mut Traversal::new(&self.schema)).collect()))
    }

    // --- [CALCULATIONS]

    pub fn aggregate(&self, rows: impl IntoIterator<Item = RecordId>, formula: &Compiled) -> Result<LiteralValue, ModelError> {
        let owner = formula
            .dependencies()
            .next()
            .map(|first| {
                let sheet = self.sheet_of(first)?;
                formula.dependencies().try_for_each(|field| self.scalar(sheet, field).map(drop))?;
                Ok::<_, ModelError>(sheet)
            })
            .transpose()?;
        let rows = rows
            .into_iter()
            .map(|record| {
                let row = self.record(record)?;
                match owner {
                    Some(sheet) if sheet != row.sheet => Err(ModelError::WrongSheet { sheet, record, actual: row.sheet }),
                    _ => Ok(record),
                }
            })
            .collect::<Result<Vec<_>, _>>()?;
        Ok(self.aggregate_bound(&rows, formula))
    }

    pub(super) fn aggregate_bound(&self, rows: &[RecordId], formula: &Compiled) -> LiteralValue { formula.evaluate_with(&self.state.evaluation, |field| self.state.column(rows, field)) }

    pub fn recalculate(&mut self, evaluation: &Evaluation) -> Changes {
        let mut changes = Changes::default();
        let mut next = self.state.clone();
        self.schema.calculate(&self.state, &mut next, &mut changes, evaluation, true);
        next.evaluation = *evaluation;
        self.commit((next, changes))
    }

    // --- [EDITS]

    pub fn edit(&mut self, change: impl FnOnce(&mut Edit<'_>) -> Result<(), ModelError>) -> Result<Changes, ModelError> { self.try_edit(change) }

    pub fn try_edit<E>(&mut self, change: impl FnOnce(&mut Edit<'_>) -> Result<(), E>) -> Result<Changes, E>
    where E: From<ModelError> {
        let mut draft = Edit::new(self);
        change(&mut draft)?;
        Ok(self.commit(draft.finish(&self.state.evaluation)?))
    }

    pub fn edit_with(&mut self, evaluation: &Evaluation, change: impl FnOnce(&mut Edit<'_>) -> Result<(), ModelError>) -> Result<Changes, ModelError> {
        let mut draft = Edit::new(self);
        change(&mut draft)?;
        Ok(self.commit(draft.finish(evaluation)?))
    }

    pub async fn ingest<S, E>(&mut self, input: S, mut apply: impl FnMut(&mut Edit<'_>, S::Ok) -> Result<(), E>) -> Result<Changes, E>
    where
        S: TryStream<Error = E>,
        E: From<ModelError>,
    {
        let mut draft = Edit::new(self);
        input.try_for_each(|item| ready(apply(&mut draft, item))).await?;
        Ok(self.commit(draft.finish(&self.state.evaluation)?))
    }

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
            let sheet = draft.before.sheet_of(field)?;
            let definition = draft.before.field(sheet, field)?;
            definition.unique.ok_or(ModelError::Field { field, reason: crate::FieldViolation::NotUnique })?;
            let mut seen = IndexSet::new();
            rows.into_iter().enumerate().try_for_each(|(row, values)| {
                let mut values = edits::distinct(values?)?;
                let input = values.get_mut(&field).ok_or(ModelError::Key { field, row })?;
                let key = definition.kind.normalized(core::mem::replace(input, LiteralValue::Empty)).filter(|key| !matches!(key, LiteralValue::Empty)).ok_or(ModelError::Key { field, row })?;
                let existing = draft.before.state.keys[&field].get(&key).and_then(OrdSet::get_min);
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

    fn commit(&mut self, (state, mut changes): (State, Changes)) -> Changes {
        changes.before = self.revision;
        changes.after = Uuid::new_v4();
        self.revision = changes.after;
        self.state = state;
        changes
    }

    // --- [SNAPSHOTS]

    #[must_use]
    pub fn snapshot(&self) -> Snapshot {
        let records = self.schema.sheets.keys().flat_map(|sheet| &self.state.rows[sheet]).map(|&id| (id, (*self.state.records[&id]).clone())).collect();
        let sources = self.state.sources.iter().map(|(&id, &revision)| (id, revision)).collect();
        let members = self.state.members.iter().map(|(&id, &source)| (id, source)).collect();
        Snapshot { books: self.schema.books.clone(), records, evaluation: self.evaluation(), sources, members }
    }

    pub fn revise(&mut self, revise: impl FnOnce(&mut Snapshot)) -> Result<(), ModelError> {
        let mut snapshot = self.snapshot();
        revise(&mut snapshot);
        *self = snapshot.try_into()?;
        Ok(())
    }
}

impl TryFrom<Snapshot> for Workspace {
    type Error = ModelError;

    fn try_from(value: Snapshot) -> Result<Self, Self::Error> {
        let mut workspace = Self::new(value.books)?;
        workspace.edit_with(&value.evaluation, |draft| value.records.into_iter().try_for_each(|(id, record)| draft.restore(id, record)))?;
        workspace.state.sources = value.sources.into_iter().collect();
        workspace.state.members = value
            .members
            .into_iter()
            .map(|(record, source)| {
                workspace.record(record)?;
                workspace.state.sources.contains_key(&source).then_some((record, source)).ok_or(ModelError::MissingSource(source))
            })
            .collect::<Result<_, _>>()?;
        Ok(workspace)
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use edits::Edit;
