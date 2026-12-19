use core::iter;
use std::collections::BTreeMap;

use enum_map::{EnumMap, enum_map};
use nonempty_collections::NEBTreeSet;
use petgraph::Direction;
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use petgraph::visit::{EdgeRef as _, IntoEdgeReferences as _};
use proptest::property_test;
use rasm_graphs::dependencies::critical::{Activity, Constraint, Event, Float, Precedence, schedule};
use rasm_graphs::dependencies::{DependencyError, Refusal, evaluation};
use rstest::rstest;

use super::forward_pairs;
use crate::{Failure, from_parts};

// --- [OPERATIONS] ----------------------------------------------------------------------

const fn finish_to_start<T>(lag: &T) -> Precedence<T>
where T: Copy {
    Precedence { predecessor: Event::Finish, successor: Event::Start, lag: *lag }
}

#[test]
fn schedule_matches_hand_computed_critical_path() -> Result<(), Failure> {
    let graph = from_parts([3_u32, 2, 4, 1], [(0, 1, 0), (0, 2, 0), (1, 3, 0), (2, 3, 0)]);
    let [first, short, long, last] = [0, 1, 2, 3].map(NodeIndex::new);
    let network = evaluation(graph)?;
    let planned = schedule(&network, |duration: &u32| *duration, |_: &u32| EnumMap::default(), finish_to_start, 0, None)?;
    let activity = |early, late, float| Activity { early: EnumMap::from_array(early), late: EnumMap::from_array(late), float: EnumMap::from_array(float) };
    let edge = |source, target| network.find_edge(source, target).ok_or(Failure::Missing(core::panic::Location::caller()));
    assert_eq!(planned.makespan, 8, "makespan is the longest path 3 + 4 + 1");
    assert_eq!(
        planned.activities,
        BTreeMap::from([(first, activity([0, 3], [0, 3], [0, 0])), (short, activity([3, 5], [5, 7], [2, 2])), (long, activity([3, 7], [3, 7], [0, 0])), (last, activity([7, 8], [7, 8], [0, 0]))]),
        "early and late dates with total and free float per activity",
    );
    assert_eq!(
        planned.relationships,
        BTreeMap::from([
            (edge(first, short)?, EnumMap::from_array([2, 0])),
            (edge(first, long)?, EnumMap::from_array([0, 0])),
            (edge(short, last)?, EnumMap::from_array([2, 2])),
            (edge(long, last)?, EnumMap::from_array([0, 0])),
        ]),
        "total and free float per precedence",
    );
    Ok(())
}

#[rstest]
#[case::zero_duration_allowed(&[0, 5], &[])]
#[case::single_negative(&[1, -2], &[1])]
#[case::three_negatives_accumulated(&[-1, 4, -5, -9], &[0, 2, 3])]
fn schedule_validates_activity_durations(#[case] durations: &[i32], #[case] bad_indices: &[usize]) -> Result<(), Failure> {
    let graph = from_parts(durations.iter().copied(), [(0, 1, 0)]);
    let network = evaluation(graph)?;
    let outcome = schedule(&network, |duration: &i32| *duration, |_: &i32| EnumMap::default(), finish_to_start, 0, None);
    match NEBTreeSet::try_from_set(bad_indices.iter().copied().map(NodeIndex::new).collect()) {
        None => {
            let planned = outcome?;
            assert_eq!(planned.makespan, 5, "zero-duration milestone allowed");
        }
        Some(expected_nodes) => {
            assert_eq!(outcome, Err(DependencyError::Refused { reason: Refusal::Duration, nodes: expected_nodes }), "all negative durations accumulated");
        }
    }
    Ok(())
}

#[test]
fn schedule_supports_tight_deadline_negative_float_and_refuses_date_overflow() -> Result<(), Failure> {
    let graph = from_parts([4_i64, 6], [(0, 1, 0)]);
    let [first, second] = [0, 1].map(NodeIndex::new);
    let network = evaluation(graph)?;
    let planned = schedule(&network, |dur: &i64| *dur, |_: &i64| EnumMap::default(), finish_to_start, 0, Some(8))?;
    assert_eq!(planned.makespan, 10, "makespan reflects unconstrained early completion");
    assert_eq!(planned.activities[&first].float[Float::Total], -2, "tight deadline produces negative total float");
    assert_eq!(planned.activities[&second].float[Float::Free], -2, "sink free float compares against tight deadline");

    let overflow_net = evaluation(from_parts([i64::MAX], []))?;
    assert_eq!(
        schedule(&overflow_net, |dur: &i64| *dur, |_: &i64| EnumMap::default(), finish_to_start, 10, None),
        Err(DependencyError::Refused { reason: Refusal::Date, nodes: NEBTreeSet::new(NodeIndex::new(0)) }),
        "date overflow reports Refusal::Date",
    );
    Ok(())
}

