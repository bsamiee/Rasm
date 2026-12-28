use core::future::ready;
use std::sync::Arc;

use formualizer_common::LiteralValue;
use futures::TryStreamExt;
use futures_core::TryStream;
use imbl::{HashMap, OrdSet, Vector};
use indexmap::{IndexMap, IndexSet};

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::formulas::{Compiled, Evaluation};
use crate::{Field, FieldId, FieldKind, ModelError, RecordId, Relation, Sheet, SheetId, Workbook, WorkbookId};

// --- [MODULES] -------------------------------------------------------------------------

mod calculation;
mod edits;
mod relations;

use calculation::Schema;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, derive_more::From)]
pub enum Content<'record> {
    Value(&'record LiteralValue),
    Links(&'record [RecordId]),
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
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Changes {
    pub before: Uuid,
    pub after: Uuid,
    pub inserted: IndexSet<RecordId>,
    pub removed: IndexSet<RecordId>,
    pub cells: IndexMap<FieldId, IndexSet<RecordId>>,
    pub reordered: IndexSet<SheetId>,
}

#[derive(Debug, Clone)]
pub struct Workspace {
    revision: Uuid,
    schema: Arc<Schema>,
    pub(super) state: State,
}

#[derive(Debug, Clone, Default)]
pub(super) struct State {
    evaluation: Evaluation,
    rows: HashMap<SheetId, Vector<RecordId>>,
    records: HashMap<RecordId, Record>,
    computed: HashMap<(RecordId, FieldId), LiteralValue>,
    incoming: HashMap<RecordId, HashMap<FieldId, OrdSet<RecordId>>>,
    keys: HashMap<FieldId, HashMap<LiteralValue, OrdSet<RecordId>>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Workspace {
    pub fn new(books: impl IntoIterator<Item = (WorkbookId, Workbook)>) -> Result<Self, ModelError> {
        let mut definitions = IndexMap::new();
        books.into_iter().try_for_each(|(id, book)| definitions.insert(id, book).is_none().then_some(()).ok_or(ModelError::DuplicateWorkbook(id)))?;
        let schema = Schema::compile(definitions)?;
        let rows = schema.sheets.keys().map(|&sheet| (sheet, Vector::new())).collect();
        let keys = schema.indexed.iter().map(|&field| (field, HashMap::new())).collect();
        Ok(Self { revision: Uuid::new_v4(), schema: Arc::new(schema), state: State { rows, keys, ..State::default() } })
    }

    pub fn books(&self) -> &IndexMap<WorkbookId, Workbook> { &self.schema.books }

    pub fn revision(&self) -> Uuid { self.revision }

    pub fn evaluation(&self) -> Evaluation { self.state.evaluation }

    pub fn sheet(&self, sheet: SheetId) -> Result<&Sheet, ModelError> { self.schema.sheet(sheet) }

    pub fn owner(&self, sheet: SheetId) -> Result<WorkbookId, ModelError> {
        self.schema.sheets.get(&sheet).copied().ok_or(ModelError::MissingSheet(sheet))
    }

    pub fn field(&self, sheet: SheetId, field: FieldId) -> Result<&Field, ModelError> { self.schema.field(sheet, field) }

    pub(super) fn scalar(&self, sheet: SheetId, field: FieldId) -> Result<&Field, ModelError> { self.schema.scalar(sheet, field) }

    pub fn rows(&self, sheet: SheetId) -> Result<impl ExactSizeIterator<Item = RecordId> + '_, ModelError> {
        self.state.rows.get(&sheet).map(|rows| rows.iter().copied()).ok_or(ModelError::MissingSheet(sheet))
    }

    pub fn record(&self, record: RecordId) -> Result<&Record, ModelError> { self.state.records.get(&record).ok_or(ModelError::MissingRecord(record)) }

    pub fn value(&self, record: RecordId, field: FieldId) -> Result<&LiteralValue, ModelError> {
        let row = self.record(record)?;
        let definition = self.scalar(row.sheet, field)?;
        Ok(self.state.value_from((record, row), (field, definition)))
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

    pub fn target(&self, sheet: SheetId, relation: &Relation) -> Result<SheetId, ModelError> {
        self.sheet(sheet)?;
        self.schema.resolve(sheet, relation, |_, _| ())
    }

    pub fn related(&self, record: RecordId, relation: &Relation) -> Result<Vec<RecordId>, ModelError> {
        self.related_records(record, relation).map(|(_, rows)| rows)
    }

    pub(super) fn related_records(&self, record: RecordId, relation: &Relation) -> Result<(SheetId, Vec<RecordId>), ModelError> {
        let sheet = self.target(self.record(record)?.sheet, relation)?;
        Ok((sheet, self.state.related(record, relation, &self.schema)))
    }

    pub fn aggregate(&self, rows: impl IntoIterator<Item = RecordId>, formula: &Compiled) -> Result<LiteralValue, ModelError> {
        let rows = rows.into_iter().collect::<Vec<_>>();
        let sheets = rows.iter().map(|&id| self.record(id).map(|row| row.sheet)).collect::<Result<IndexSet<_>, _>>()?;
        formula.dependencies().try_for_each(|field| {
            let definition = self.schema.definition(field)?;
            (!matches!(definition.kind, FieldKind::Link { .. })).then_some(()).ok_or(ModelError::Link(field))
        })?;
        sheets.into_iter().try_for_each(|sheet| {
            formula.dependencies().try_for_each(|field| self.schema.scalar(sheet, field).map(|_| ()))
        })?;
        Ok(formula.evaluate_with(&self.state.evaluation, |field| self.state.column(&rows, field)))
    }

    pub fn find(&self, field: FieldId, value: LiteralValue) -> Result<Option<RecordId>, ModelError> {
        let definition = self.schema.definition(field)?;
        definition.unique.then_some(()).ok_or(ModelError::NotUnique(field))?;
        let key = definition.kind.normalized(value).ok_or(ModelError::Definition(field))?;
        Ok(self.state.keys.get(&field).and_then(|keys| keys.get(&key)).and_then(OrdSet::get_min).copied())
    }

    pub fn edit(&mut self, change: impl FnOnce(&mut Edit<'_>) -> Result<(), ModelError>) -> Result<Changes, ModelError> {
        self.try_edit(change)
    }

    pub fn try_edit<E: From<ModelError>>(&mut self, change: impl FnOnce(&mut Edit<'_>) -> Result<(), E>) -> Result<Changes, E> {
        let mut draft = Edit::new(self);
        change(&mut draft)?;
        Ok(self.commit(draft.finish(&self.state.evaluation)?))
    }

    pub fn edit_with(&mut self, evaluation: &Evaluation, change: impl FnOnce(&mut Edit<'_>) -> Result<(), ModelError>) -> Result<Changes, ModelError> {
        let mut draft = Edit::new(self);
        change(&mut draft)?;
        Ok(self.commit(draft.finish(evaluation)?))
    }

    fn commit(&mut self, (state, mut changes): (State, Changes)) -> Changes {
        changes.before = self.revision;
        changes.after = Uuid::new_v4();
        self.revision = changes.after;
        self.state = state;
        changes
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

    pub fn recalculate(&mut self, evaluation: &Evaluation) -> Changes {
        let mut changes = Changes::default();
        let mut next = self.state.clone();
        self.schema.calculate(&self.state, &mut next, &mut changes, evaluation, true);
        next.evaluation = *evaluation;
        self.commit((next, changes))
    }

    #[must_use]
    pub fn snapshot(&self) -> Snapshot {
        let records = self.schema.sheets.keys().flat_map(|sheet| &self.state.rows[sheet]).map(|&id| (id, self.state.records[&id].clone())).collect();
        Snapshot { books: self.schema.books.clone(), records, evaluation: self.evaluation() }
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

    fn try_from(snapshot: Snapshot) -> Result<Self, Self::Error> {
        let mut workspace = Self::new(snapshot.books)?;
        workspace.edit_with(&snapshot.evaluation, |draft| snapshot.records.into_iter().try_for_each(|(id, record)| draft.restore(id, record)))?;
        Ok(workspace)
    }
}

impl State {
    pub(super) fn content_from<'a>(&'a self, row: (RecordId, &'a Record), field: (FieldId, &Field)) -> Content<'a> {
        match field.1.kind {
            FieldKind::Link { .. } => Content::Links(row.1.links.get(&field.0).map_or(&[], Vec::as_slice)),
            _ => Content::Value(self.value_from(row, field)),
        }
    }

    pub(super) fn value_from<'a>(&'a self, (row, record): (RecordId, &'a Record), (id, field): (FieldId, &Field)) -> &'a LiteralValue {
        match field.kind.computed() {
            true => self.computed.get(&(row, id)),
            false => record.values.get(&id),
        }.unwrap_or(&LiteralValue::Empty)
    }

    fn value(&self, record: RecordId, field: FieldId) -> &LiteralValue {
        self.computed.get(&(record, field)).or_else(|| self.records.get(&record)?.values.get(&field)).unwrap_or(&LiteralValue::Empty)
    }

    fn column(&self, rows: &[RecordId], field: FieldId) -> LiteralValue {
        LiteralValue::Array(rows.iter().map(|&row| vec![self.value(row, field).clone()]).collect())
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use edits::Edit;
