use core::cmp::Ordering;
use core::iter;
use core::ops::ControlFlow;
use std::collections::HashSet;

use formualizer_common::LiteralValue;
use indexmap::IndexMap;
use itertools::{Either, Itertools as _};
use num_order::NumOrd;
use serde::ser::SerializeStruct as _;
use serde::{Deserialize, Serialize, Serializer};
use uuid::Uuid;

use crate::{Content, Field, FieldId, FieldKind, ModelError, Output, Record, RecordId, Relation, SheetId, Workspace};

// --- [MODULES] -------------------------------------------------------------------------

pub mod live;
pub mod pivot;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub enum Filter {
    All(Vec<Self>),
    Any(Vec<Self>),
    Not(Box<Self>),
    Compare { field: FieldId, comparison: Comparison, value: LiteralValue },
    CompareOrigin { field: FieldId, comparison: Comparison, origin: FieldId },
    Linked { field: FieldId, record: Option<RecordId> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Input {
    Candidate(FieldId),
    Origin(FieldId),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub enum Comparison {
    Equal,
    NotEqual,
    Less,
    LessOrEqual,
    Greater,
    GreaterOrEqual,
    Contains,
    Intersects,
    StartsWith,
    EndsWith,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Sort {
    pub field: FieldId,
    #[serde(default)]
    pub descending: bool,
    #[serde(default)]
    pub blanks_first: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum GroupBy {
    Value(FieldId),
    Members(FieldId),
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct View {
    pub source: Option<Uuid>,
    pub filter: Filter,
    pub sort: Vec<Sort>,
    pub group: Vec<GroupBy>,
    pub fields: Option<Vec<FieldId>>,
}

#[derive(Debug)]
pub struct Selection<'workspace> {
    pub(super) workspace: &'workspace Workspace,
    pub mut(self) sheet: SheetId,
    pub mut(self) fields: Vec<FieldId>,
    pub mut(self) rows: Vec<RecordId>,
    pub mut(self) dimensions: Vec<GroupBy>,
    pub mut(self) groups: IndexMap<Vec<Content<'workspace>>, Vec<RecordId>>,
}

impl Serialize for Selection<'_> {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error> where S: Serializer {
        let mut selection = serializer.serialize_struct("Selection", 5)?;
        selection.serialize_field("sheet", &self.sheet)?;
        selection.serialize_field("fields", &self.fields)?;
        selection.serialize_field("rows", &self.rows)?;
        selection.serialize_field("dimensions", &self.dimensions)?;
        selection.serialize_field("groups", self.groups.as_slice())?;
        selection.end()
    }
}

pub(super) struct SortColumn<'schema> {
    spec: Sort,
    output: Output<'schema>,
}

impl Default for Filter {
    fn default() -> Self { Self::All(Vec::new()) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PREDICATES]

impl Filter {
    pub fn fields(&self) -> impl Iterator<Item = FieldId> + '_ {
        self.inputs().filter_map(|input| match input {
            Input::Candidate(field) => Some(field),
            Input::Origin(_) => None,
        })
    }

    pub fn inputs(&self) -> impl Iterator<Item = Input> + '_ {
        self.leaves()
            .flat_map(|leaf| match leaf {
                Self::CompareOrigin { field, origin, .. } => [Some(Input::Candidate(*field)), Some(Input::Origin(*origin))],
                Self::Compare { field, .. } | Self::Linked { field, .. } => [Some(Input::Candidate(*field)), None],
                _ => [None, None],
            })
            .flatten()
            .unique()
    }

    pub(super) fn origin_fields(&self) -> impl Iterator<Item = FieldId> + '_ {
        self.leaves()
            .filter_map(|leaf| match leaf {
                Self::CompareOrigin { origin, .. } => Some(*origin),
                _ => None,
            })
            .unique()
    }

