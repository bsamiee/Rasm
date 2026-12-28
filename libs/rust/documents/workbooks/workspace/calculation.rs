use core::hash::{BuildHasher as _, BuildHasherDefault};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::hash::DefaultHasher;

use formualizer_common::LiteralValue;
use indexmap::{IndexMap, IndexSet};
use itertools::Itertools as _;
use petgraph::stable_graph::StableDiGraph;
use rasm_graphs::dependencies::{DependencyError, evaluation};

use super::relations::Traversal;
use super::{Changes, State};
use crate::formulas::{Compiled, Evaluation};
use crate::{Field, FieldId, FieldKind, Link, ModelError, RecordId, Relation, Sheet, SheetId, Workbook, WorkbookId};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Default)]
pub(super) struct Schema {
    pub(super) books: IndexMap<WorkbookId, Workbook>,
    pub(super) sheets: IndexMap<SheetId, WorkbookId>,
    pub(super) fields: IndexMap<FieldId, SheetId>,
    pub(super) indexed: HashSet<FieldId>,
    rules: HashMap<SheetId, Rules>,
    plan: IndexMap<FieldId, Calculation>,
    volatile: Vec<(usize, SheetId)>,
    dependents: HashMap<FieldId, Vec<(FieldId, Box<[Link]>)>>,
}

#[derive(Debug, Default)]
struct Rules {
    defaults: Vec<FieldId>,
    required: Vec<FieldId>,
    calculated: Vec<FieldId>,
}

#[derive(Debug)]
enum Calculation {
    Lookup { relation: Box<Relation>, field: FieldId, single: bool },
    Count(Box<Relation>),
    Formula { relation: Option<Box<Relation>>, program: Compiled },
}

// --- [SCHEMA] --------------------------------------------------------------------------

impl Schema {
    pub(super) fn sheet(&self, sheet: SheetId) -> Result<&Sheet, ModelError> { self.sheets.get(&sheet).map(|book| &self.books[book].sheets[&sheet]).ok_or(ModelError::MissingSheet(sheet)) }

    pub(super) fn field(&self, sheet: SheetId, field: FieldId) -> Result<&Field, ModelError> { self.sheet(sheet)?.fields.get(&field).ok_or(ModelError::WrongField { sheet, field }) }

    pub(super) fn definition(&self, field: FieldId) -> Result<&Field, ModelError> { self.field(*self.fields.get(&field).ok_or(ModelError::MissingField(field))?, field) }

    pub(super) fn known(&self, field: FieldId) -> &Field {
        let sheet = self.fields[&field];
        &self.books[&self.sheets[&sheet]].sheets[&sheet].fields[&field]
    }

    pub(super) fn scalar(&self, sheet: SheetId, field: FieldId) -> Result<&Field, ModelError> {
        let definition = self.field(sheet, field)?;
        (!matches!(definition.kind, FieldKind::Link { .. })).then_some(definition).ok_or(ModelError::Link(field))
    }

    pub(super) fn defaults(&self, sheet: SheetId) -> impl Iterator<Item = (FieldId, &LiteralValue)> {
        self.rules[&sheet].defaults.iter().filter_map(|&id| self.known(id).default.as_ref().map(|value| (id, value)))
    }

    pub(super) fn required(&self, sheet: SheetId) -> impl Iterator<Item = FieldId> + '_ { self.rules[&sheet].required.iter().copied() }

    pub(super) fn calculated(&self, sheet: SheetId) -> impl Iterator<Item = FieldId> + '_ { self.rules[&sheet].calculated.iter().copied() }

