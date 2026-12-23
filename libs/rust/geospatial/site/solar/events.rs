use core::cmp::Ordering;
use core::iter;
use core::num::NonZero;
use core::range::Range;
use std::sync::Arc;

use gauss_quad::GaussLegendre;
use itertools::{Either, Itertools as _};
use jiff::{SignedDuration, Span, Timestamp, ZonedDateTime};
use nalgebra::{UnitQuaternion, UnitVector3};
use nonempty_collections::nev;
use solar_positioning::{Events, HorizonState, PreparedPositions, SolarEvents, SolarPosition, SolarPositions};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Time};
use uom::si::time::second;

use super::{Input, Operation, Sun, at, direction, positioning, refused};
use crate::SiteError;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HORIZON]

pub fn events(sun: &Sun, interval: Range<Timestamp>, elevation: Angle) -> Result<Events<ZonedDateTime>, SiteError> {
    let delta_t = sun.delta_t(interval.start)?;
    let zoned = |at: Timestamp| at.to_zoned_datetime(sun.place.zone.clone());
    let (state_at_start, crossings) = crossings(sun, interval, elevation, delta_t)?;
    let (rises, sets) = crossings.process_results(|crossings| {
        crossings.partition_map(|(at, state)| match state {
            HorizonState::Above | HorizonState::OnHorizon => Either::Left(zoned(at)),
            HorizonState::Below => Either::Right(zoned(at)),
        })
    })?;
    let longitude = sun.location().longitude;
    let events = SolarEvents::new();
    let next = |from: Timestamp| events.next_transit(from, interval.end, longitude, delta_t);
    let transits = occurrences(next(interval.start), next).map(|transit| transit.map(zoned).map_err(positioning(Operation::Search(interval)))).collect::<Result<Vec<_>, _>>()?;
    Ok(Events { start: zoned(interval.start), end: zoned(interval.end), state_at_start, rises, transits, sets })
}

pub fn windows(sun: &Sun, interval: Range<Timestamp>, elevation: Angle) -> Result<Vec<Range<Timestamp>>, SiteError> {
    let delta_t = sun.delta_t(interval.start)?;
    let (state, crossings) = crossings(sun, interval, elevation, delta_t)?;
    crossings.process_results(|mut crossings| {
        let first = crossings.next();
        let starts_lit = match (state, first) {
            (HorizonState::OnHorizon, Some((_, next))) => next == HorizonState::Below,
            (HorizonState::OnHorizon, None) => {
                let mid = at(interval, 0.5)?;
                let (_, middle) = sun.prepared(mid, delta_t).map_err(positioning(Operation::Search(interval)))?;
                middle.elevation_angle() > elevation.get::<degree>()
            }
            (HorizonState::Below, _) => false,
            (HorizonState::Above, _) => true,
        };
        Ok(iter::chain(starts_lit.then_some(interval.start), iter::chain(first, crossings).map(|(at, _)| at))
            .chain([interval.end])
            .array_chunks::<2>()
            .map(|[start, end]| Range { start, end })
            .filter(|window| window.start < window.end)
            .collect())
    })?
}

fn crossings(sun: &Sun, interval: Range<Timestamp>, elevation: Angle, delta_t: f64) -> Result<(HorizonState, impl Iterator<Item = Result<(Timestamp, HorizonState), SiteError>> + use<>), SiteError> {
    let searched = positioning(Operation::Search(interval));
    let target = sun.target(elevation);
    let (_, initial) = sun.prepared(interval.start, delta_t).map_err(searched)?;
    let state_at_start = match initial.elevation_angle().partial_cmp(&target.angle) {
        Some(Ordering::Greater) => HorizonState::Above,
        Some(Ordering::Equal) => HorizonState::OnHorizon,
        Some(Ordering::Less) | None => HorizonState::Below,
    };
    let positions = SolarPositions::new();
    let site = sun.location();
    let step = move |(from, state)| {
        let (next, target_state) = match state {
            HorizonState::Below => (positions.next_elevation_rise(from, interval.end, site, delta_t, target), HorizonState::Above),
            HorizonState::Above | HorizonState::OnHorizon => (positions.next_elevation_set(from, interval.end, site, delta_t, target), HorizonState::Below),
        };
        next.map(|next| next.map(|at| (at, target_state)))
    };
    let first = match state_at_start {
        HorizonState::OnHorizon =>
            [HorizonState::Below, HorizonState::Above].into_iter().map(|state| step((interval.start, state))).process_results(|crossings| crossings.flatten().min_by_key(|&(at, _)| at)),
        _ => step((interval.start, state_at_start)),
    };
    let crossings = occurrences(first, step).map(move |crossing| crossing.map_err(searched));
    Ok((state_at_start, crossings))
}