    pub(super) fn validate<'schema>(&self, mut binding: impl FnMut(Input) -> Result<&'schema Field, ModelError>) -> Result<(), ModelError> {
        self.leaves().try_for_each(|leaf| {
            let linked = |field: &Field| matches!(field.kind, FieldKind::Link { .. });
            match leaf {
                Self::Compare { field, .. } => (!linked(binding(Input::Candidate(*field))?)).ok_or(ModelError::Link(*field)),
                Self::Linked { field, .. } => linked(binding(Input::Candidate(*field))?).ok_or(ModelError::ExpectedLink(*field)),
                Self::CompareOrigin { field, comparison, origin } => {
                    let first = linked(binding(Input::Candidate(*field))?);
                    let second = linked(binding(Input::Origin(*origin))?);
                    match (first, second, comparison) {
                        (false, false, _) | (true, true, Comparison::Equal | Comparison::NotEqual | Comparison::Intersects) => Ok(()),
                        _ => Err(ModelError::Keys { from: *origin, to: *field }),
                    }
                }
                _ => Ok(()),
            }
        })
    }

    fn leaves(&self) -> impl Iterator<Item = &Self> {
        let mut first = Some(self);
        let mut remaining = Vec::new();
        iter::from_fn(move || {
            loop {
                match first.take().or_else(|| remaining.pop())? {
                    Self::All(filters) | Self::Any(filters) => remaining.extend(filters.iter().rev()),
                    Self::Not(filter) => remaining.push(filter),
                    leaf @ (Self::Compare { .. } | Self::CompareOrigin { .. } | Self::Linked { .. }) => break Some(leaf),
                }
            }
        })
    }

    #[must_use]
    pub fn matches<'value, T>(&self, mut read: impl FnMut(Input) -> T) -> bool
    where T: Into<Content<'value>> {
        self.try_matches(|field| Ok::<_, !>(read(field))).unwrap_or_else(|never| match never {})
    }

    pub fn try_matches<'value, T, E>(&self, mut read: impl FnMut(Input) -> Result<T, E>) -> Result<bool, E>
    where T: Into<Content<'value>> {
        self.evaluate(&mut |field| read(field).map(Into::into))
    }

    pub(super) fn candidate_matches<'value, T>(&self, mut read: impl FnMut(FieldId) -> T) -> Result<bool, ModelError>
    where T: Into<Content<'value>> {
        self.try_matches(|input| match input {
            Input::Candidate(field) => Ok(read(field)),
            Input::Origin(field) => Err(ModelError::Origin(field)),
        })
    }

    fn evaluate<'value, E>(&self, read: &mut impl FnMut(Input) -> Result<Content<'value>, E>) -> Result<bool, E> {
        match self {
            Self::Not(filter) => filter.evaluate(read).map(core::ops::Not::not),
            Self::Compare { field, comparison, value } => read(Input::Candidate(*field)).map(|actual| matches!(actual, Content::Value(actual) if comparison.test(actual, value))),
            Self::CompareOrigin { field, comparison, origin } => {
                let first = read(Input::Candidate(*field))?;
                let second = read(Input::Origin(*origin))?;
                Ok(comparison.compare(first, second))
            }
            Self::Linked { field, record } => read(Input::Candidate(*field)).map(|actual| match actual {
                Content::Links(targets) => record.as_ref().map_or(targets.is_empty(), |record| targets.contains(record)),
                Content::Value(_) => false,
            }),
            Self::All(filters) | Self::Any(filters) => {
                let identity = matches!(self, Self::All(_));
                match filters.iter().try_for_each(|filter| match filter.evaluate(read) {
                    Ok(value) if value == identity => ControlFlow::Continue(()),
                    settled => ControlFlow::Break(settled),
                }) {
                    ControlFlow::Continue(()) => Ok(identity),
                    ControlFlow::Break(settled) => settled,
                }
            }
        }
    }
}

impl Comparison {
    fn compare(self, left: Content<'_>, right: Content<'_>) -> bool {
        match (left, right) {
            (Content::Value(left), Content::Value(right)) => self.test(left, right),
            (Content::Links(left), Content::Links(right)) => match self {
                Self::Equal => left == right,
                Self::NotEqual => left != right,
                Self::Intersects => left.iter().any(|record| right.contains(record)),
                _ => false,
            },
            _ => false,
        }
    }