    pub(super) fn compile(mut books: IndexMap<WorkbookId, Workbook>) -> Result<Self, ModelError> {
        let mut schema = Self::default();
        for (&book, workbook) in &mut books {
            for (&sheet, table) in &mut workbook.sheets {
                schema.sheets.insert(sheet, book).is_none().then_some(()).ok_or(ModelError::DuplicateSheet(sheet))?;
                let rules = schema.rules.entry(sheet).or_default();
                for (&id, field) in &mut table.fields {
                    schema.fields.insert(id, sheet).is_none().then_some(()).ok_or(ModelError::DuplicateField(id))?;
                    let linked = matches!(field.kind, FieldKind::Link { .. });
                    let calculated = field.kind.computed();
                    let typed = field
                        .result
                        .as_deref()
                        .is_none_or(|kind| matches!(field.kind, FieldKind::Formula(_) | FieldKind::Rollup { .. }) && !kind.computed() && !matches!(kind, FieldKind::Link { .. }));
                    (typed && !(calculated && field.required || (calculated || linked) && (field.unique || field.default.is_some()))).then_some(()).ok_or(ModelError::Definition(id))?;
                    field.default = field.default.take().map(|value| field.kind.normalized(value).ok_or(ModelError::Definition(id))).transpose()?;
                    schema.indexed.extend(field.unique.then_some(id));
                    rules.required.extend(field.required.then_some(id));
                    rules.defaults.extend(field.default.is_some().then_some(id));
                    rules.calculated.extend(calculated.then_some(id));
                }
            }
        }
        schema.books = books;
        schema.prepare()?;
        Ok(schema)
    }

    fn prepare(&mut self) -> Result<(), ModelError> {
        let mut graph = StableDiGraph::new();
        let nodes = self.fields.keys().map(|&id| (id, graph.add_node(id))).collect::<IndexMap<_, _>>();
        let mut operations = HashMap::new();
        for (&sheet, &book) in &self.sheets {
            let table = &self.books[&book].sheets[&sheet];
            table.primary.map(|id| self.scalar(sheet, id)).transpose()?;
            for (&id, field) in &table.fields {
                let compile = |formula: &crate::formulas::Formula| formula.compile().map_err(|source| ModelError::Formula { field: id, source: Box::new(source) });
                let operation = match &field.kind {
                    FieldKind::Link { sheet, .. } => {
                        self.sheet(*sheet)?;
                        continue;
                    }
                    FieldKind::Formula(formula) => Calculation::Formula { program: compile(formula)?, relation: None },
                    FieldKind::Rollup { relation, formula } => Calculation::Formula { program: compile(formula)?, relation: Some(Box::new(relation.clone())) },
                    FieldKind::Count(relation) => Calculation::Count(Box::new(relation.clone())),
                    FieldKind::Lookup { relation, field } => Calculation::Lookup { relation: Box::new(relation.clone()), field: *field, single: false },
                    _ => continue,
                };
                let mut inputs = Vec::new();
                let target = match field.kind.relation() {
                    Some(relation) => {
                        let target = self.resolve(sheet, relation, |source, depth| inputs.push((source, depth)))?;
                        self.indexed.extend(
                            relation
                                .via
                                .iter()
                                .filter_map(|link| match link {
                                    Link::Match { from, to } => Some([*from, *to]),
                                    _ => None,
                                })
                                .flatten(),
                        );
                        target
                    }
                    None => sheet,
                };
                let path = field.kind.relation().map_or(&[][..], |relation| relation.via.as_slice());
                let mut add = |source| {
                    self.scalar(target, source)?;
                    inputs.push((source, path.len()));
                    Ok::<_, ModelError>(())
                };
                let mut operation = operation;
                match &mut operation {
                    Calculation::Formula { program, .. } => program.dependencies().try_for_each(add)?,
                    Calculation::Lookup { field, single, relation } => {
                        add(*field)?;
                        *single = self.single(relation);
                    }
                    Calculation::Count(relation) => relation.sort.clear(),
                }
                operations.insert(id, operation);
                for (source, depth) in inputs.into_iter().unique() {
                    graph.add_edge(nodes[&source], nodes[&id], ());
                    let backward = path[..depth].iter().rev().map(|link| link.inverse()).collect();
                    self.dependents.entry(source).or_default().push((id, backward));
                }
            }
        }
        let schedule = evaluation(graph).map_err(|error| {
            let member = |node: petgraph::stable_graph::NodeIndex| self.fields.get_index(node.index()).map(|(&field, _)| field);
            ModelError::Cycle(match error {
                DependencyError::Cycle { paths } => paths.iter().flat_map(|path| path.as_ref().left().into_iter().flatten().copied()).filter_map(member).collect(),
                DependencyError::Refused { nodes, .. } => nodes.iter().copied().filter_map(member).collect(),
            })
        })?;
        for id in schedule.nodes_iter().map(|node| schedule.inner()[node]) {
            let Some(operation) = operations.remove(&id) else { continue };
            let volatile = matches!(&operation, Calculation::Formula { program, .. } if program.is_volatile());
            self.volatile.extend(volatile.then_some((self.plan.len(), self.fields[&id])));
            self.plan.insert(id, operation);
        }
        Ok(())
    }
}