fn occurrences<T, E>(first: Result<Option<T>, E>, next: impl Fn(T) -> Result<Option<T>, E>) -> impl Iterator<Item = Result<T, E>>
where T: Copy {
    iter::successors(Some(first), move |previous| previous.as_ref().ok().copied().flatten().map(&next)).map_while(Result::transpose)
}

// --- [SAMPLING]

pub fn path(sun: &Sun, north: UnitQuaternion<f64>, interval: Range<Timestamp>, step: SignedDuration) -> Result<Vec<(UnitVector3<f64>, Time)>, SiteError> {
    step.is_positive().ok_or(nev![Input::Step(step)])?;
    let cells = interval.start.series(Span::try_from(step)?).take_while(|&at| at < interval.end).chain([interval.end]).array_windows::<2>().map(|[start, end]| Range { start, end });
    let rule = GaussLegendre::new(NonZero::<usize>::MIN);
    let samples = samples(sun, cells, &rule)?;
    samples.map_ok(|(_, _, solar, duration)| (direction(Angle::new::<degree>(solar.azimuth()), Angle::new::<degree>(solar.elevation_angle()), north), duration)).collect()
}

pub fn sampled<I>(sun: &Sun, cells: I, rule: &GaussLegendre) -> Result<Vec<(usize, PreparedPositions, SolarPosition, Time)>, SiteError>
where I: IntoIterator<Item = Range<Timestamp>> {
    samples(sun, cells, rule)?.collect()
}

pub fn samples<'sample, I>(sun: &'sample Sun, cells: I, rule: &'sample GaussLegendre) -> Result<impl Iterator<Item = Result<(usize, PreparedPositions, SolarPosition, Time), SiteError>>, SiteError>
where I: IntoIterator<Item = Range<Timestamp>> {
    let (cells, invalid): (Vec<_>, Vec<_>) = cells.into_iter().enumerate().filter(|(_, cell)| cell.start != cell.end).partition_map(|(index, cell)| match cell {
        Range { start, end } if start > end => Either::Right(Input::Duration(index)),
        _ => Either::Left((index, cell)),
    });
    refused(invalid)?;

    let bounds = cells.iter().map(|(_, cell)| *cell).reduce(|left, right| Range { start: left.start.min(right.start), end: left.end.max(right.end) });
    let lit = Arc::new(bounds.map(|interval| windows(sun, interval, Angle::default())).transpose()?.unwrap_or_default());
    let search = lit.clone();

    Ok(cells
        .into_iter()
        .flat_map(move |(index, cell)| {
            let first = search.partition_point(|window| window.end <= cell.start);
            let end = search.partition_point(|window| window.start < cell.end);
            (first..end).map(move |offset| (index, cell, offset))
        })
        .flat_map(move |(index, cell, offset)| {
            let window = lit[offset];
            let part = Range { start: window.start.max(cell.start), end: window.end.min(cell.end) };
            let half = part.end.duration_since(part.start).as_secs_f64() / 2.0;
            rule.as_node_weight_pairs().iter().map(move |&(node, weight)| {
                let (prepared, sampled) = sun.position(at(part, node.midpoint(1.0))?)?;
                Ok((index, prepared, sampled, Time::new::<second>(half * weight)))
            })
        }))
}
