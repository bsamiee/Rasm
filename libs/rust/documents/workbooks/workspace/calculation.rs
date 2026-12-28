use core::hash::{BuildHasher, BuildHasherDefault};
use std::collections::{HashMap, HashSet};
use std::hash::DefaultHasher;

use formualizer_common::LiteralValue;
use indexmap::{IndexMap, IndexSet};
use itertools::Itertools;
use petgraph::stable_graph::StableDiGraph;
use rasm_graphs::dependencies::{DependencyError, evaluation};

use super::relations::Traversal;
use super::{Changes, State};
use crate::formulas::{Compiled, Evaluation};
use crate::{Field, FieldId, FieldKind, Link, ModelError, RecordId, Sheet, SheetId, Workbook, WorkbookId};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Default)]
pub(super) struct Schema {
    pub(super) books: IndexMap<WorkbookId, Workbook>,
    pub(super) sheets: IndexMap<SheetId, WorkbookId>,
    pub(super) fields: IndexMap<FieldId, SheetId>,
    pub(super) indexed: HashSet<FieldId>,
    order: Vec<FieldId>,
    formulas: HashMap<FieldId, Compiled>,
    dependents: HashMap<FieldId, Vec<(FieldId, Vec<Link>)>>,
}

// --- [SCHEMA] --------------------------------------------------------------------------

impl Schema {
    pub(super) fn sheet(&self, sheet: SheetId) -> Result<&Sheet, ModelError> {
        self.sheets.get(&sheet).map(|book| &self.books[book].sheets[&sheet]).ok_or(ModelError::MissingSheet(sheet))
    }

    pub(super) fn field(&self, sheet: SheetId, field: FieldId) -> Result<&Field, ModelError> {
        self.sheet(sheet)?.fields.get(&field).ok_or(ModelError::WrongField { sheet, field })
    }

    pub(super) fn definition(&self, field: FieldId) -> Result<&Field, ModelError> {
        self.field(*self.fields.get(&field).ok_or(ModelError::MissingField(field))?, field)
    }

    pub(super) fn known(&self, field: FieldId) -> &Field {
        let sheet = self.fields[&field];
        &self.books[&self.sheets[&sheet]].sheets[&sheet].fields[&field]
    }

    pub(super) fn scalar(&self, sheet: SheetId, field: FieldId) -> Result<&Field, ModelError> {
        let definition = self.field(sheet, field)?;
        (!matches!(definition.kind, FieldKind::Link { .. })).then_some(definition).ok_or(ModelError::Link(field))
    }

