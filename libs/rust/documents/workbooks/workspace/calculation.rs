use core::hash::BuildHasher as _;
use core::{iter, mem};
use std::collections::{BTreeMap, HashMap, HashSet};

use formualizer_common::LiteralValue;
use indexmap::{IndexMap, IndexSet};
use itertools::Itertools as _;
use petgraph::stable_graph::StableDiGraph;
use rasm_graphs::dependencies::{DependencyError, evaluation};
use xxhash_rust::xxh3::Xxh3Builder;

use super::relations::Traversal;
use super::{Changes, Output, State};
use crate::formulas::{Compiled, Evaluation};
use crate::views::Input;
use crate::{Field, FieldId, FieldKind, Link, ModelError, RecordId, Relation, Sheet, SheetId, Workbook, WorkbookId};

// --- [TYPES] ---------------------------------------------------------------------------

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

impl Calculation {
    fn update(&self, state: &mut State, key: (RecordId, FieldId), result: Option<&FieldKind>, evaluation: &Evaluation, traversal: &mut Traversal<'_>) -> bool {
        let value = self.evaluate(state, key, evaluation, traversal).map(|value| match result {
            Some(kind) => kind.result(value, evaluation.date_system),
            None => value,
        });
        let changed = state.computed.get(&key).map(AsRef::as_ref) != value.as_ref();
        changed.then(|| match value {
            Some(value) => state.computed.insert(key, value.into()),
            None => state.computed.remove(&key),
        });
        changed
    }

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
                let seed = Xxh3Builder::new().with_seed(evaluation.seed).hash_one(key);
                let value = program.evaluate_with(&Evaluation { seed, ..*evaluation }, |input| rows.as_ref().map_or_else(|| state.value(row, input).clone(), |rows| state.column(rows, input)));
                Some(value)
            }
        }
    }
}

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

impl Schema {
    pub(super) fn compile(mut books: IndexMap<WorkbookId, Workbook>) -> Result<Self, ModelError> {
        let mut schema = Self::default();
        let mut tables = books.iter_mut().flat_map(|(&book, workbook)| workbook.sheets.iter_mut().map(move |(&sheet, table)| (book, sheet, table)));
        tables.try_for_each(|(book, sheet, table)| {
            schema.sheets.insert(sheet, book).map_or(Ok(()), |first| Err(ModelError::DuplicateSheet { sheet, first, second: book }))?;
            let rules = schema.rules.entry(sheet).or_default();
            table.fields.iter_mut().try_for_each(|(&id, field)| {
                schema.fields.insert(id, sheet).is_none().ok_or(ModelError::Field { field: id, reason: crate::FieldViolation::Duplicate })?;
                let linked = field.kind.link().is_some();
                let calculated = field.kind.computed();
                let typed = field.result.as_deref().is_none_or(|kind| field.kind.formula().is_some() && !kind.computed() && kind.link().is_none());
                (typed && !(calculated && field.required || (calculated || linked) && (field.unique || field.default.is_some())))
                    .ok_or(ModelError::Field { field: id, reason: crate::FieldViolation::Definition })?;
                field.default = field.default.take().map(|value| field.kind.normalized(value).ok_or(ModelError::Field { field: id, reason: crate::FieldViolation::Definition })).transpose()?;
                schema.indexed.extend(field.unique.then_some(id));
                rules.required.extend(field.required.then_some(id));
                rules.defaults.extend(field.default.is_some().then_some(id));
                rules.calculated.extend(calculated.then_some(id));
                Ok::<_, ModelError>(())
            })
        })?;
        schema.books = books;
        schema.prepare()?;
        Ok(schema)
    }