    fn test(self, left: &LiteralValue, right: &LiteralValue) -> bool {
        match (self, left, right) {
            (Self::Equal, ..) => same_value(left, right),
            (Self::NotEqual, ..) => !same_value(left, right),
            (Self::Contains, LiteralValue::Array(values), _) => values.iter().flatten().any(|value| same_value(value, right)),
            (Self::Contains, LiteralValue::Text(left), LiteralValue::Text(right)) => left.contains(right.as_str()),
            (Self::StartsWith, LiteralValue::Text(left), LiteralValue::Text(right)) => left.starts_with(right.as_str()),
            (Self::EndsWith, LiteralValue::Text(left), LiteralValue::Text(right)) => left.ends_with(right.as_str()),
            (Self::Intersects, LiteralValue::Array(left), LiteralValue::Array(right)) => left.iter().flatten().any(|value| right.iter().flatten().any(|other| same_value(value, other))),
            (Self::Contains | Self::Intersects | Self::StartsWith | Self::EndsWith, ..) => false,
            (comparison, ..) => matches!(
                (comparison, scalar_order(left, right)),
                (Self::Less | Self::LessOrEqual, Some(Ordering::Less))
                    | (Self::Greater | Self::GreaterOrEqual, Some(Ordering::Greater))
                    | (Self::LessOrEqual | Self::GreaterOrEqual, Some(Ordering::Equal))
            ),
        }
    }
}

fn same_value(left: &LiteralValue, right: &LiteralValue) -> bool { scalar_order(left, right).map_or_else(|| left == right, Ordering::is_eq) }

fn scalar_order(left: &LiteralValue, right: &LiteralValue) -> Option<Ordering> {
    match (left, right) {
        (LiteralValue::Int(left), LiteralValue::Int(right)) => Some(left.cmp(right)),
        (LiteralValue::Number(left), LiteralValue::Number(right)) => left.partial_cmp(right),
        (LiteralValue::Int(left), LiteralValue::Number(right)) => NumOrd::num_partial_cmp(left, right),
        (LiteralValue::Number(left), LiteralValue::Int(right)) => NumOrd::num_partial_cmp(left, right),
        (LiteralValue::Text(left), LiteralValue::Text(right)) => Some(left.cmp(right)),
        (LiteralValue::Boolean(left), LiteralValue::Boolean(right)) => Some(left.cmp(right)),
        (LiteralValue::Date(left), LiteralValue::Date(right)) => Some(left.cmp(right)),
        (LiteralValue::DateTime(left), LiteralValue::DateTime(right)) => Some(left.cmp(right)),
        (LiteralValue::Time(left), LiteralValue::Time(right)) => Some(left.cmp(right)),
        (LiteralValue::Duration(left), LiteralValue::Duration(right)) => Some(left.cmp(right)),
        _ => None,
    }
}

// --- [SELECTION]

