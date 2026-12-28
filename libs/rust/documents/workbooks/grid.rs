use core::any::Any;
use core::fmt;
use core::mem;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::sync::{Arc, RwLock};

use formualizer_common::{CellAddress, Coord, ExcelError, ExcelErrorKind, LiteralValue};
use formualizer_eval::builtins::load_builtins;
use formualizer_eval::engine::{Engine, EvalConfig};
use formualizer_eval::function::Function;
use formualizer_eval::function_registry;
use formualizer_eval::traits::{EvaluationContext, FunctionProvider, InMemoryRange, NamedRangeResolver, Range, RangeResolver, ReferenceResolver, Resolver, SourceResolver, Table, TableResolver};
use formualizer_parse::parser::{ASTNode, ASTNodeType, ExternalRefKind, ReferenceType, TableReference, TableSpecifier, UnaryOperator};
use indexmap::IndexMap;

use crate::{FieldId, ModelError, RecordId, SheetId, WorkbookId};

// --- [MODULES] -------------------------------------------------------------------------

mod records;

// --- [SOURCES] -------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Source {
    pub workbook: WorkbookId,
    pub sheet: SheetId,
    pub area: Area,
}

#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum Area {
    Cell(Coord),
    Range { first: Coord, last: Coord, headings: Vec<String> },
    Records,
}

impl Area {
    fn coordinates(&self) -> Option<[Coord; 2]> {
        match self {
            Self::Cell(at) => Some([*at; 2]),
            Self::Range { first, last, .. } => Some([*first, *last]),
            Self::Records => None,
        }
    }