    pub(super) fn compile(mut books: IndexMap<WorkbookId, Workbook>) -> Result<Self, ModelError> {
        let mut schema = Self::default();
        for (&book, workbook) in &mut books {
            for (&sheet, table) in &mut workbook.sheets {
                schema.sheets.insert(sheet, book).is_none().then_some(()).ok_or(ModelError::DuplicateSheet(sheet))?;
                for (&id, field) in &mut table.fields {
                    schema.fields.insert(id, sheet).is_none().then_some(()).ok_or(ModelError::DuplicateField(id))?;
                    let linked = matches!(field.kind, FieldKind::Link { .. });
                    let calculated = field.kind.computed();
                    (!(calculated && field.required || (calculated || linked) && (field.unique || field.default.is_some())))
                        .then_some(()).ok_or(ModelError::Definition(id))?;
                    field.default = field.default.take().map(|value| field.kind.normalized(value).ok_or(ModelError::Definition(id))).transpose()?;
                    schema.indexed.extend(field.unique.then_some(id));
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
        for (&sheet, &book) in &self.sheets {
            let table = &self.books[&book].sheets[&sheet];
            table.primary.map(|id| self.scalar(sheet, id)).transpose()?;
            for (&id, field) in &table.fields {
                let formula = match &field.kind {
                    FieldKind::Formula(formula) | FieldKind::Rollup { formula, .. } => Some(formula.compile().map_err(|source| ModelError::Formula { field: id, source: Box::new(source) })?),
                    FieldKind::Link { sheet, .. } => {
                        self.sheet(*sheet)?;
                        None
                    }
                    _ => None,
                };
                let mut inputs = Vec::new();
                let target = match field.kind.relation() {
                    Some(relation) => {
                        let target = self.resolve(sheet, relation, |source, depth| inputs.push((source, depth)))?;
                        self.indexed.extend(relation.via.iter().filter_map(|link| match link {
                            Link::Match { from, to } => Some([*from, *to]),
                            _ => None,
                        }).flatten());
                        target
                    }
                    None => sheet,
                };
                let path = field.kind.relation().map_or(&[][..], |relation| relation.via.as_slice());
                let projection = match field.kind {
                    FieldKind::Lookup { field, .. } => Some(field),
                    _ => None,
                };
                for source in formula.iter().flat_map(Compiled::dependencies).chain(projection) {
                    self.scalar(target, source)?;
                    inputs.push((source, path.len()));
                }
                for (source, depth) in inputs.into_iter().unique() {
                    graph.add_edge(nodes[&source], nodes[&id], ());
                    let backward = path[..depth].iter().rev().map(|link| link.inverse()).collect();
                    self.dependents.entry(source).or_default().push((id, backward));
                }
                self.formulas.extend(formula.map(|program| (id, program)));
            }
        }
        let schedule = evaluation(graph).map_err(|error| {
            let member = |node: petgraph::stable_graph::NodeIndex| self.fields.get_index(node.index()).map(|(&field, _)| field);
            ModelError::Cycle(match error {
                DependencyError::Cycle { paths } => paths.iter().flat_map(|path| path.as_ref().left().into_iter().flatten().copied()).filter_map(member).collect(),
                DependencyError::Refused { nodes, .. } => nodes.iter().copied().filter_map(member).collect(),
            })
        })?;
        self.order = schedule.nodes_iter().map(|node| schedule.inner()[node]).filter(|&id| self.definition(id).is_ok_and(|field| field.kind.computed())).collect();
        Ok(())
    }
}

// --- [RECALCULATION] -------------------------------------------------------------------

impl Schema {
    pub(super) fn calculate(&self, before: &State, after: &mut State, changes: &mut Changes, evaluation: &Evaluation, full: bool) {
        let mut dirty = HashMap::<FieldId, IndexSet<RecordId>>::new();
        let mut propagation = Traversal::new(self);
        let mut notify = |field: FieldId, rows: &IndexSet<RecordId>, after: &State, dirty: &mut HashMap<FieldId, IndexSet<RecordId>>| {
            for (dependent, path) in self.dependents.get(&field).into_iter().flatten() {
                let pending = dirty.entry(*dependent).or_default();
                match path.as_slice() {
                    [] => pending.extend(rows),
                    path => [before, after].into_iter().for_each(|state| state.extend_reachable(rows.iter().copied(), path, &mut propagation, pending)),
                }
            }
        };
        changes.cells.iter().for_each(|(&id, rows)| notify(id, rows, after, &mut dirty));
        let added = changes.inserted.iter().copied().into_group_map_by(|id| after.records[id].sheet);

        let mut traversal = Traversal::new(self);
        for &id in &self.order {
            let owner = self.fields[&id];
            let field = &self.books[&self.sheets[&owner]].sheets[&owner].fields[&id];
            let formula = self.formulas.get(&id);
            let mut requested = dirty.remove(&id).unwrap_or_default();
            match full || formula.is_some_and(Compiled::is_volatile) {
                true => requested.extend(&after.rows[&owner]),
                false => requested.extend(added.get(&owner).into_iter().flatten()),
            }
            let mut changed = IndexSet::new();
            for row in requested {
                let Some(record) = after.records.get(&row) else { continue };
                let key = (row, id);
                let result = match (formula, &field.kind) {
                    (Some(program), kind) => {
                        let rows = kind.relation().map(|relation| after.related_rows(row, relation, &mut traversal).collect::<Vec<_>>());
                        let seed = BuildHasherDefault::<DefaultHasher>::default().hash_one((evaluation.seed, key));
                        program.evaluate_with(&Evaluation { seed, ..*evaluation }, |input| {
                            rows.as_ref().map_or_else(|| after.value(row, input).clone(), |rows| after.column(rows, input))
                        })
                    }
                    (None, FieldKind::Lookup { relation, field }) => LiteralValue::Array(after.related_rows(row, relation, &mut traversal).map(|target| vec![after.value(target, *field).clone()]).collect()),
                    (None, FieldKind::Count(relation)) => LiteralValue::Int(after.related_rows(row, relation, &mut traversal).count().saturating_cast()),
                    _ => LiteralValue::Empty,
                };
                (record.sheet == owner && after.value(row, id) != &result).then(|| {
                    after.computed.insert(key, result);
                    changed.insert(row);
                });
            }
            (!changed.is_empty()).then(|| {
                notify(id, &changed, after, &mut dirty);
                changes.cells.insert(id, changed);
            });
        }
    }
}
