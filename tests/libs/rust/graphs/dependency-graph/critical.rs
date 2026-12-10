use core::iter;
use std::collections::BTreeMap;

use enum_map::{EnumMap, enum_map};
use nonempty_collections::NEBTreeSet;
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use proptest::property_test;
use rasm_dependency_graph::{Activity, Constraint, DependencyError, Event, Float, Precedence, Refusal, evaluation, schedule};
use rstest::rstest;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

const fn finish_to_start<T>(lag: &T) -> Precedence<T>
where T: Copy {
    Precedence { predecessor: Event::Finish, successor: Event::Start, lag: *lag }
}

#[test]
fn schedule_matches_hand_computed_critical_path() -> Result<(), Failure> {
    let mut graph = StableDiGraph::<u32, u32>::new();
    let [first, short, long, last] = [3, 2, 4, 1].map(|duration| graph.add_node(duration));
    graph.extend_with_edges([(first, short), (first, long), (short, last), (long, last)]);
    let network = evaluation(graph)?;
    let planned = schedule(&network, |duration: &u32| *duration, |_: &u32| EnumMap::default(), finish_to_start, 0, None)?;
    let activity = |early, late, float| Activity { early: EnumMap::from_array(early), late: EnumMap::from_array(late), float: EnumMap::from_array(float) };
    let edge = |source, target| network.find_edge(source, target).ok_or(Failure::Missing("diamond edge"));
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
    let mut graph = StableDiGraph::<i32, i32>::new();
    let nodes: Vec<NodeIndex> = durations.iter().map(|&dur| graph.add_node(dur)).collect();
    if nodes.len() >= 2 {
        graph.add_edge(nodes[0], nodes[1], 0);
    }
    let network = evaluation(graph)?;
    let outcome = schedule(&network, |duration: &i32| *duration, |_: &i32| EnumMap::default(), finish_to_start, 0, None);
    match NEBTreeSet::try_from_set(bad_indices.iter().map(|&idx| nodes[idx]).collect()) {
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
    let mut graph = StableDiGraph::<i64, i64>::new();
    let [first, second] = [4_i64, 6_i64].map(|dur| graph.add_node(dur));
    graph.add_edge(first, second, 0);
    let network = evaluation(graph)?;
    let planned = schedule(&network, |dur: &i64| *dur, |_: &i64| EnumMap::default(), finish_to_start, 0, Some(8))?;
    assert_eq!(planned.makespan, 10, "makespan reflects unconstrained early completion");
    assert_eq!(planned.activities[&first].float[Float::Total], -2, "tight deadline produces negative total float");
    assert_eq!(planned.activities[&second].float[Float::Free], -2, "sink free float compares against tight deadline");

    let mut overflow_graph = StableDiGraph::<i64, i64>::new();
    let huge = overflow_graph.add_node(i64::MAX);
    let overflow_net = evaluation(overflow_graph)?;
    assert_eq!(
        schedule(&overflow_net, |dur: &i64| *dur, |_: &i64| EnumMap::default(), finish_to_start, 10, None),
        Err(DependencyError::Refused { reason: Refusal::Date, nodes: NEBTreeSet::new(huge) }),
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
        proptest::collection::vec(proptest::option::weighted(0.35, (proptest::bool::ANY, proptest::bool::ANY, -5_i64..=5)), count * count.saturating_sub(1) / 2),
        proptest::collection::vec(proptest::bool::weighted(0.15), count),
    ))]
    (start, deadline, durations, constraints, links, holes): (
        i64,
        Option<i64>,
        Vec<i64>,
        Vec<(Option<i64>, Option<i64>, Option<i64>, Option<i64>)>,
        Vec<Option<(bool, bool, i64)>>,
        Vec<bool>,
    ),
) {
    let event = |finish: bool| if finish { Event::Finish } else { Event::Start };
    let pairs = (0..durations.len()).flat_map(|source| (source + 1..durations.len()).map(move |target| (source, target)));
    let all_linked: Vec<_> = pairs.zip(&links).filter_map(|(pair, link)| link.map(|(from, to, lag)| (pair, Precedence { predecessor: event(from), successor: event(to), lag }))).collect();
    let mut graph = StableDiGraph::<usize, Precedence<i64>>::new();
    let mut all_nodes = Vec::new();
    for (idx, &insert_hole) in holes.iter().enumerate() {
        if insert_hole {
            let dummy = graph.add_node(usize::MAX);
            graph.remove_node(dummy);
        }
        all_nodes.push(graph.add_node(idx));
    }
    let edges: Vec<_> = all_linked.iter().map(|&((source, target), precedence)| graph.add_edge(all_nodes[source], all_nodes[target], precedence)).collect();
    let network = evaluation(graph)?;
    let bound_map = |idx: &usize| {
        let (es, ls, ef, lf) = constraints[*idx];
        enum_map! {
            Event::Start => Constraint { earliest: es, latest: ls },
            Event::Finish => Constraint { earliest: ef, latest: lf },
        }
    };
    let planned = schedule(&network, |idx: &usize| durations[*idx], bound_map, |prec: &Precedence<i64>| *prec, start, deadline)?;

    let at = |node_start: i64, node: usize, held: Event| match held {
        Event::Start => node_start,
        Event::Finish => node_start + durations[node],
    };
    let mut early = vec![start; durations.len()];
    for node in 0..durations.len() {
        let (es, _, ef, _) = constraints[node];
        let mut current = start;
        if let Some(earliest_start) = es {
            current = current.max(earliest_start);
        }
        if let Some(earliest_finish) = ef {
            current = current.max(earliest_finish - durations[node]);
        }
        for &((source, target), prec) in &all_linked {
            if target == node {
                let candidate = at(early[source], source, prec.predecessor) + prec.lag - at(0, node, prec.successor);
                current = current.max(candidate);
            }
        }
        early[node] = current;
    }
    let completion = (0..durations.len()).map(|node| early[node] + durations[node]).max();
    let close = deadline.unwrap_or_else(|| completion.unwrap_or(start));
    let expected_makespan = completion.map_or(0, |finish| finish - start);
    let mut late = vec![close; durations.len()];
    for node in (0..durations.len()).rev() {
        let (_, ls, _, lf) = constraints[node];
        let mut current = close;
        if let Some(latest_start) = ls {
            current = current.min(latest_start + durations[node]);
        }
        if let Some(latest_finish) = lf {
            current = current.min(latest_finish);
        }
        for &((source, target), prec) in &all_linked {
            if source == node {
                let candidate = at(late[target] - durations[target], target, prec.successor) - prec.lag + durations[node] - at(0, node, prec.predecessor);
                current = current.min(candidate);
            }
        }
        late[node] = current;
    }
    let floats: Vec<[i64; 2]> = all_linked
        .iter()
        .map(|&((source, target), prec)| {
            let opened = at(early[source], source, prec.predecessor) + prec.lag;
            [at(late[target] - durations[target], target, prec.successor) - opened, at(early[target], target, prec.successor) - opened]
        })
        .collect();
    let expected_activities: BTreeMap<_, _> = (0..durations.len())
        .map(|node| {
            let (node_start, node_late_finish, length) = (early[node], late[node], durations[node]);
            let free = iter::zip(&all_linked, &floats).filter(|(((source, _), _), _)| *source == node).map(|(_, &[_, free_f])| free_f).min().unwrap_or(close - node_start - length);
            (
                all_nodes[node],
                Activity {
                    early: EnumMap::from_array([node_start, node_start + length]),
                    late: EnumMap::from_array([node_late_finish - length, node_late_finish]),
                    float: EnumMap::from_array([node_late_finish - node_start - length, free]),
                },
            )
        })
        .collect();
    let expected_relationships: BTreeMap<_, _> = iter::zip(&edges, &floats).map(|(&edge, &pair)| (edge, EnumMap::from_array(pair))).collect();
    proptest::prop_assert_eq!(planned.makespan, expected_makespan, "makespan matches CPM oracle");
    proptest::prop_assert_eq!(planned.activities, expected_activities, "activities match CPM oracle");
    proptest::prop_assert_eq!(planned.relationships, expected_relationships, "relationships match CPM oracle");
}
