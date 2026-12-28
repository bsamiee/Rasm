use core::any::Any;
use core::fmt;
use core::mem;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::collections::btree_map::Entry;
use std::sync::{Arc, RwLock, RwLockReadGuard, RwLockWriteGuard};

use formualizer_common::{CellAddress, Coord, ExcelError, ExcelErrorKind, LiteralValue};
use formualizer_eval::builtins::load_builtins;
use formualizer_eval::engine::authority::geom::Rect;
use formualizer_eval::engine::authority::level_index::LevelIndex;
use formualizer_eval::engine::{Engine, EvalConfig};
use formualizer_eval::function::Function;
use formualizer_eval::function_registry;
use formualizer_eval::traits::{EvaluationContext, FunctionProvider, InMemoryRange, NamedRangeResolver, Range, RangeResolver, ReferenceResolver, Resolver, SourceResolver, Table, TableResolver};
use formualizer_parse::parser::{ASTNode, ASTNodeType, ExternalRefKind, ReferenceType, TableReference, TableSpecifier, UnaryOperator};
use indexmap::IndexMap;

use crate::views::Selection;
use crate::{Content, FieldId, ModelError, RecordId, SheetId, WorkbookId};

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
    fn define(self, engine: &mut Engine<Sources>, symbol: &str, revision: Option<u64>) -> Result<(), ExcelError> {
        match self {
            Self::Scalar => engine.define_source_scalar(symbol, revision),
            Self::Table => engine.define_source_table(symbol, revision),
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
    #[error("duplicate or empty workbook source {0:?}")]
    Symbol(String),
    #[error("record source {0:?} needs a selection for this revision")]
    MissingSelection(String),
    #[error("selection {symbol:?} does not match the source or snapshot for workbook {workbook}")]
    Selection { symbol: String, workbook: WorkbookId },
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
    revisions: BTreeMap<WorkbookId, (u64, bool)>,
}

#[derive(Clone)]
struct Binding {
    shape: Shape,
    source: Option<Arc<Source>>,
    revision: Option<u64>,
    headings: Arc<IndexMap<String, String>>,
    rows: Option<Arc<[Vec<LiteralValue>]>>,
}

impl Binding {
    fn table(&self) -> Option<LinkedTable> {
        self.rows.as_ref().map(|rows| LinkedTable { headings: Arc::clone(&self.headings), rows: Arc::clone(rows), column: None })
    }

    fn refresh(&self, engine: &mut Engine<Sources>, symbol: &str, revision: Option<u64>) -> Result<(), ExcelError> {
        match self.revision == revision {
            true => engine.invalidate_source(symbol),
            false => self.shape.set_version(engine, symbol, revision),
        }
    }
}

impl fmt::Debug for Grid {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("Grid").field("sources", &self.sources).field("revisions", &self.revisions).finish_non_exhaustive()
    }
}