    fn prepare(&mut self) -> Result<(), ModelError> {
        let mut graph = StableDiGraph::new();
        let nodes = self.fields.keys().map(|&id| (id, graph.add_node(id))).collect::<IndexMap<_, _>>();
        let mut operations = HashMap::new();
        self.sheets.iter().try_for_each(|(&sheet, &book)| self.books[&book].sheets[&sheet].primary.map(|id| self.scalar(sheet, id)).transpose().map(drop))?;
        nodes.keys().try_for_each(|&id| {
            let sheet = self.fields[&id];
            let kind = &self.books[&self.sheets[&sheet]].sheets[&sheet].fields[&id].kind;
            let mut inputs = Vec::new();
            let operation = self.bind(sheet, id, kind, &mut inputs)?;
            let path = kind.relation().map_or(&[][..], |relation| relation.via.as_slice());
            self.indexed.extend(
                path.iter()
                    .filter_map(|link| match link {
                        Link::Match { from, to } => Some([*from, *to]),
                        Link::Forward(_) | Link::Reverse(_) => None,
                    })
                    .flatten(),
            );
            operations.extend(operation.map(|operation| (id, operation)));
            inputs.into_iter().unique().for_each(|(source, depth)| {
                graph.add_edge(nodes[&source], nodes[&id], ());
                let backward = path[..depth].iter().rev().map(|link| link.inverse()).collect();
                self.dependents.entry(source).or_default().push((id, backward));
            });
            Ok::<_, ModelError>(())
        })?;
        let schedule = evaluation(graph).map_err(|error| {
            let member = |node: petgraph::stable_graph::NodeIndex| self.fields.get_index(node.index()).map(|(&field, _)| field);
            ModelError::Cycle(match error {
                DependencyError::Cycle { paths } => paths.iter().flat_map(|path| path.as_ref().left().into_iter().flatten().copied()).filter_map(member).collect(),
                DependencyError::Refused { nodes: refused, .. } => refused.iter().copied().filter_map(member).collect(),
            })
        })?;
        schedule.nodes_iter().filter_map(|node| operations.remove_entry(&schedule.inner()[node])).for_each(|(id, operation)| {
            let volatile = matches!(&operation, Calculation::Formula { program, .. } if program.is_volatile());
            self.volatile.extend(volatile.then_some((self.plan.len(), self.fields[&id])));
            self.plan.insert(id, operation);
        });
        Ok(())
    }

    fn bind(&self, sheet: SheetId, id: FieldId, kind: &FieldKind, inputs: &mut Vec<(FieldId, usize)>) -> Result<Option<Calculation>, ModelError> {
        let path = kind.relation();
        let target = path.map(|relation| self.resolve(sheet, relation, |source, depth| inputs.push((source, depth)))).transpose()?.unwrap_or(sheet);
        let depth = path.map_or(0, |relation| relation.via.len());
        let mut add = |source| {
            self.scalar(target, source)?;
            inputs.push((source, depth));
            Ok::<_, ModelError>(())
        };
        match kind {
            FieldKind::Formula(formula) | FieldKind::Rollup { formula, .. } => {
                let program = formula.compile().map_err(|source| ModelError::Formula { field: id, source: Box::new(source) })?;
                program.dependencies().try_for_each(add)?;
                Ok(Some(Calculation::Formula { program, relation: path.cloned().map(Box::new) }))
            }
            FieldKind::Count(relation) => {
                let mut count = relation.clone();
                count.sort.clear();
                Ok(Some(Calculation::Count(Box::new(count))))
            }
            FieldKind::Lookup { relation, field } => {
                add(*field)?;
                Ok(Some(Calculation::Lookup { field: *field, single: self.single(relation), relation: Box::new(relation.clone()) }))
            }
            FieldKind::Link { sheet: linked, .. } => self.sheet(*linked).map(|_| None),
            FieldKind::Text
            | FieldKind::Number
            | FieldKind::Integer
            | FieldKind::Boolean
            | FieldKind::Date
            | FieldKind::DateTime
            | FieldKind::Time
            | FieldKind::Duration
            | FieldKind::Select(_)
            | FieldKind::MultiSelect(_) => Ok(None),
        }
    }

    // --- [FIELDS]

    pub(super) fn sheet(&self, sheet: SheetId) -> Result<&Sheet, ModelError> { self.sheets.get(&sheet).map(|book| &self.books[book].sheets[&sheet]).ok_or(ModelError::MissingSheet(sheet)) }

    pub(super) fn field(&self, sheet: SheetId, field: FieldId) -> Result<&Field, ModelError> { self.sheet(sheet)?.fields.get(&field).ok_or(ModelError::WrongField { sheet, field }) }