impl View {
    pub fn select<'workspace>(&self, data: &'workspace Workspace, sheet: SheetId) -> Result<Selection<'workspace>, ModelError> { self.project(data, sheet, data.rows(sheet)?, None) }

    pub fn select_from<'workspace>(&self, data: &'workspace Workspace, sheet: SheetId, candidates: impl IntoIterator<Item = RecordId>) -> Result<Selection<'workspace>, ModelError> {
        self.project(data, sheet, candidates.into_iter().unique(), None)
    }

    pub fn select_related<'workspace>(&self, data: &'workspace Workspace, record: RecordId, relation: &Relation) -> Result<Selection<'workspace>, ModelError> {
        let (sheet, rows) = data.related_records(record, relation)?;
        self.project(data, sheet, rows.into_iter(), Some(record))
    }

    pub fn candidates<'workspace>(&self, data: &'workspace Workspace, origin: RecordId, link: FieldId) -> Result<Selection<'workspace>, ModelError> {
        let source = data.record(origin)?;
        let FieldKind::Link { sheet, .. } = data.field(source.sheet, link)?.kind else { return Err(ModelError::ExpectedLink(link)) };
        let linked = source.links.get(&link).into_iter().flatten().copied().collect::<HashSet<_>>();
        self.project(data, sheet, data.rows(sheet)?.filter(|id| !linked.contains(id)), Some(origin))
    }

    fn in_scope(&self, data: &Workspace, id: RecordId) -> bool { self.source.as_ref().is_none_or(|source| data.state.members.get(&id) == Some(source)) }

    fn project<'workspace>(&self, data: &'workspace Workspace, sheet: SheetId, candidates: impl Iterator<Item = RecordId>, origin: Option<RecordId>) -> Result<Selection<'workspace>, ModelError> {
        let schema = data.sheet(sheet)?;
        let bind = |field| schema.fields.get(&field).ok_or(ModelError::WrongField { sheet, field });
        let fields = match &self.fields {
            Some(fields) => {
                fields.iter().copied().try_for_each(|field| bind(field).map(drop))?;
                fields.clone()
            }
            None => schema.fields.keys().copied().collect(),
        };
        let origin = origin.map(|id| data.record(id).and_then(|row| data.sheet(row.sheet).map(|schema| ((id, row), schema)))).transpose()?;
        let origins = self
            .filter
            .origin_fields()
            .map(|field| {
                let (row, schema) = origin.ok_or(ModelError::Origin(field))?;
                let definition = schema.fields.get(&field).ok_or(ModelError::WrongField { sheet: row.1.sheet, field })?;
                Ok((field, (definition, data.state.content_from(row, (field, definition)))))
            })
            .collect::<Result<IndexMap<_, _>, ModelError>>()?;
        self.filter.validate(|input| match input {
            Input::Candidate(field) => bind(field),
            Input::Origin(field) => Ok(origins[&field].0),
        })?;
        let dimensions = self.group.iter().copied().map(|group| bind(group.field()).map(|definition| (group, definition))).collect::<Result<Vec<_>, _>>()?;
        let sort = self.bind_sort(data, sheet)?;
        let rows = candidates
            .map(|id| {
                let row = data.record(id)?;
                (row.sheet == sheet).ok_or(ModelError::WrongSheet { record: id, sheet })?;
                let row = (id, row);
                Ok((self.in_scope(data, id)
                    && self.filter.matches(|input| match input {
                        Input::Candidate(field) => data.state.content_from(row, (field, &schema.fields[&field])),
                        Input::Origin(field) => origins[&field].1,
                    }))
                .then_some(row))
            })
            .filter_map(Result::transpose);
        let (rows, groups) = match sort.as_slice() {
            [] => grouped(data, rows, &dimensions)?,
            _ => {
                let rows = rows.collect::<Result<Vec<_>, ModelError>>()?;
                let sorted = ordered(rows.into_iter(), &sort, |row, column| data.state.value_from(row, column));
                grouped(data, sorted.map(Ok), &dimensions)?
            }
        };
        Ok(Selection { workspace: data, sheet, fields, rows, dimensions: self.group.clone(), groups })
    }
}

impl GroupBy {
    const fn field(self) -> FieldId {
        match self {
            Self::Value(field) | Self::Members(field) => field,
        }
    }