    fn shape(&self) -> Shape {
        match self {
            Self::Cell(_) => Shape::Scalar,
            Self::Range { .. } | Self::Records => Shape::Table,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Shape {
    Scalar,
    Table,
}

impl Shape {
    fn define(self, engine: &mut Engine<Sources>, symbol: &str) -> Result<(), ExcelError> {
        match self {
            Self::Scalar => engine.define_source_scalar(symbol, None),
            Self::Table => engine.define_source_table(symbol, None),
        }
    }

    fn set_version(self, engine: &mut Engine<Sources>, symbol: &str, version: Option<u64>) -> Result<(), ExcelError> {
        match self {
            Self::Scalar => engine.set_source_scalar_version(symbol, version),
            Self::Table => engine.set_source_table_version(symbol, version),
        }
    }
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum GridError {
    #[error(transparent)]
    Engine(#[from] ExcelError),
    #[error(transparent)]
    Model(#[from] ModelError),
    #[error("invalid spreadsheet source bounds {first:?} through {last:?}")]
    Bounds { first: Coord, last: Coord },
    #[error("{count} headings for a source range {width} columns wide")]
    Headings { width: u32, count: usize },
    #[error("duplicate or blank source column heading {0:?}")]
    Heading(String),
    #[error("cannot change the kind of workbook source {0:?}")]
    SourceKind(String),
    #[error("workbook {0} has no bound sources")]
    Workbook(WorkbookId),
    #[error("refused workbook {workbook} revision {revision} after publishing revision {published}")]
    Revision { workbook: WorkbookId, revision: u64, published: u64 },
    #[error("publishing workbook {workbook} would materialize {count} cells with a {limit} cell budget")]
    Cells { workbook: WorkbookId, count: u64, limit: u64 },
    #[error("could not read workbook {workbook}, sheet {sheet}, source cell {at:?}")]
    Read { workbook: WorkbookId, sheet: SheetId, at: Coord, source: ExcelError },
    #[error("cannot publish record {record}, field {field} as a grid cell")]
    Record { record: RecordId, field: FieldId, source: ExcelError },
    #[error("a record source needs at least one field")]
    Fields,
}

pub struct Grid {
    engine: Engine<Sources>,
    sources: Sources,
    bindings: BTreeMap<String, Binding>,
    revisions: BTreeMap<WorkbookId, (u64, bool)>,
}

#[derive(Debug)]
struct Binding {
    shape: Shape,
    source: Option<Source>,
    revision: Option<u64>,
    headings: Headings,
}

impl fmt::Debug for Grid {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("Grid").field("bindings", &self.bindings).field("revisions", &self.revisions).finish_non_exhaustive()
    }
}

impl Grid {
    pub fn new(config: EvalConfig) -> Self {
        load_builtins();
        let sources = Sources::default();
        Self { engine: Engine::new(sources.clone(), config), sources, bindings: BTreeMap::new(), revisions: BTreeMap::new() }
    }

    pub fn engine(&self) -> &Engine<Sources> { &self.engine }

    pub fn engine_mut(&mut self) -> &mut Engine<Sources> { &mut self.engine }

    pub fn set_formula(&mut self, at: &CellAddress, mut formula: ASTNode) -> Result<(), ExcelError> {
        bind_external_references(&mut formula)?;
        self.engine.set_cell_formula(&at.sheet, at.row, at.column, formula)
    }

    pub fn bind(&mut self, symbol: &str, mut source: Source) -> Result<(), GridError> {
        match source.area.coordinates() {
            Some([first, last]) if !first.is_valid() || !last.is_valid() || first.row() > last.row() || first.col() > last.col() => {
                return Err(GridError::Bounds { first, last });
            }
            _ => (),
        }
        let headings = match &mut source.area {
            Area::Range { first, last, headings } => {
                let width = last.col() - first.col() + 1;
                (headings.is_empty() || headings.len() == width.saturating_cast::<usize>()).then_some(())
                    .ok_or(GridError::Headings { width, count: headings.len() })?;
                headings.iter_mut().for_each(|name| *name = name.trim().to_owned());
                Headings::new(headings.iter().map(String::as_str))?
            }
            _ => Headings::default(),
        };
        let shape = source.area.shape();
        match self.bindings.get(symbol) {
            Some(binding) if binding.shape != shape => return Err(GridError::SourceKind(symbol.to_owned())),
            Some(binding) if binding.source.as_ref() == Some(&source) => return Ok(()),
            Some(_) => shape.set_version(&mut self.engine, symbol, None),
            None => shape.define(&mut self.engine, symbol),
        }?;
        drop(self.sources.0.write().unwrap_or_else(std::sync::PoisonError::into_inner).remove(symbol));
        drop(self.bindings.insert(symbol.to_owned(), Binding { shape, source: Some(source), revision: None, headings }));
        Ok(())
    }

    pub fn unbind(&mut self, symbol: &str) -> Result<Option<Source>, GridError> {
        let Some(binding) = self.bindings.get_mut(symbol) else { return Ok(None) };
        binding.shape.set_version(&mut self.engine, symbol, None)?;
        drop(self.sources.0.write().unwrap_or_else(std::sync::PoisonError::into_inner).remove(symbol));
        binding.revision = None;
        Ok(binding.source.take())
    }

    pub fn publish(
        &mut self, workbook: WorkbookId, revision: u64, mut read: impl FnMut(SheetId, Coord) -> Result<LiteralValue, ExcelError>,
    ) -> Result<(), GridError> {
        self.check_revision(workbook, revision, true)?;
        let entries = self.bindings.iter().filter_map(|(symbol, binding)| {
            let source = binding.source.as_ref()?;
            let coordinates = source.area.coordinates()?;
            (source.workbook == workbook && binding.revision != Some(revision))
                .then_some(((source.sheet, coordinates), (symbol, binding)))
        });
        let mut captures = IndexMap::<_, Vec<_>>::new();
        for (capture, entry) in entries {
            captures.entry(capture).or_default().push(entry);
        }
        (!captures.is_empty() || self.revisions.contains_key(&workbook)).then_some(()).ok_or(GridError::Workbook(workbook))?;
        let count = captures.keys().map(|(_, [first, last])| {
            u64::from(last.row() - first.row() + 1) * u64::from(last.col() - first.col() + 1)
        }).fold(0, u64::saturating_add);
        self.check_budget(workbook, count)?;
        let mut staged = Vec::new();
        for ((sheet, [first, last]), bindings) in captures {
            let mut cell = |at| read(sheet, at).and_then(single_value)
                .map_err(|source| GridError::Read { workbook, sheet, at, source });
            match bindings.iter().any(|(_, binding)| binding.shape == Shape::Table) {
                false => {
                    let value = Arc::new(cell(first)?);
                    staged.extend(bindings.into_iter().map(|(symbol, _)| (symbol.clone(), Some(Input::Scalar(Arc::clone(&value))))));
                }
                true => {
                    let rows = (first.row()..=last.row()).map(|row| {
                        (first.col()..=last.col()).map(|column| cell(Coord::new(row, column))).collect()
                    }).collect::<Result<Vec<_>, _>>()?;
                    let width = (last.col() - first.col() + 1).saturating_cast::<usize>();
                    let rows = Values { rows: rows.into(), width, column: None };
                    for (symbol, binding) in bindings {
                        let input = match binding.shape {
                            Shape::Scalar => Input::Scalar(Arc::new(rows.get(0, 0)?)),
                            Shape::Table => Input::Table(LinkedTable { headings: binding.headings.clone(), rows: rows.clone() }),
                        };
                        staged.push((symbol.clone(), Some(input)));
                    }
                }
            }
        }
        self.install(workbook, revision, true, staged)
    }

    pub fn disconnect(&mut self, workbook: WorkbookId, revision: u64) -> Result<(), GridError> {
        self.check_revision(workbook, revision, false)?;
        let staged = self.bindings.iter().filter(|(_, binding)| {
            binding.source.as_ref().is_some_and(|source| source.workbook == workbook) && binding.revision != Some(revision)
        }).map(|(symbol, _)| (symbol.clone(), None)).collect::<Vec<_>>();
        (self.revisions.contains_key(&workbook) || !staged.is_empty()).then_some(()).ok_or(GridError::Workbook(workbook))?;
        self.install(workbook, revision, false, staged)
    }

    fn check_revision(&self, workbook: WorkbookId, revision: u64, available: bool) -> Result<(), GridError> {
        match self.revisions.get(&workbook).copied() {
            Some((published, was_available)) if revision < published || revision == published && available != was_available => {
                Err(GridError::Revision { workbook, revision, published })
            }
            _ => Ok(()),
        }
    }

    fn check_budget(&self, workbook: WorkbookId, count: u64) -> Result<(), GridError> {
        let limit = self.engine.materialized_array_cells();
        (count <= limit).then_some(()).ok_or(GridError::Cells { workbook, count, limit })
    }

    fn install(&mut self, workbook: WorkbookId, revision: u64, available: bool, staged: Vec<(String, Option<Input>)>) -> Result<(), GridError> {
        for (symbol, _) in &staged {
            let binding = self.bindings.get_mut(symbol).ok_or_else(|| GridError::SourceKind(symbol.clone()))?;
            binding.shape.set_version(&mut self.engine, symbol, Some(revision))?;
            binding.revision = Some(revision);
        }
        self.sources.0.write().unwrap_or_else(std::sync::PoisonError::into_inner).extend(staged);
        let _ = self.revisions.insert(workbook, (revision, available));
        Ok(())
    }
}

fn bind_external_references(formula: &mut ASTNode) -> Result<(), ExcelError> {
    let external_range = |node: &ASTNode| {
        matches!(&node.node_type, ASTNodeType::Reference { reference: ReferenceType::External(external), .. } if matches!(external.kind, ExternalRefKind::Range { .. }))
    };
    let intersection = || ExcelError::new(ExcelErrorKind::NImpl).with_message("implicit intersection needs the original external cell positions");
    let mut nodes = vec![formula];
    while let Some(node) = nodes.pop() {
        match &mut node.node_type {
            ASTNodeType::Reference { reference, .. } => match reference {
                ReferenceType::External(external) => {
                    let name = mem::take(&mut external.raw);
                    *reference = match external.kind {
                        ExternalRefKind::Cell { .. } => ReferenceType::NamedRange(name),
                        ExternalRefKind::Range { .. } => ReferenceType::Table(TableReference { name, specifier: Some(TableSpecifier::Data) }),
                    };
                }
                _ => (),
            },
            ASTNodeType::UnaryOp { op: UnaryOperator::ImplicitIntersection, expr } if external_range(expr) => return Err(intersection()),
            ASTNodeType::Function { name, args } if
                (name.eq_ignore_ascii_case("SINGLE") || name.eq_ignore_ascii_case("_xlfn.SINGLE"))
                && matches!(args.as_slice(), [argument] if external_range(argument)) =>
            {
                return Err(intersection());
            }
            ASTNodeType::UnaryOp { expr, .. } => nodes.push(expr),
            ASTNodeType::BinaryOp { left, right, .. } => nodes.extend([left.as_mut(), right.as_mut()]),
            ASTNodeType::Function { args, .. } => nodes.extend(args),
            ASTNodeType::Call { callee, args } => {
                nodes.push(callee);
                nodes.extend(args);
            }
            ASTNodeType::Array(rows) => nodes.extend(rows.iter_mut().flatten()),
            ASTNodeType::Literal(_) | ASTNodeType::Omitted => (),
        }
    }
    Ok(())
}

fn single_value(value: LiteralValue) -> Result<LiteralValue, ExcelError> {
    match value {
        LiteralValue::Pending => Err(ExcelError::new(ExcelErrorKind::Ref).with_message("source cell requires recalculation")),
        LiteralValue::Array(_) => Err(ExcelError::new(ExcelErrorKind::Value).with_message("source must supply a single cell")),
        LiteralValue::Error(error) if error.kind == ExcelErrorKind::Cancelled => Err(error),
        value => Ok(value.finite_or_num_error()),
    }
}

// --- [RESOLVER] ------------------------------------------------------------------------

#[derive(Debug, Clone, Default)]
pub struct Sources(Arc<RwLock<BTreeMap<String, Option<Input>>>>);

#[derive(Debug, Clone)]
enum Input {
    Scalar(Arc<LiteralValue>),
    Table(LinkedTable),
}

impl Input {
    fn table(headings: Headings, rows: Vec<Vec<LiteralValue>>, width: usize) -> Self {
        Self::Table(LinkedTable { headings, rows: Values { rows: rows.into(), width, column: None } })
    }
}

impl Sources {
    fn get(&self, name: &str) -> Result<Input, ExcelError> {
        self.0.read().unwrap_or_else(std::sync::PoisonError::into_inner).get(name).and_then(Clone::clone)
            .ok_or_else(|| ExcelError::new(ExcelErrorKind::Ref).with_message(format!("unavailable workbook source {name:?}")))
    }
}

impl EvaluationContext for Sources {}
impl Resolver for Sources {}

impl ReferenceResolver for Sources {
    fn resolve_cell_reference(&self, _: Option<&str>, _: u32, _: u32) -> Result<LiteralValue, ExcelError> { Err(ExcelErrorKind::Ref.into()) }
}

impl RangeResolver for Sources {
    fn resolve_range_reference(&self, _: Option<&str>, _: Option<u32>, _: Option<u32>, _: Option<u32>, _: Option<u32>) -> Result<Box<dyn Range>, ExcelError> {
        Err(ExcelErrorKind::Ref.into())
    }
}

impl NamedRangeResolver for Sources {
    fn resolve_named_range_reference(&self, _: &str) -> Result<Vec<Vec<LiteralValue>>, ExcelError> { Err(ExcelErrorKind::Name.into()) }
}

impl TableResolver for Sources {
    fn resolve_table_reference(&self, _: &TableReference) -> Result<Box<dyn Table>, ExcelError> { Err(ExcelErrorKind::Ref.into()) }
}

impl FunctionProvider for Sources {
    fn planning_semantic_revision(&self) -> Option<u64> { Some(function_registry::semantic_epoch()) }

    fn get_function(&self, namespace: &str, name: &str) -> Option<Arc<dyn Function>> { function_registry::get(namespace, name) }

    fn get_function_for_planning(&self, namespace: &str, name: &str) -> Option<Arc<dyn Function>> { function_registry::get_for_planning(namespace, name) }
}

impl SourceResolver for Sources {
    fn resolve_source_scalar(&self, name: &str) -> Result<LiteralValue, ExcelError> {
        match self.get(name)? {
            Input::Scalar(value) => Ok((*value).clone()),
            Input::Table(_) => Err(ExcelErrorKind::Ref.into()),
        }
    }

    fn resolve_source_table(&self, name: &str) -> Result<Box<dyn Table>, ExcelError> {
        match self.get(name)? {
            Input::Scalar(_) => Err(ExcelErrorKind::Ref.into()),
            Input::Table(table) => Ok(Box::new(table)),
        }
    }
}

// --- [TABLES] --------------------------------------------------------------------------

#[derive(Debug, Clone, Default)]
struct Headings(Arc<IndexMap<String, String>>);

impl Headings {
    fn new<'a>(names: impl IntoIterator<Item = &'a str>) -> Result<Self, GridError> {
        let names = names.into_iter();
        let mut indexed = IndexMap::with_capacity(names.size_hint().0);
        for name in names {
            let trimmed = name.trim();
            match indexed.entry(trimmed.to_lowercase()) {
                indexmap::map::Entry::Vacant(entry) if !trimmed.is_empty() => { let _ = entry.insert(trimmed.to_owned()); }
                _ => return Err(GridError::Heading(name.to_owned())),
            }
        }
        Ok(Self(Arc::new(indexed)))
    }
}

#[derive(Debug, Clone)]
struct LinkedTable {
    headings: Headings,
    rows: Values,
}

impl LinkedTable {
    fn column(&self, name: &str) -> Result<usize, ExcelError> {
        self.headings.0.get_index_of(&name.trim().to_lowercase()).ok_or_else(|| ExcelErrorKind::Ref.into())
    }
}

impl Table for LinkedTable {
    fn get_cell(&self, row: usize, column: &str) -> Result<LiteralValue, ExcelError> { self.rows.get(row, self.column(column)?) }

    fn get_column(&self, column: &str) -> Result<Box<dyn Range>, ExcelError> {
        Ok(Box::new(Values { rows: Arc::clone(&self.rows.rows), width: 1, column: Some(self.column(column)?) }))
    }

    fn columns(&self) -> Vec<String> { self.headings.0.values().cloned().collect() }

    fn data_height(&self) -> usize { self.rows.rows.len() }

    fn has_headers(&self) -> bool { !self.headings.0.is_empty() }

    fn headers_row(&self) -> Option<Box<dyn Range>> {
        self.has_headers().then(|| -> Box<dyn Range> { Box::new(InMemoryRange::new(vec![self.headings.0.values().cloned().map(LiteralValue::Text).collect()])) })
    }

    fn data_body(&self) -> Option<Box<dyn Range>> { Some(Box::new(self.rows.clone())) }

    fn clone_box(&self) -> Box<dyn Table> { Box::new(self.clone()) }
}

#[derive(Debug, Clone)]
struct Values {
    rows: Arc<[Vec<LiteralValue>]>,
    width: usize,
    column: Option<usize>,
}

impl Range for Values {
    fn get(&self, row: usize, col: usize) -> Result<LiteralValue, ExcelError> {
        let index = match self.column {
            Some(index) if col == 0 => index,
            Some(_) => return Err(ExcelErrorKind::Ref.into()),
            None => col,
        };
        self.rows.get(row).and_then(|values| values.get(index)).cloned().ok_or_else(|| ExcelErrorKind::Ref.into())
    }

    fn dimensions(&self) -> (usize, usize) {
        (self.rows.len(), self.width)
    }

    fn materialise(&self) -> Cow<'_, [Vec<LiteralValue>]> {
        match self.column {
            Some(_) => Cow::Owned(self.iter_rows().collect()),
            None => Cow::Borrowed(&self.rows),
        }
    }

    fn as_any(&self) -> &dyn Any { self }
}