#[property_test]
fn schedule_matches_forward_and_backward_pass_with_constraints_deadlines_negative_lags_and_holes(
    #[strategy = (0_usize..8).prop_flat_map(|count| (
        -20_i64..=20,
        proptest::option::of(-10_i64..=120),
        proptest::collection::vec(0_i64..15, count),
        proptest::collection::vec(
            (
                proptest::option::weighted(0.2, -10_i64..=60),
                proptest::option::weighted(0.2, 0_i64..=120),
                proptest::option::weighted(0.2, -10_i64..=60),
                proptest::option::weighted(0.2, 0_i64..=120),
            ),
            count,
        ),
        proptest::collection::vec(
            proptest::option::weighted(
                0.35,
                (proptest::array::uniform2((0..<<Event as enum_map::Enum>::Array<()> as enum_map::Array>::LENGTH).prop_map(<Event as enum_map::Enum>::from_usize)), -5_i64..=5),
            ),
            count * count.saturating_sub(1) / 2,
        ),
        proptest::collection::vec(proptest::bool::weighted(0.15), count),
    ))]
    (start, deadline, durations, constraints, links, holes): (i64, Option<i64>, Vec<i64>, Vec<(Option<i64>, Option<i64>, Option<i64>, Option<i64>)>, Vec<Option<([Event; 2], i64)>>, Vec<bool>),
) {
    let count = durations.len();
    let slots = holes.into_iter().enumerate().flat_map(|(index, hole)| iter::chain(hole.then_some(None), [Some(index)])).collect::<Vec<_>>();
    let node_ids = slots.iter().enumerate().filter_map(|(slot, index)| index.map(|_| slot)).collect::<Vec<_>>();
    let arcs = forward_pairs(count)
        .zip(links)
        .filter_map(|((source, target), link)| link.map(|([predecessor, successor], lag)| (node_ids[source], node_ids[target], Precedence { predecessor, successor, lag })));
    let graph: StableDiGraph<_, _> = from_parts(slots, arcs);
    let graph = graph.filter_map_owned(|_, weight| weight, |_, weight| Some(weight));
    let bound_map = |&idx: &usize| {
        let (es, ls, ef, lf) = constraints[idx];
        enum_map! {
            Event::Start => Constraint { earliest: es, latest: ls },
            Event::Finish => Constraint { earliest: ef, latest: lf },
        }
    };
    let at = |node_start: i64, node: usize, held: Event| match held {
        Event::Start => node_start,
        Event::Finish => node_start + durations[node],
    };
    let early = graph.node_indices().fold(Vec::with_capacity(count), |mut early: Vec<i64>, id| {
        let node = graph[id];
        let (es, _, ef, _) = constraints[node];
        let date = iter::chain(es, ef.map(|finish| finish - durations[node]))
            .chain(graph.edges_directed(id, Direction::Incoming).map(|edge| {
                let source = graph[edge.source()];
                let prec = edge.weight();
                at(early[source], source, prec.predecessor) + prec.lag - at(0, node, prec.successor)
            }))
            .fold(start, i64::max);
        early.push(date);
        early
    });
    let completion = (0..durations.len()).map(|node| early[node] + durations[node]).max();
    let close = deadline.unwrap_or_else(|| completion.unwrap_or(start));
    let expected_makespan = completion.map_or(0, |finish| finish - start);
    let latest = graph.node_indices().rev().fold(Vec::with_capacity(count), |mut later: Vec<i64>, id| {
        let node = graph[id];
        let (_, ls, _, lf) = constraints[node];
        let date = iter::chain(ls.map(|bound| bound + durations[node]), lf)
            .chain(graph.edges(id).map(|edge| {
                let target = graph[edge.target()];
                let prec = edge.weight();
                at(later[count - 1 - target] - durations[target], target, prec.successor) - prec.lag + durations[node] - at(0, node, prec.predecessor)
            }))
            .fold(close, i64::min);
        later.push(date);
        later
    });
    let late = |node| latest[count - 1 - node];
    let expected_relationships = graph
        .edge_references()
        .map(|edge| {
            let (source, target, prec) = (graph[edge.source()], graph[edge.target()], edge.weight());
            let opened = at(early[source], source, prec.predecessor) + prec.lag;
            (edge.id(), EnumMap::<Float, _>::from_array([at(late(target) - durations[target], target, prec.successor) - opened, at(early[target], target, prec.successor) - opened]))
        })
        .collect::<BTreeMap<_, _>>();
    let expected_activities: BTreeMap<_, _> = graph
        .node_indices()
        .map(|id| {
            let node = graph[id];
            let (node_start, node_late_finish, length) = (early[node], late(node), durations[node]);
            let free = graph.edges(id).map(|edge| expected_relationships[&edge.id()][Float::Free]).min().unwrap_or(close - node_start - length);
            (id, Activity {
                early: EnumMap::from_array([node_start, node_start + length]),
                late: EnumMap::from_array([node_late_finish - length, node_late_finish]),
                float: EnumMap::from_array([node_late_finish - node_start - length, free]),
            })
        })
        .collect();
    let planned = schedule(&evaluation(graph)?, |&idx: &usize| durations[idx], bound_map, |prec: &Precedence<i64>| *prec, start, deadline)?;
    proptest::prop_assert_eq!(planned.makespan, expected_makespan, "makespan matches CPM oracle");
    proptest::prop_assert_eq!(planned.activities, expected_activities, "activities match CPM oracle");
    proptest::prop_assert_eq!(planned.relationships, expected_relationships, "relationships match CPM oracle");
}
