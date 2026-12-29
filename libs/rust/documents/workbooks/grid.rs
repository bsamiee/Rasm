use core::any::Any;
use core::borrow::Borrow;
use core::iter;
use core::mem::{self, DropGuard};
use core::task::{Poll, ready};
use std::borrow::Cow;
use std::collections::btree_map::Entry;
use std::collections::{BTreeMap, HashSet};
use std::sync::Arc;
use std::sync::nonpoison::RwLock;

use formualizer_common::{CellAddress, Coord, ExcelError, ExcelErrorKind, LiteralValue, RangeAddress};
use formualizer_eval::engine::authority::geom::Rect;
use formualizer_eval::engine::authority::level_index::LevelIndex;
use formualizer_eval::engine::{Engine, EvalConfig, EvaluationStop, EvaluationTarget, RecalcJobOptions};
use formualizer_eval::function::Function;
use formualizer_eval::function_registry;
use formualizer_eval::traits::{EvaluationContext, FunctionProvider, InMemoryRange, NamedRangeResolver, Range, RangeResolver, ReferenceResolver, Resolver, SourceResolver, Table, TableResolver};
use formualizer_parse::parser::{ASTNode, ASTNodeType, ExternalRefKind, ReferenceType, TableReference, TableSpecifier, UnaryOperator};
use futures::{StreamExt, stream};
use futures_core::stream::{FusedStream, Stream};
use indexmap::IndexMap;

use self::recalculation::{Frame, FrameError};
use crate::views::Selection;
use crate::{Content, FieldId, ModelError, RecordId, SheetId, WorkbookId};

// --- [MODULES] -------------------------------------------------------------------------

pub mod recalculation;
mod records;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [BINDINGS]