impl Grid {
    pub fn new(config: EvalConfig) -> Self {
        load_builtins();
        let sources = Sources::default();
        Self { engine: Engine::new(sources.clone(), config), sources, revisions: BTreeMap::new() }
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
                Arc::new(index_headings(headings.iter().map(String::as_str))?)
            }
            _ => Arc::default(),
        };
        let binding = Binding { shape: source.area.shape(), source: Some(Arc::new(source)), revision: None, headings, rows: None };
        match self.sources.write().entry(symbol.to_owned()) {
            Entry::Occupied(entry) if entry.get().shape != binding.shape => Err(GridError::SourceKind(symbol.to_owned())),
            Entry::Occupied(entry) if entry.get().source == binding.source => Ok(()),
            Entry::Occupied(mut entry) => {
                entry.get().refresh(&mut self.engine, symbol, None)?;
                *entry.get_mut() = binding;
                Ok(())
            }
            Entry::Vacant(entry) => {
                binding.shape.define(&mut self.engine, symbol, None)?;
                entry.insert(binding);
                Ok(())
            }
        }
    }

    pub fn unbind(&mut self, symbol: &str) -> Result<Option<Source>, GridError> {
        let mut sources = self.sources.write();
        let Some(binding) = sources.get_mut(symbol).filter(|binding| binding.source.is_some()) else { return Ok(None) };
        binding.refresh(&mut self.engine, symbol, None)?;
        binding.revision = None;
        binding.rows = None;
        Ok(binding.source.take().map(Arc::unwrap_or_clone))
    }

    pub fn publish(
        &mut self, workbook: WorkbookId, revision: u64, selections: &[(&str, &Selection<'_>)],
        read: impl FnMut(SheetId, Coord) -> Result<LiteralValue, ExcelError>,
    ) -> Result<(), GridError> {
        self.publish_with(workbook, revision, selections, read, records::unsupported)
    }

    pub fn publish_with(
        &mut self, workbook: WorkbookId, revision: u64, selections: &[(&str, &Selection<'_>)],
        mut read: impl FnMut(SheetId, Coord) -> Result<LiteralValue, ExcelError>,
        mut render: impl FnMut(RecordId, FieldId, Content<'_>) -> Result<LiteralValue, ExcelError>,
    ) -> Result<(), GridError> {
        self.check_revision(workbook, revision, true)?;
        let mut captures = IndexMap::<_, Vec<_>>::new();
        let mut records = IndexMap::with_capacity(selections.len());
        {
            let sources = self.sources.read();
            selections.iter().try_for_each(|&(symbol, selection)| {
                let sheet = selection.sheet;
                (selection.workspace.owner(sheet)? == workbook && selection.workspace.revision() == selections[0].1.workspace.revision())
                    .then_some(()).ok_or_else(|| GridError::Selection { symbol: symbol.to_owned(), workbook })?;
                (!symbol.is_empty() && records.insert(symbol, selection).is_none())
                    .then_some(()).ok_or_else(|| GridError::Symbol(symbol.to_owned()))?;
                match sources.get(symbol) {
                    Some(binding) if binding.shape != Shape::Table => Err(GridError::SourceKind(symbol.to_owned())),
                    Some(binding) if binding.source.as_deref().is_some_and(|source| source != &Source { workbook, sheet, area: Area::Records }) =>
                        Err(GridError::Selection { symbol: symbol.to_owned(), workbook }),
                    _ => Ok(()),
                }
            })?;
            sources.iter().filter_map(|(symbol, binding)| {
                binding.source.as_ref().filter(|source| source.workbook == workbook && binding.revision != Some(revision))
                    .map(|source| (symbol, binding, source))
            }).try_for_each(|(symbol, binding, source)| match source.area.coordinates() {
                Some([first, last]) => {
                    let bounds = Rect::new(first.row(), first.col(), last.row(), last.col());
                    captures.entry((source.sheet, bounds)).or_default().push((symbol.clone(), binding.clone()));
                    Ok(())
                }
                None => records.contains_key(symbol.as_str()).then_some(()).ok_or_else(|| GridError::MissingSelection(symbol.clone())),
            })?;
        }
        let count = captures.keys().map(|(_, bounds)| bounds.area()).fold(0, u64::saturating_add);
        self.check_budget(workbook, records.values().try_fold(count, |count, selection| records::cells(selection).map(|cells| count.saturating_add(cells)))?)?;
        let mut staged = Vec::new();
        let mut sheets = BTreeMap::<SheetId, Captures>::new();
        captures.into_iter().try_for_each(|((sheet, bounds), bindings)| {
            let rows = sheets.entry(sheet).or_default().read(bounds, |at| {
                read(sheet, at).and_then(single_value).map_err(|source| GridError::Read { workbook, sheet, at, source })
            })?;
            staged.extend(bindings.into_iter().map(|(symbol, binding)| (symbol, Binding { rows: Some(Arc::clone(&rows)), ..binding })));
            Ok::<_, GridError>(())
        })?;
        records.into_iter().try_for_each(|(symbol, selection)| {
            staged.push((symbol.to_owned(), records::project(workbook, selection, &mut render)?));
            Ok::<_, GridError>(())
        })?;
        self.install(workbook, revision, true, staged)
    }

    pub fn disconnect(&mut self, workbook: WorkbookId, revision: u64) -> Result<(), GridError> {
        self.check_revision(workbook, revision, false)?;
        let staged = self.sources.read().iter().filter(|(_, binding)| {
            binding.source.as_ref().is_some_and(|source| source.workbook == workbook) && binding.revision != Some(revision)
        }).map(|(symbol, binding)| (symbol.clone(), Binding { rows: None, ..binding.clone() })).collect();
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

    fn install(&mut self, workbook: WorkbookId, revision: u64, available: bool, mut staged: Vec<(String, Binding)>) -> Result<(), GridError> {
        (!staged.is_empty() || self.revisions.contains_key(&workbook)).then_some(()).ok_or(GridError::Workbook(workbook))?;
        let mut sources = self.sources.write();
        staged.retain_mut(|(symbol, binding)| {
            binding.revision = Some(revision);
            sources.get(symbol).is_none_or(|old| old.revision != binding.revision || old.source != binding.source || old.table() != binding.table())
        });
        let (existing, new): (Vec<_>, Vec<_>) = staged.into_iter().partition(|(symbol, _)| sources.contains_key(symbol));
        new.iter().try_for_each(|(symbol, binding)| {
            binding.shape.define(&mut self.engine, symbol, binding.revision)?;
            drop(sources.insert(symbol.clone(), Binding { source: None, rows: None, ..binding.clone() }));
            Ok::<_, ExcelError>(())
        })?;
        existing.iter().try_for_each(|(symbol, binding)| sources[symbol].refresh(&mut self.engine, symbol, binding.revision))?;
        sources.extend(existing.into_iter().chain(new));
        let _ = self.revisions.insert(workbook, (revision, available));
        Ok(())
    }
}

#[derive(Default)]
struct Captures {
    index: LevelIndex,
    locations: Vec<u32>,
    tables: Vec<(Rect, Arc<[Vec<LiteralValue>]>)>,
}

impl Captures {
    fn read(&mut self, bounds: Rect, mut read: impl FnMut(Coord) -> Result<LiteralValue, GridError>) -> Result<Arc<[Vec<LiteralValue>]>, GridError> {
        let mut overlaps = Vec::new();
        self.index.query(&bounds.as_box(), &mut |id| overlaps.push(&self.tables[id.saturating_cast::<usize>()]));
        let mut cell = |row, column| {
            overlaps.iter().find(|(area, _)| area.contains(row, column)).map_or_else(
                || read(Coord::new(row, column)),
                |(area, cells)| Ok(cells[(row - area.r0).saturating_cast::<usize>()][(column - area.c0).saturating_cast::<usize>()].clone()),
            )
        };
        let rows: Arc<[_]> = (bounds.r0..=bounds.r1).map(|row| {
            (bounds.c0..=bounds.c1).map(|column| cell(row, column)).collect()
        }).collect::<Result<Vec<Vec<_>>, _>>()?.into();
        self.locations.push(0);
        self.index.insert(bounds.as_box(), self.tables.len().saturating_cast(), &mut self.locations);
        self.tables.push((bounds, Arc::clone(&rows)));
        Ok(rows)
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

#[derive(Clone, Default)]
pub struct Sources(Arc<RwLock<BTreeMap<String, Binding>>>);

impl Sources {
    fn read(&self) -> RwLockReadGuard<'_, BTreeMap<String, Binding>> {
        self.0.read().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn write(&self) -> RwLockWriteGuard<'_, BTreeMap<String, Binding>> {
        self.0.write().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn version(&self, name: &str, shape: Shape) -> Option<u64> {
        self.read().get(name).filter(|binding| binding.shape == shape && binding.source.is_some())?.revision
    }

    fn get(&self, name: &str, shape: Shape) -> Result<LinkedTable, ExcelError> {
        self.read().get(name).filter(|binding| binding.shape == shape).and_then(Binding::table)
            .ok_or_else(|| ExcelError::new(ExcelErrorKind::Ref).with_message(format!("unavailable workbook source {name:?}")))
    }
}

impl fmt::Debug for Sources {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("Sources").field("count", &self.read().len()).finish_non_exhaustive()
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
    fn source_scalar_version(&self, name: &str) -> Option<u64> { self.version(name, Shape::Scalar) }

    fn resolve_source_scalar(&self, name: &str) -> Result<LiteralValue, ExcelError> {
        self.get(name, Shape::Scalar)?.get(0, 0)
    }

    fn source_table_version(&self, name: &str) -> Option<u64> { self.version(name, Shape::Table) }

    fn resolve_source_table(&self, name: &str) -> Result<Box<dyn Table>, ExcelError> {
        Ok(Box::new(self.get(name, Shape::Table)?))
    }
}

// --- [TABLES] --------------------------------------------------------------------------

fn index_headings<'a>(names: impl IntoIterator<Item = &'a str>) -> Result<IndexMap<String, String>, GridError> {
    let names = names.into_iter();
    let mut indexed = IndexMap::with_capacity(names.size_hint().0);
    for name in names {
        let trimmed = name.trim();
        match indexed.entry(trimmed.to_lowercase()) {
            indexmap::map::Entry::Vacant(entry) if !trimmed.is_empty() => { let _ = entry.insert(trimmed.to_owned()); }
            _ => return Err(GridError::Heading(name.to_owned())),
        }
    }
    Ok(indexed)
}

#[derive(Debug, Clone)]
struct LinkedTable {
    headings: Arc<IndexMap<String, String>>,
    rows: Arc<[Vec<LiteralValue>]>,
    column: Option<usize>,
}

impl PartialEq for LinkedTable {
    fn eq(&self, other: &Self) -> bool {
        self.column == other.column && self.headings.iter().eq(other.headings.iter()) && self.rows.len() == other.rows.len()
            && self.rows.iter().zip(other.rows.iter()).all(|(left, right)| left.len() == right.len()
                && left.iter().zip(right).all(|(left, right)| match (left, right) {
                    (LiteralValue::Number(left), LiteralValue::Number(right)) => left.to_bits() == right.to_bits(),
                    _ => left == right,
                }))
    }
}

impl LinkedTable {
    fn column(&self, name: &str) -> Result<usize, ExcelError> {
        self.headings.get_index_of(&name.trim().to_lowercase()).ok_or_else(|| ExcelErrorKind::Ref.into())
    }
}

impl Table for LinkedTable {
    fn get_cell(&self, row: usize, column: &str) -> Result<LiteralValue, ExcelError> { self.get(row, self.column(column)?) }

    fn get_column(&self, column: &str) -> Result<Box<dyn Range>, ExcelError> {
        Ok(Box::new(Self { column: Some(self.column(column)?), ..self.clone() }))
    }

    fn columns(&self) -> Vec<String> { self.headings.values().cloned().collect() }

    fn data_height(&self) -> usize { self.rows.len() }

    fn has_headers(&self) -> bool { !self.headings.is_empty() }

    fn headers_row(&self) -> Option<Box<dyn Range>> {
        self.has_headers().then(|| -> Box<dyn Range> { Box::new(InMemoryRange::new(vec![self.headings.values().cloned().map(LiteralValue::Text).collect()])) })
    }

    fn data_body(&self) -> Option<Box<dyn Range>> { Some(Box::new(self.clone())) }

    fn clone_box(&self) -> Box<dyn Table> { Box::new(self.clone()) }
}

impl Range for LinkedTable {
    fn get(&self, row: usize, col: usize) -> Result<LiteralValue, ExcelError> {
        let index = match self.column {
            Some(index) if col == 0 => index,
            Some(_) => return Err(ExcelErrorKind::Ref.into()),
            None => col,
        };
        self.rows.get(row).and_then(|values| values.get(index)).cloned().ok_or_else(|| ExcelErrorKind::Ref.into())
    }

    fn dimensions(&self) -> (usize, usize) {
        let width = match self.column {
            Some(_) => 1,
            None => self.rows.first().map_or(self.headings.len(), Vec::len),
        };
        (self.rows.len(), width)
    }

    fn materialise(&self) -> Cow<'_, [Vec<LiteralValue>]> {
        match self.column {
            Some(_) => Cow::Owned(self.iter_rows().collect()),
            None => Cow::Borrowed(&self.rows),
        }
    }

    fn as_any(&self) -> &dyn Any { self }
}
