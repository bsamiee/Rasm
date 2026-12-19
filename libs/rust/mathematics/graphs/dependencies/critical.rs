use core::cmp::Ordering;
use std::collections::{BTreeMap, HashMap};

use enum_map::{EnumMap, enum_map};
use nonempty_collections::{IntoNonEmptyIterator as _, NEBTreeSet, NEVec, NonEmptyIterator as _};
use num_traits::{CheckedAdd, CheckedSub, Zero};
use petgraph::Direction;
use petgraph::acyclic::Acyclic;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableDiGraph};
use petgraph::visit::{EdgeRef as _, IntoEdgeReferences as _, IntoNodeReferences as _};
use validated::Validated;

use super::{DependencyError, Order, Refusal};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, enum_map::Enum)]
pub enum Event {
    Start,
    Finish,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, enum_map::Enum)]
pub enum Float {
    Total,
    Free,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Precedence<T> {
    pub predecessor: Event,
    pub successor: Event,
    pub lag: T,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[derive_where::derive_where(Default)]
pub struct Constraint<T> {
    pub earliest: Option<T>,
    pub latest: Option<T>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Activity<T> {
    pub early: EnumMap<Event, T>,
    pub late: EnumMap<Event, T>,
    pub float: EnumMap<Float, T>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Schedule<T> {
    pub activities: BTreeMap<NodeIndex, Activity<T>>,
    pub relationships: BTreeMap<EdgeIndex, EnumMap<Float, T>>,
    pub makespan: T,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn schedule<N, E, T>(
    evaluation: &Acyclic<StableDiGraph<N, E>>,
    duration: impl Fn(&N) -> T,
    constraint: impl Fn(&N) -> EnumMap<Event, Constraint<T>>,
    precedence: impl Fn(&E) -> Precedence<T>,
    start: T,
    deadline: Option<T>,
) -> Result<Schedule<T>, DependencyError>
where
    T: Copy + Ord + Zero + CheckedAdd + CheckedSub,
{
    let order = Order::new(evaluation);
    let lengths = evaluation.node_references().map(|(node, weight)| (node, duration(weight))).collect::<HashMap<_, _>>();
    NEBTreeSet::try_from_set(lengths.iter().filter_map(|(&node, &length)| (length < T::zero()).then_some(node)).collect())
        .map_or(Ok(()), |nodes| Err(DependencyError::Refused { reason: Refusal::Duration, nodes }))?;
    let bounds = evaluation.node_references().map(|(node, weight)| (node, constraint(weight))).collect::<HashMap<_, _>>();
    let precedences = evaluation.edge_references().map(|edge| (edge.id(), precedence(edge.weight()))).collect::<HashMap<_, _>>();
    let refused = |nodes: NEVec<NodeIndex>| DependencyError::Refused { reason: Refusal::Date, nodes: nodes.into_nonempty_iter().collect() };
    let step = |direction: Direction, origin: (Event, T), node: NodeIndex, dates: &[Option<Result<EnumMap<Event, T>, NodeIndex>>]| {
        let (length, bounds) = (lengths[&node], bounds[&node]);
        let (tighter, limit): (Ordering, fn(Constraint<T>) -> Option<T>) = match direction {
            Direction::Outgoing => (Ordering::Greater, |Constraint { earliest, .. }| earliest),
            Direction::Incoming => (Ordering::Less, |Constraint { latest, .. }| latest),
        };
        let bound = |(near, date): (Event, T)| -> Result<EnumMap<Event, T>, NodeIndex> {
            Ok(EnumMap::from_array(match near {
                Event::Start => [date, date.checked_add(&length).ok_or(node)?],
                Event::Finish => [date.checked_sub(&length).ok_or(node)?, date],
            }))
        };
        evaluation
            .edges_directed(node, direction.opposite())
            .filter_map(|edge| {
                let Precedence { predecessor, successor, lag } = precedences[&edge.id()];
                let (neighbor, near, far, shifted): (_, _, _, fn(&T, &T) -> Option<T>) = match direction {
                    Direction::Outgoing => (edge.source(), successor, predecessor, <T as CheckedAdd>::checked_add),
                    Direction::Incoming => (edge.target(), predecessor, successor, <T as CheckedSub>::checked_sub),
                };
                match dates[order.ranks[&neighbor]]?.map(|known| shifted(&known[far], &lag)) {
                    Ok(Some(date)) => Some(Ok((near, date))),
                    Ok(None) if lag < T::zero() => None,
                    Ok(None) => Some(Err(node)),
                    Err(previous) => Some(Err(previous)),
                }
            })
            .chain(bounds.into_iter().filter_map(|(event, bounds)| limit(bounds).map(|date| Ok((event, date)))))
            .try_fold(bound(origin)?, |dates, candidate| match candidate? {
                (near, date) if date.cmp(&dates[near]) == tighter => bound((near, date)),
                (..) => Ok(dates),
            })
    };
    let dated =
        |direction: Direction, origin: (Event, T)| order.pass(direction, |node, dates| step(direction, origin, node, dates)).into_iter().map(Option::transpose).collect::<Validated<Vec<_>, _>>();
    let early = dated(Direction::Outgoing, (Event::Start, start)).ok().map_err(refused)?;
    let completion = evaluation.node_indices().filter_map(|node| Some((node, early[order.ranks[&node]]?[Event::Finish]))).max_by_key(|&(_, date)| date);
    let close = deadline.unwrap_or_else(|| completion.map_or(start, |(_, date)| date));
    let makespan = completion.map_or_else(|| Ok(T::zero()), |(node, date)| date.checked_sub(&start).ok_or(node));
    let (late, makespan) = dated(Direction::Incoming, (Event::Finish, close)).map2(Validated::from(makespan), |late, makespan| (late, makespan)).ok().map_err(refused)?;
    let mut free = vec![None::<T>; order.nodes.len()];
    let relationships = evaluation
        .edge_references()
        .filter_map(|edge| {
            let Precedence { predecessor, successor, lag } = precedences[&edge.id()];
            let (source, target) = (order.ranks[&edge.source()], order.ranks[&edge.target()]);
            let before = early[source]?[predecessor];
            let deadlines = enum_map! { Float::Total => late[target]?[successor], Float::Free => early[target]?[successor] };
            let slack = |_, date: T| {
                before
                    .checked_add(&lag)
                    .and_then(|shifted| date.checked_sub(&shifted))
                    .or_else(|| date.checked_sub(&before)?.checked_sub(&lag))
                    .or_else(|| date.checked_sub(&lag)?.checked_sub(&before))
                    .ok_or(edge.target())
            };
            Some(deadlines.try_map(slack).map(|float| {
                let slot = &mut free[source];
                *slot = Some(slot.map_or(float[Float::Free], |prior| prior.min(float[Float::Free])));
                (edge.id(), float)
            }))
        })
        .collect::<Validated<BTreeMap<_, _>, _>>()
        .ok()
        .map_err(refused)?;
    let activities = evaluation
        .node_indices()
        .filter_map(|node| {
            let position = order.ranks[&node];
            let (early, late) = (early[position]?, late[position]?);
            let free = free[position].or_else(|| close.checked_sub(&early[Event::Finish])).ok_or(node);
            Some(
                enum_map! { Float::Total => late[Event::Finish].checked_sub(&early[Event::Finish]).ok_or(node), Float::Free => free }
                    .try_map(|_, float| float)
                    .map(|float| (node, Activity { early, late, float })),
            )
        })
        .collect::<Validated<_, _>>()
        .ok()
        .map_err(refused)?;
    Ok(Schedule { activities, relationships, makespan })
}