    pub(super) fn definition(&self, field: FieldId) -> Result<&Field, ModelError> {
        self.field(*self.fields.get(&field).ok_or(ModelError::Field { field, reason: crate::FieldViolation::Missing })?, field)
    }

    pub(super) fn known(&self, field: FieldId) -> &Field {
        let sheet = self.fields[&field];
        &self.books[&self.sheets[&sheet]].sheets[&sheet].fields[&field]
    }

    pub(super) fn scalar(&self, sheet: SheetId, field: FieldId) -> Result<&Field, ModelError> {
        let definition = self.field(sheet, field)?;
        (!matches!(definition.kind, FieldKind::Link { .. })).then_some(definition).ok_or(ModelError::Field { field, reason: crate::FieldViolation::ExpectedScalar })
    }

    pub(super) fn defaults(&self, sheet: SheetId) -> impl Iterator<Item = (FieldId, &LiteralValue)> {
        self.rules[&sheet].defaults.iter().filter_map(|&id| self.known(id).default.as_ref().map(|value| (id, value)))
    }

    pub(super) fn required(&self, sheet: SheetId) -> impl Iterator<Item = FieldId> + '_ { self.rules[&sheet].required.iter().copied() }

    pub(super) fn calculated(&self, sheet: SheetId) -> impl Iterator<Item = FieldId> + '_ { self.rules[&sheet].calculated.iter().copied() }

    pub(super) fn output<'schema>(&'schema self, field: &'schema Field) -> Output<'schema> {
        let next = |&(source, depth): &(&Field, usize)| match &source.kind {
            FieldKind::Lookup { relation, field: target } => Some((self.known(*target), depth + usize::from(!self.single(relation)))),
            FieldKind::Text
            | FieldKind::Number
            | FieldKind::Integer
            | FieldKind::Boolean
            | FieldKind::Date
            | FieldKind::DateTime
            | FieldKind::Time
            | FieldKind::Duration
            | FieldKind::Select(_)
            | FieldKind::MultiSelect(_)
            | FieldKind::Link { .. }
            | FieldKind::Count(_)
            | FieldKind::Rollup { .. }
            | FieldKind::Formula(_) => None,
        };
        let (source, depth) = iter::successors(next(&(field, 0)), next).last().unwrap_or((field, 0));
        let kind = match &source.kind {
            FieldKind::Count(_) => &FieldKind::Integer,
            kind @ (FieldKind::Text
            | FieldKind::Number
            | FieldKind::Integer
            | FieldKind::Boolean
            | FieldKind::Date
            | FieldKind::DateTime
            | FieldKind::Time
            | FieldKind::Duration
            | FieldKind::Select(_)
            | FieldKind::MultiSelect(_)
            | FieldKind::Link { .. }
            | FieldKind::Lookup { .. }
            | FieldKind::Rollup { .. }
            | FieldKind::Formula(_)) => source.result.as_deref().unwrap_or(kind),
        };
        Output { field, kind, depth }
    }

    // --- [RELATIONS]