// --- [RECALCULATION] -------------------------------------------------------------------

impl Calculation {
    fn evaluate(&self, state: &State, key: (RecordId, FieldId), evaluation: &Evaluation, traversal: &mut Traversal<'_>) -> Option<LiteralValue> {
        let (row, _) = key;
        match self {
            Self::Lookup { relation, field, single } => {
                let mut targets = state.related_rows(row, relation, traversal);
                let read = |target| state.value(target, *field).clone();
                match single {
                    true => targets.next().map(read),
                    false => Some(LiteralValue::Array(targets.map(|target| vec![read(target)]).collect())),
                }
            }
            Self::Count(relation) => Some(LiteralValue::Int(state.related_rows(row, relation, traversal).count().saturating_cast())),
            Self::Formula { relation, program } => {
                let rows = relation.as_ref().map(|relation| state.related_rows(row, relation, traversal).collect::<Vec<_>>());
                let seed = BuildHasherDefault::<DefaultHasher>::default().hash_one((evaluation.seed, key));
                let value = program.evaluate_with(&Evaluation { seed, ..*evaluation }, |input| rows.as_ref().map_or_else(|| state.value(row, input).clone(), |rows| state.column(rows, input)));
                Some(value)
            }
        }
    }
}

impl Schema {
    pub(super) fn calculate(&self, before: &State, after: &mut State, changes: &mut Changes, evaluation: &Evaluation, full: bool) {
        let mut dirty = BTreeMap::<usize, IndexSet<RecordId>>::new();
        let mut propagation = Traversal::new(self);
        let mut notify = |field: FieldId, rows: &IndexSet<RecordId>, after: &State, dirty: &mut BTreeMap<usize, IndexSet<RecordId>>| {
            for (dependent, path) in self.dependents.get(&field).into_iter().flatten() {
                let Some(rank) = self.plan.get_index_of(dependent) else { continue };
                let pending = dirty.entry(rank).or_default();
                match path.as_ref() {
                    [] => pending.extend(rows),
                    path => {
                        let shared = path.iter().all(|link| match link {
                            Link::Forward(_) => before.records.ptr_eq(&after.records),
                            Link::Reverse(_) => before.incoming.ptr_eq(&after.incoming),
                            Link::Match { .. } => before.keys.ptr_eq(&after.keys),
                        });
                        after.extend_reachable(rows.iter().copied(), path, &mut propagation, pending);
                        (!shared).then(|| before.extend_reachable(rows.iter().copied(), path, &mut propagation, pending));
                    }
                }
            }
        };
        if full { dirty.extend(self.plan.keys().enumerate().map(|(rank, id)| (rank, after.rows[&self.fields[id]].iter().copied().collect()))) } else {
            changes.cells.iter().for_each(|(&id, rows)| notify(id, rows, after, &mut dirty));
            for (sheet, rows) in changes.inserted.iter().copied().into_group_map_by(|id| after.records[id].sheet) {
                self.calculated(sheet).filter_map(|id| self.plan.get_index_of(&id)).for_each(|rank| dirty.entry(rank).or_default().extend(&rows));
            }
            for &(rank, owner) in &self.volatile {
                dirty.entry(rank).or_default().extend(&after.rows[&owner]);
            }
        }

        let mut traversal = Traversal::new(self);
        while let Some((rank, rows)) = dirty.pop_first() {
            let Some((&id, operation)) = self.plan.get_index(rank) else { continue };
            let result = self.known(id).result.as_deref();
            let mut recalculated = IndexSet::new();
            for row in rows {
                let Some(_) = after.records.get(&row) else { continue };
                let key = (row, id);
                let value = operation.evaluate(after, key, evaluation, &mut traversal).map(|value| match result {
                    Some(kind) => kind.result(value, evaluation.date_system),
                    None => value,
                });
                (after.computed.get(&key).map(AsRef::as_ref) != value.as_ref()).then(|| {
                    match value {
                        Some(value) => after.computed.insert(key, value.into()),
                        None => after.computed.remove(&key),
                    };
                    recalculated.insert(row);
                });
            }
            (!recalculated.is_empty()).then(|| {
                (!full).then(|| notify(id, &recalculated, after, &mut dirty));
                changes.cells.insert(id, recalculated);
            });
        }
    }
}