#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum Area {
    Cell(Coord),
    Range { first: Coord, last: Coord, headings: Vec<String> },
    Records,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Source {
    pub workbook: WorkbookId,
    pub sheet: SheetId,
    pub area: Area,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum NameError {
    #[display("is a duplicate or blank column heading")]
    Heading,
    #[display("is bound to a different source kind")]
    SourceKind,
    #[display("is duplicate or empty")]
    Symbol,
    #[display("requires a selection for this revision")]
    MissingSelection,
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum BindingError {
    #[error(transparent)]
    Engine(#[from] ExcelError),
    #[error(transparent)]
    Model(#[from] ModelError),
    #[error("invalid spreadsheet source bounds {first:?} through {last:?}")]
    Bounds { first: Coord, last: Coord },
    #[error("{count} headings for a source range {width} columns wide")]
    Headings { width: u32, count: usize },
    #[error("source name {name:?} {reason}")]
    Name { name: String, reason: NameError },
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

#[derive(Clone, Default)]
struct Binding {
    source: Option<Arc<Source>>,
    revision: Option<u64>,
    headings: Option<Arc<IndexMap<String, String>>>,
    rows: Option<Arc<[Vec<LiteralValue>]>>,
}

impl Binding {
    fn pending(&self, workbook: WorkbookId, revision: u64) -> Option<&Source> { self.source.as_deref().filter(|source| source.workbook == workbook && self.revision != Some(revision)) }

    fn table(&self) -> Option<LinkedTable> { Some(LinkedTable { headings: self.headings.clone()?, rows: self.rows.clone()?, column: None }) }

    fn refresh(&self, engine: &mut Engine<Sources>, symbol: &str, revision: Option<u64>) -> Result<(), ExcelError> {
        match self.headings {
            _ if self.revision == revision => engine.invalidate_source(symbol),
            Some(_) => engine.set_source_table_version(symbol, revision),
            None => engine.set_source_scalar_version(symbol, revision),
        }
    }
}

// --- [TABLES]

#[derive(Debug, Clone)]
struct LinkedTable {
    headings: Arc<IndexMap<String, String>>,
    rows: Arc<[Vec<LiteralValue>]>,
    column: Option<usize>,
}

impl PartialEq for LinkedTable {
    fn eq(&self, other: &Self) -> bool {
        self.column == other.column
            && self.headings.iter().eq(other.headings.iter())
            && self.rows.len() == other.rows.len()
            && self.rows.iter().zip(other.rows.iter()).all(|(left, right)| {
                left.len() == right.len()
                    && iter::zip(left, right).all(|(left, right)| match (left, right) {
                        (LiteralValue::Number(left), LiteralValue::Number(right)) => left.to_bits() == right.to_bits(),
                        _ => left == right,
                    })
            })
    }
}

impl LinkedTable {
    fn column(&self, name: &str) -> Result<usize, ExcelError> { self.headings.get_index_of(&name.trim().to_lowercase()).ok_or_else(|| ExcelErrorKind::Ref.into()) }
}

impl Table for LinkedTable {
    fn get_cell(&self, row: usize, column: &str) -> Result<LiteralValue, ExcelError> { self.get(row, self.column(column)?) }

    fn get_column(&self, column: &str) -> Result<Box<dyn Range>, ExcelError> { Ok(Box::new(Self { column: Some(self.column(column)?), ..self.clone() })) }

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
        let index = self.column.map_or(Some(col), |index| (col == 0).then_some(index));
        index.and_then(|index| self.rows.get(row)?.get(index)).cloned().ok_or_else(|| ExcelErrorKind::Ref.into())
    }

    fn dimensions(&self) -> (usize, usize) { (self.rows.len(), self.column.map_or_else(|| self.rows.first().map_or(self.headings.len(), Vec::len), |_| 1)) }

    fn materialise(&self) -> Cow<'_, [Vec<LiteralValue>]> {
        match self.column {
            Some(_) => Cow::Owned(self.iter_rows().collect()),
            None => Cow::Borrowed(&self.rows),
        }
    }

    fn as_any(&self) -> &dyn Any { self }
}

// --- [RESOLUTION]

#[derive(Clone, Default, derive_more::Debug)]
#[debug("Sources {{ count: {}, .. }}", self.bindings.read().len())]
pub struct Sources {
    bindings: Arc<RwLock<BTreeMap<String, Binding>>>,
}

impl Sources {
    fn get<T>(&self, name: &str, resolve: impl FnOnce(&Binding) -> Option<T>) -> Result<T, ExcelError> {
        self.bindings.read().get(name).and_then(resolve).ok_or_else(|| ExcelError::new(ExcelErrorKind::Ref).with_message(format!("unavailable workbook source {name:?}")))
    }
}

impl EvaluationContext for Sources {}
impl Resolver for Sources {}

impl ReferenceResolver for Sources {
    fn resolve_cell_reference(&self, sheet: Option<&str>, row: u32, col: u32) -> Result<LiteralValue, ExcelError> {
        Err(ExcelError::new(ExcelErrorKind::Ref).with_message(format!("unbound cell {sheet:?} at row {row}, column {col}")))
    }
}

impl RangeResolver for Sources {
    fn resolve_range_reference(&self, sheet: Option<&str>, sr: Option<u32>, sc: Option<u32>, er: Option<u32>, ec: Option<u32>) -> Result<Box<dyn Range>, ExcelError> {
        Err(ExcelError::new(ExcelErrorKind::Ref).with_message(format!("unbound range {sheet:?} from ({sr:?}, {sc:?}) to ({er:?}, {ec:?})")))
    }
}

impl NamedRangeResolver for Sources {
    fn resolve_named_range_reference(&self, name: &str) -> Result<Vec<Vec<LiteralValue>>, ExcelError> { Err(ExcelError::new(ExcelErrorKind::Name).with_message(format!("unknown range {name:?}"))) }
}

impl TableResolver for Sources {
    fn resolve_table_reference(&self, tref: &TableReference) -> Result<Box<dyn Table>, ExcelError> { Err(ExcelError::new(ExcelErrorKind::Ref).with_message(format!("unbound table {:?}", tref.name))) }
}

impl FunctionProvider for Sources {
    fn planning_semantic_revision(&self) -> Option<u64> { Some(function_registry::semantic_epoch()) }

    fn get_function(&self, ns: &str, name: &str) -> Option<Arc<dyn Function>> { function_registry::get(ns, name) }

    fn get_function_for_planning(&self, namespace: &str, name: &str) -> Option<Arc<dyn Function>> { function_registry::get_for_planning(namespace, name) }
}

impl SourceResolver for Sources {
    fn source_scalar_version(&self, name: &str) -> Option<u64> { self.bindings.read().get(name).filter(|binding| binding.headings.is_none())?.revision }

    fn resolve_source_scalar(&self, name: &str) -> Result<LiteralValue, ExcelError> {
        self.get(name, |binding| binding.rows.as_ref().filter(|_| binding.headings.is_none())?.first()?.first().cloned())
    }

    fn source_table_version(&self, name: &str) -> Option<u64> { self.bindings.read().get(name).filter(|binding| binding.headings.is_some())?.revision }

    fn resolve_source_table(&self, name: &str) -> Result<Box<dyn Table>, ExcelError> { Ok(Box::new(self.get(name, Binding::table)?)) }
}

// --- [PUBLICATION]

#[derive(Default)]
struct Captures {
    index: LevelIndex,
    locations: Vec<u32>,
    tables: Vec<(Rect, Arc<[Vec<LiteralValue>]>)>,
}

impl Captures {
    fn read(&mut self, bounds: Rect, mut read: impl FnMut(Coord) -> Result<LiteralValue, BindingError>) -> Result<Arc<[Vec<LiteralValue>]>, BindingError> {
        let mut overlaps = Vec::new();
        self.index.query(&bounds.as_box(), &mut |id| overlaps.push(&self.tables[id.saturating_cast::<usize>()]));
        let mut cell = |row, column| {
            overlaps
                .iter()
                .find(|(area, _)| area.contains(row, column))
                .map_or_else(|| read(Coord::new(row, column)), |(area, cells)| Ok(cells[(row - area.r0).saturating_cast::<usize>()][(column - area.c0).saturating_cast::<usize>()].clone()))
        };
        let rows: Arc<[_]> = (bounds.r0..=bounds.r1).map(|row| (bounds.c0..=bounds.c1).map(|column| cell(row, column)).collect()).collect::<Result<Vec<Vec<_>>, _>>()?.into();
        self.locations.push(0);
        self.index.insert(bounds.as_box(), self.tables.len().saturating_cast(), &mut self.locations);
        self.tables.push((bounds, rows.clone()));
        Ok(rows)
    }
}

#[derive(derive_more::Debug)]
pub struct Grid {
    #[debug(skip)]
    engine: Engine<Sources>,
    sources: Sources,
    revisions: BTreeMap<WorkbookId, (u64, bool)>,
}

impl Grid {
    #[must_use]
    pub fn new(config: EvalConfig) -> Self {
        let sources = Sources::default();
        Self { engine: Engine::new(sources.clone(), config), sources, revisions: BTreeMap::new() }
    }

    pub const fn engine(&self) -> &Engine<Sources> { &self.engine }

    pub const fn engine_mut(&mut self) -> &mut Engine<Sources> { &mut self.engine }

    pub fn set_formula(&mut self, at: &CellAddress, mut formula: ASTNode) -> Result<(), ExcelError> {
        bind_external_references(&mut formula)?;
        self.engine.set_cell_formula(&at.sheet, at.row, at.column, formula)
    }

    pub fn bind(&mut self, symbol: &str, mut source: Source) -> Result<(), BindingError> {
        let headings = match &mut source.area {
            Area::Cell(at) => at.is_valid().then_some(None).ok_or(BindingError::Bounds { first: *at, last: *at })?,
            Area::Records => Some(Arc::default()),
            Area::Range { first, last, headings } => {
                (first.is_valid() && last.is_valid() && first.row() <= last.row() && first.col() <= last.col()).then_some(()).ok_or(BindingError::Bounds { first: *first, last: *last })?;
                let width = last.col() - first.col() + 1;
                (headings.is_empty() || headings.len() == width.saturating_cast::<usize>()).then_some(()).ok_or(BindingError::Headings { width, count: headings.len() })?;
                headings.iter_mut().for_each(|name| *name = name.trim().to_owned());
                Some(index_headings(headings.iter().map(String::as_str))?)
            }
        };
        let binding = Binding { source: Some(Arc::new(source)), headings, ..Binding::default() };
        match self.sources.bindings.write().entry(symbol.to_owned()) {
            Entry::Occupied(entry) if entry.get().headings.is_some() != binding.headings.is_some() => Err(BindingError::Name { name: symbol.to_owned(), reason: NameError::SourceKind }),
            Entry::Occupied(entry) if entry.get().source == binding.source => Ok(()),
            Entry::Occupied(mut entry) => {
                entry.get().refresh(&mut self.engine, symbol, None)?;
                *entry.get_mut() = binding;
                Ok(())
            }
            Entry::Vacant(entry) => {
                match binding.headings {
                    None => self.engine.define_source_scalar(symbol, None),
                    Some(_) => self.engine.define_source_table(symbol, None),
                }?;
                entry.insert(binding);
                Ok(())
            }
        }
    }

    pub fn unbind(&mut self, symbol: &str) -> Result<Option<Source>, BindingError> {
        let mut sources = self.sources.bindings.write();
        match sources.get_mut(symbol) {
            Some(binding) if binding.source.is_some() => {
                binding.refresh(&mut self.engine, symbol, None)?;
                binding.revision = None;
                binding.rows = None;
                Ok(binding.source.take().map(Arc::unwrap_or_clone))
            }
            _ => Ok(None),
        }
    }

    pub fn publish(
        &mut self,
        workbook: WorkbookId,
        revision: u64,
        selections: &[(&str, &Selection<'_>)],
        read: impl FnMut(SheetId, Coord) -> Result<LiteralValue, ExcelError>,
    ) -> Result<(), BindingError> {
        self.publish_with(workbook, revision, selections, read, records::unsupported)
    }

    pub fn publish_with(
        &mut self,
        workbook: WorkbookId,
        revision: u64,
        selections: &[(&str, &Selection<'_>)],
        mut read: impl FnMut(SheetId, Coord) -> Result<LiteralValue, ExcelError>,
        mut render: impl FnMut(RecordId, FieldId, Content<'_>) -> Result<LiteralValue, ExcelError>,
    ) -> Result<(), BindingError> {
        self.check_revision(workbook, revision, true)?;
        let mut captures = IndexMap::<_, Vec<_>>::new();
        {
            let sources = self.sources.bindings.read();
            let mut records = HashSet::with_capacity(selections.len());
            selections.iter().try_for_each(|&(symbol, selection)| {
                let sheet = selection.sheet;
                (selection.workspace.owner(sheet)? == workbook && selection.workspace.revision() == selections[0].1.workspace.revision())
                    .then_some(())
                    .ok_or_else(|| BindingError::Selection { symbol: symbol.to_owned(), workbook })?;
                (!symbol.is_empty() && records.insert(symbol)).then_some(()).ok_or_else(|| BindingError::Name { name: symbol.to_owned(), reason: NameError::Symbol })?;
                match sources.get(symbol) {
                    Some(binding) if binding.headings.is_none() => Err(BindingError::Name { name: symbol.to_owned(), reason: NameError::SourceKind }),
                    Some(binding) if binding.source.as_deref().is_some_and(|source| source != &Source { workbook, sheet, area: Area::Records }) =>
                        Err(BindingError::Selection { symbol: symbol.to_owned(), workbook }),
                    _ => Ok(()),
                }
            })?;
            sources.iter().filter_map(|(symbol, binding)| Some((symbol, binding, binding.pending(workbook, revision)?))).try_for_each(|(symbol, binding, source)| {
                let mut capture = |bounds| {
                    captures.entry((source.sheet, bounds)).or_default().push((symbol.clone(), binding.clone()));
                    Ok(())
                };
                match source.area {
                    Area::Cell(at) => capture(Rect::cell(at.row(), at.col())),
                    Area::Range { first, last, .. } => capture(Rect::new(first.row(), first.col(), last.row(), last.col())),
                    Area::Records => records.contains(symbol.as_str()).then_some(()).ok_or_else(|| BindingError::Name { name: symbol.clone(), reason: NameError::MissingSelection }),
                }
            })?
        };
        let count = captures.keys().map(|(_, bounds)| bounds.area()).fold(0, u64::saturating_add);
        self.check_budget(workbook, selections.iter().try_fold(count, |count, (_, selection)| records::cells(selection).map(|cells| count.saturating_add(cells)))?)?;
        let mut staged = Vec::with_capacity(captures.len() + selections.len());
        let mut sheets = BTreeMap::<SheetId, Captures>::new();
        captures.into_iter().try_for_each(|((sheet, bounds), bindings)| {
            let rows = sheets.entry(sheet).or_default().read(bounds, |at| read(sheet, at).and_then(single_value).map_err(|source| BindingError::Read { workbook, sheet, at, source }))?;
            staged.extend(bindings.into_iter().map(|(symbol, binding)| (symbol, Binding { rows: Some(rows.clone()), ..binding })));
            Ok::<_, BindingError>(())
        })?;
        selections.iter().try_for_each(|&(symbol, selection)| {
            staged.push((symbol.to_owned(), records::project(workbook, selection, &mut render)?));
            Ok::<_, BindingError>(())
        })?;
        self.install(workbook, revision, true, staged)
    }

    pub fn publish_selection(&mut self, symbol: &str, revision: u64, selection: &Selection<'_>) -> Result<(), BindingError> {
        self.publish_selection_with(symbol, revision, selection, records::unsupported)
    }

    pub fn publish_selection_with(
        &mut self,
        symbol: &str,
        revision: u64,
        selection: &Selection<'_>,
        render: impl FnMut(RecordId, FieldId, Content<'_>) -> Result<LiteralValue, ExcelError>,
    ) -> Result<(), BindingError> {
        let workbook = selection.workspace.owner(selection.sheet)?;
        self.check_revision(workbook, revision, true)?;
        self.check_budget(workbook, records::cells(selection)?)?;
        match self.sources.bindings.read().get(symbol) {
            Some(binding) if binding.headings.is_none() => Err(BindingError::Name { name: symbol.to_owned(), reason: NameError::SourceKind }),
            _ => Ok(()),
        }?;
        self.install(workbook, revision, true, vec![(symbol.to_owned(), records::project(workbook, selection, render)?)])
    }

    pub fn disconnect(&mut self, workbook: WorkbookId, revision: u64) -> Result<(), BindingError> {
        self.check_revision(workbook, revision, false)?;
        let staged = self
            .sources
            .bindings
            .read()
            .iter()
            .filter(|(_, binding)| binding.pending(workbook, revision).is_some())
            .map(|(symbol, binding)| (symbol.clone(), Binding { rows: None, ..binding.clone() }))
            .collect();
        self.install(workbook, revision, false, staged)
    }

    fn check_revision(&self, workbook: WorkbookId, revision: u64, available: bool) -> Result<(), BindingError> {
        match self.revisions.get(&workbook).copied() {
            Some((published, was_available)) if revision < published || revision == published && available != was_available => Err(BindingError::Revision { workbook, revision, published }),
            _ => Ok(()),
        }
    }

    fn check_budget(&self, workbook: WorkbookId, count: u64) -> Result<(), BindingError> {
        let limit = self.engine.materialized_array_cells();
        (count <= limit).then_some(()).ok_or(BindingError::Cells { workbook, count, limit })
    }

    fn install(&mut self, workbook: WorkbookId, revision: u64, available: bool, mut staged: Vec<(String, Binding)>) -> Result<(), BindingError> {
        (!staged.is_empty() || self.revisions.contains_key(&workbook)).then_some(()).ok_or(BindingError::Workbook(workbook))?;
        let mut sources = self.sources.bindings.write();
        staged.retain_mut(|(symbol, binding)| {
            binding.revision = Some(revision);
            sources.get(symbol).is_none_or(|old| old.revision != binding.revision || old.source != binding.source || old.table() != binding.table())
        });
        staged.iter().try_for_each(|(symbol, binding)| match sources.entry(symbol.clone()) {
            Entry::Occupied(_) => Ok(()),
            Entry::Vacant(entry) => {
                self.engine.define_source_table(symbol, None)?;
                entry.insert(Binding { headings: binding.headings.clone(), ..Binding::default() });
                Ok::<_, ExcelError>(())
            }
        })?;
        staged.iter().try_for_each(|(symbol, binding)| sources[symbol].refresh(&mut self.engine, symbol, binding.revision))?;
        sources.extend(staged);
        _ = self.revisions.insert(workbook, (revision, available));
        Ok(())
    }

    pub fn recalculate<V, T>(
        &mut self,
        mut options: RecalcJobOptions,
        mut requests: impl Stream<Item = (V, EvaluationStop)> + Unpin,
        mut project: impl FnMut(Frame<'_>) -> T,
    ) -> Result<impl FusedStream<Item = Result<T, FrameError>>, FrameError>
    where
        V: Borrow<RangeAddress>,
    {
        let mut targets = mem::take(&mut options.initial_priority);
        targets.iter().try_for_each(|target| match target {
            EvaluationTarget::Cell { row, col, .. } => CellAddress::new(String::new(), *row, *col).map(drop),
            EvaluationTarget::Range(range) => recalculation::bounds(range).map(|_| ()),
            _ => Ok(()),
        })?;
        let collect_deltas = options.collect_deltas;
        self.engine.begin_recalc(options)?;
        let mut job = Some(DropGuard::new(self, |grid| drop(grid.engine.cancel_recalc())));
        let mut previous = None;
        let mut step = move |grid: &mut Self, (viewport, stop): (V, EvaluationStop)| -> Result<T, FrameError> {
            let visible = viewport.borrow();
            let sheet = grid.engine.sheet_id(&visible.sheet).ok_or_else(|| FrameError::Sheet(visible.sheet.clone()))?;
            let bounds = recalculation::bounds(visible)?;
            let location = (sheet, bounds);
            let moved = previous.replace(location) != Some(location);
            moved
                .then(|| {
                    targets.push(EvaluationTarget::Range(visible.clone()));
                    let priority = grid.engine.prioritize_recalc(&targets);
                    drop(targets.pop());
                    priority
                })
                .transpose()?;
            let report = grid.engine.step_recalc(stop)?;
            let repaint_all = moved || !collect_deltas || report.changed.overflow_sheets.contains(&sheet);
            Ok(project(Frame { grid, visible, report, sheet, bounds, repaint_all }))
        };
        Ok(StreamExt::fuse(stream::poll_fn(move |context| match job.as_mut() {
            None => Poll::Ready(None),
            Some(active) => {
                let response = ready!(requests.poll_next_unpin(context)).map(|request| step(active, request));
                drop(job.take_if(|grid| !matches!(response, Some(Ok(_))) || !grid.engine.has_active_recalc_job()));
                Poll::Ready(response)
            }
        })))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn bind_external_references(formula: &mut ASTNode) -> Result<(), ExcelError> {
    let external_range =
        |node: &ASTNode| matches!(&node.node_type, ASTNodeType::Reference { reference: ReferenceType::External(external), .. } if matches!(external.kind, ExternalRefKind::Range { .. }));
    let intersection = || ExcelError::new(ExcelErrorKind::NImpl).with_message("implicit intersection needs the original external cell positions");
    let mut nodes = vec![formula];
    let bind = |reference: &mut ReferenceType| {
        let bound = match reference {
            ReferenceType::External(external) => {
                let name = mem::take(&mut external.raw);
                Some(match external.kind {
                    ExternalRefKind::Cell { .. } => ReferenceType::NamedRange(name),
                    ExternalRefKind::Range { .. } => ReferenceType::Table(TableReference { name, specifier: Some(TableSpecifier::Data) }),
                })
            }
            _ => None,
        };
        bound.into_iter().for_each(|value| *reference = value);
    };
    iter::from_fn(|| {
        let node = nodes.pop()?;
        Some(match &mut node.node_type {
            ASTNodeType::UnaryOp { op: UnaryOperator::ImplicitIntersection, expr } if external_range(expr) => Err(intersection()),
            ASTNodeType::Function { name, args }
                if args.as_array::<1>().is_some_and(|[arg]| external_range(arg)) && (name.eq_ignore_ascii_case("SINGLE") || name.eq_ignore_ascii_case("_xlfn.SINGLE")) =>
                Err(intersection()),
            other => {
                match other {
                    ASTNodeType::UnaryOp { expr, .. } => nodes.push(expr),
                    ASTNodeType::BinaryOp { left, right, .. } => nodes.extend([left.as_mut(), right.as_mut()]),
                    ASTNodeType::Function { args, .. } => nodes.extend(args),
                    ASTNodeType::Call { callee, args } => nodes.extend(iter::once(callee.as_mut()).chain(args)),
                    ASTNodeType::Array(rows) => nodes.extend(rows.iter_mut().flatten()),
                    ASTNodeType::Reference { reference, .. } => bind(reference),
                    ASTNodeType::Literal(_) | ASTNodeType::Omitted => (),
                }
                Ok(())
            }
        })
    })
    .try_for_each(core::convert::identity)
}

fn index_headings<'name>(mut names: impl Iterator<Item = &'name str>) -> Result<Arc<IndexMap<String, String>>, BindingError> {
    let mut indexed = IndexMap::with_capacity(names.size_hint().0);
    names.try_for_each(|name| {
        let trimmed = name.trim();
        (!trimmed.is_empty() && indexed.insert(trimmed.to_lowercase(), trimmed.to_owned()).is_none())
            .then_some(())
            .ok_or_else(|| BindingError::Name { name: name.to_owned(), reason: NameError::Heading })
    })?;
    Ok(Arc::new(indexed))
}

fn single_value(value: LiteralValue) -> Result<LiteralValue, ExcelError> {
    match value {
        LiteralValue::Pending => Err(ExcelError::new(ExcelErrorKind::Ref).with_message("source cell requires recalculation")),
        LiteralValue::Array(_) => Err(ExcelError::new(ExcelErrorKind::Value).with_message("source must supply a single cell")),
        LiteralValue::Error(error) if error.kind == ExcelErrorKind::Cancelled => Err(error),
        value => Ok(value.finite_or_num_error()),
    }
}