    pub(super) fn resolve(&self, origin: SheetId, relation: &Relation, mut watch: impl FnMut(FieldId, usize)) -> Result<SheetId, ModelError> {
        let textual = |kind: &FieldKind| match kind {
            FieldKind::Text | FieldKind::Select(_) => true,
            FieldKind::Number
            | FieldKind::Integer
            | FieldKind::Boolean
            | FieldKind::Date
            | FieldKind::DateTime
            | FieldKind::Time
            | FieldKind::Duration
            | FieldKind::MultiSelect(_)
            | FieldKind::Link { .. }
            | FieldKind::Lookup { .. }
            | FieldKind::Count(_)
            | FieldKind::Rollup { .. }
            | FieldKind::Formula(_) => false,
        };
        let target = relation.via.iter().enumerate().try_fold(origin, |current, (depth, &link)| match link {
            Link::Forward(id) => {
                watch(id, depth);
                self.field(current, id)?.kind.link().map(|(sheet, _)| sheet).ok_or(ModelError::Field { field: id, reason: crate::FieldViolation::ExpectedLink })
            }
            Link::Reverse(id) => {
                watch(id, depth + 1);
                let (sheet, _) = self.definition(id)?.kind.link().ok_or(ModelError::Field { field: id, reason: crate::FieldViolation::ExpectedLink })?;
                (sheet == current).then_some(self.fields[&id]).ok_or(ModelError::WrongField { sheet: current, field: id })
            }
            Link::Match { from, to } => {
                let source = &self.scalar(current, from)?.kind;
                let target = &self.definition(to)?.kind;
                let compatible = mem::discriminant(source) == mem::discriminant(target) || textual(source) && textual(target);
                (compatible && !source.computed() && !matches!(source, FieldKind::MultiSelect(_))).then_some(()).ok_or(ModelError::Keys { from, to })?;
                watch(from, depth);
                watch(to, depth + 1);
                Ok(self.fields[&to])
            }
        })?;
        relation.filter.validate(|input| {
            let (scope, field, depth) = match input {
                Input::Candidate(field) => (target, field, relation.via.len()),
                Input::Origin(field) => (origin, field, 0),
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

    fn single(&self, relation: &Relation) -> bool {
        relation.via.iter().all(|&link| match link {
            Link::Forward(field) => matches!(self.known(field).kind, FieldKind::Link { many: false, .. }),
            Link::Reverse(_) => false,
            Link::Match { to, .. } => self.known(to).unique,
        })
    }

    // --- [RECALCULATION]

    pub(super) fn calculate(&self, before: &State, after: &mut State, changes: &mut Changes, evaluation: &Evaluation, full: bool) {
        let mut dirty = BTreeMap::<usize, IndexSet<RecordId>>::new();
        let mut propagation = Traversal::new(self);
        let mut notify = |field: FieldId, rows: &IndexSet<RecordId>, current: &State, queue: &mut BTreeMap<usize, IndexSet<RecordId>>| {
            let shared = |link: &Link| match link {
                Link::Forward(_) => before.records.ptr_eq(&current.records),
                Link::Reverse(_) => before.incoming.ptr_eq(&current.incoming),
                Link::Match { .. } => before.keys.ptr_eq(&current.keys),
            };
            self.dependents.get(&field).into_iter().flatten().filter_map(|(dependent, path)| Some((self.plan.get_index_of(dependent)?, path))).for_each(|(rank, path)| {
                let pending = queue.entry(rank).or_default();
                current.extend_reachable(rows.iter().copied(), path, &mut propagation, pending);
                (!path.iter().all(shared)).then(|| before.extend_reachable(rows.iter().copied(), path, &mut propagation, pending));
            });
        };
        match (!full).then_some(&*changes) {
            None => dirty.extend(self.plan.keys().enumerate().map(|(rank, id)| (rank, after.rows[&self.fields[id]].iter().copied().collect()))),
            Some(delta) => {
                delta.cells.iter().for_each(|(&id, rows)| notify(id, rows, after, &mut dirty));
                delta.inserted.iter().copied().into_group_map_by(|id| after.records[id].sheet).into_iter().for_each(|(sheet, rows)| {
                    self.calculated(sheet).filter_map(|id| self.plan.get_index_of(&id)).for_each(|rank| dirty.entry(rank).or_default().extend(&rows));
                });
                self.volatile.iter().for_each(|&(rank, owner)| dirty.entry(rank).or_default().extend(&after.rows[&owner]));
            }
        }
        let mut traversal = Traversal::new(self);
        let updated = iter::from_fn(|| {
            let (rank, rows) = dirty.pop_first()?;
            let (&id, operation) = self.plan.get_index(rank)?;
            let result = self.known(id).result.as_deref();
            let recalculated = rows.into_iter().filter(|&row| after.records.contains_key(&row) && operation.update(after, (row, id), result, evaluation, &mut traversal)).collect::<IndexSet<_>>();
            (!full && !recalculated.is_empty()).then(|| notify(id, &recalculated, after, &mut dirty));
            Some((id, recalculated))
        });
        changes.cells.extend(updated.filter(|(_, rows)| !rows.is_empty()));
    }
}