    fn keys(self, content: Content<'_>) -> impl Iterator<Item = Content<'_>> + Clone {
        match (self, content) {
            (Self::Members(_), Content::Value(LiteralValue::Array(values))) if values.iter().any(|row| !row.is_empty()) =>
                Either::Left(Either::Left(values.iter().flatten().unique().map(Content::Value))),
            (Self::Members(_), Content::Links(records @ [_, ..])) => Either::Left(Either::Right(records.iter().map(|record| Content::Links(core::slice::from_ref(record))))),
            _ => Either::Right(iter::once(content)),
        }
    }
}

fn grouped<'workspace>(
    data: &'workspace Workspace,
    rows: impl Iterator<Item = Result<(RecordId, &'workspace Record), ModelError>>,
    dimensions: &[(GroupBy, &Field)],
) -> Result<(Vec<RecordId>, IndexMap<Vec<Content<'workspace>>, Vec<RecordId>>), ModelError> {
    let mut groups = IndexMap::<_, Vec<_>>::new();
    let rows = match dimensions {
        [] => rows.map(|row| row.map(|(id, _)| id)).collect::<Result<Vec<_>, ModelError>>(),
        _ => rows
            .map(|row| {
                let row = row?;
                dimensions
                    .iter()
                    .map(|&(group, definition)| group.keys(data.state.content_from(row, (group.field(), definition))))
                    .multi_cartesian_product()
                    .for_each(|key| groups.entry(key).or_default().push(row.0));
                Ok(row.0)
            })
            .collect(),
    }?;
    Ok((rows, groups))
}

// --- [ORDERING]

pub(super) fn ordered<'state, Rows, Read>(rows: Rows, sort: &[SortColumn<'_>], read: Read) -> impl Iterator<Item = Rows::Item> + use<Rows, Read>
where
    Rows: Iterator,
    Rows::Item: Copy,
    Read: Fn(Rows::Item, (FieldId, &Field)) -> &'state LiteralValue,
{
    match sort {
        [] => Either::Left(rows),
        _ => {
            let mut rows = rows.enumerate().collect::<Vec<_>>();
            let read = &read;
            let keys = rows.iter().flat_map(|&(_, row)| sort.iter().map(move |column| read(row, (column.spec.field, column.output.field)))).collect::<Vec<_>>();
            rows.sort_unstable_by(|&(left, _), &(right, _)| {
                sort.iter()
                    .enumerate()
                    .map(|(index, column)| column.compare(keys[left * sort.len() + index], keys[right * sort.len() + index]))
                    .find(|order| order.is_ne())
                    .unwrap_or_else(|| left.cmp(&right))
            });
            Either::Right(rows.into_iter().map(|(_, row)| row))
        }
    }
}

impl View {
    fn bind_sort<'schema>(&self, workspace: &'schema Workspace, sheet: SheetId) -> Result<Vec<SortColumn<'schema>>, ModelError> {
        self.sort.iter().copied().map(|sort| workspace.sortable(sheet, sort.field).map(|output| sort.bind(output))).collect()
    }
}

impl Sort {
    pub(super) const fn bind(self, output: Output<'_>) -> SortColumn<'_> { SortColumn { spec: self, output } }
}

impl SortColumn<'_> {
    fn compare(&self, left: &LiteralValue, right: &LiteralValue) -> Ordering {
        match (left, right, self.spec.blanks_first) {
            (LiteralValue::Empty, LiteralValue::Empty, _) => Ordering::Equal,
            (LiteralValue::Empty, _, true) | (_, LiteralValue::Empty, false) => Ordering::Less,
            (LiteralValue::Empty, _, false) | (_, LiteralValue::Empty, true) => Ordering::Greater,
            _ => {
                let options = self.output.kind.choices();
                let order = total_order(left, right, options);
                if self.spec.descending { order.reverse() } else { order }
            }
        }
    }
}

fn total_order(left: &LiteralValue, right: &LiteralValue, options: Option<&IndexMap<String, String>>) -> Ordering {
    match (left, right) {
        (LiteralValue::Text(left), LiteralValue::Text(right)) if let Some(options) = options => {
            let position = |choice: &str| options.get_index_of(choice).unwrap_or(usize::MAX);
            position(left).cmp(&position(right)).then_with(|| left.cmp(right))
        }
        (LiteralValue::Array(left), LiteralValue::Array(right)) => lexicographic(left, right, |left, right| lexicographic(left, right, |left, right| total_order(left, right, options))),
        _ => scalar_order(left, right).unwrap_or_else(|| type_order(left).cmp(&type_order(right))),
    }
}

fn lexicographic<T>(left: &[T], right: &[T], compare: impl Fn(&T, &T) -> Ordering) -> Ordering {
    left.iter().zip(right).map(|(left, right)| compare(left, right)).find(|order| order.is_ne()).unwrap_or_else(|| left.len().cmp(&right.len()))
}

const fn type_order(value: &LiteralValue) -> u8 {
    match value {
        LiteralValue::Int(_) | LiteralValue::Number(_) => 0,
        LiteralValue::Date(_) => 1,
        LiteralValue::DateTime(_) => 2,
        LiteralValue::Time(_) => 3,
        LiteralValue::Duration(_) => 4,
        LiteralValue::Text(_) => 5,
        LiteralValue::Boolean(_) => 6,
        LiteralValue::Array(_) => 7,
        LiteralValue::Error(_) => 8,
        LiteralValue::Pending => 9,
        LiteralValue::Empty => 10,
    }
}
