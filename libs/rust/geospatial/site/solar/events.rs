use core::iter;
use core::num::NonZero;
use core::range::Range;

use gauss_quad::GaussLegendre;
use itertools::{Either, Itertools as _};
use jiff::{SignedDuration, Span, Timestamp, ZonedDateTime};
use nalgebra::{UnitQuaternion, UnitVector3};
use nonempty_collections::nev;
use solar_positioning::{ElevationTarget, Events, HorizonState, PreparedPositions, SolarEvents, SolarPosition, SolarPositions};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Time};
use uom::si::length::meter;
use uom::si::time::second;

use super::{Input, Operation, Sun, at, delta_t, direction, location, positioning, prepared, refused};
use crate::SiteError;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn events(sun: &Sun, interval: Range<Timestamp>, elevation: Angle) -> Result<Events<ZonedDateTime>, SiteError> {
    let delta_t = delta_t(sun, interval.start)?;
    let zoned = |at: Timestamp| at.to_zoned_datetime(sun.place.zone.clone());
    let (state_at_start, crossings) = crossings(sun, interval, elevation, delta_t)?;
    let (rises, sets) = crossings.process_results(|crossings| {
        crossings.partition_map(|(at, state)| match state {
            HorizonState::Above | HorizonState::OnHorizon => Either::Left(zoned(at)),
            HorizonState::Below => Either::Right(zoned(at)),
        })
    })?;
    let longitude = location(sun).longitude;
    let events = SolarEvents::new();
    let next = |from: Timestamp| events.next_transit(from, interval.end, longitude, delta_t);
    let transits = iter::successors(Some(next(interval.start)), |previous| previous.as_ref().ok().copied().flatten().map(next))
        .map_while(Result::transpose)
        .map(|transit| transit.map(zoned).map_err(positioning(Operation::Search(interval))))
        .collect::<Result<Vec<_>, _>>()?;
    Ok(Events { start: zoned(interval.start), end: zoned(interval.end), state_at_start, rises, transits, sets })
}

pub fn windows(sun: &Sun, interval: Range<Timestamp>, elevation: Angle) -> Result<Vec<Range<Timestamp>>, SiteError> {
    let (state, crossings) = crossings(sun, interval, elevation, delta_t(sun, interval.start)?)?;
    crossings.process_results(|crossings| {
        iter::chain(matches!(state, HorizonState::Above | HorizonState::OnHorizon).then_some(interval.start), crossings.map(|(at, _)| at))
            .chain([interval.end])
            .array_chunks::<2>()
            .map(|[start, end]| Range { start, end })
            .filter(|window| window.start < window.end)
            .collect()
    })
}

pub fn sampled<I>(sun: &Sun, cells: I, rule: &GaussLegendre) -> Result<Vec<(usize, PreparedPositions, SolarPosition, Time)>, SiteError>
where I: IntoIterator<Item = Range<Timestamp>> {
    integrate(sun, cells, rule, |index, prepared, position, duration| (index, prepared, position, duration))
}

pub fn path(sun: &Sun, north: UnitQuaternion<f64>, interval: Range<Timestamp>, step: SignedDuration) -> Result<Vec<(UnitVector3<f64>, Time)>, SiteError> {
    step.is_positive().ok_or(nev![Input::Step(step)])?;
    let cells = interval.start.series(Span::try_from(step)?).take_while(|&at| at < interval.end).chain([interval.end]).array_windows::<2>().map(|[start, end]| Range { start, end });
    integrate(sun, cells, &GaussLegendre::new(NonZero::<usize>::MIN), |_, _, sampled, duration| {
        (direction(Angle::new::<degree>(sampled.azimuth()), Angle::new::<degree>(sampled.elevation_angle()), north), duration)
    })
}

fn integrate<T>(sun: &Sun, cells: impl IntoIterator<Item = Range<Timestamp>>, rule: &GaussLegendre, output: impl Fn(usize, PreparedPositions, SolarPosition, Time) -> T) -> Result<Vec<T>, SiteError> {
    let cells = cells.into_iter().enumerate().filter(|(_, cell)| cell.start != cell.end).collect_vec();
    refused(cells.iter().filter_map(|&(index, Range { start, end })| (start > end).then_some(Input::Duration(index))))?;
    cells.iter().map(|(_, cell)| (cell.start, cell.end)).reduce(|(start, end), (left, right)| (start.min(left), end.max(right))).map_or_else(
        || Ok(Vec::new()),
        |(start, end)| {
            let lit = windows(sun, Range { start, end }, Angle::default())?;
            cells
                .into_iter()
                .flat_map(|(index, cell)| {
                    lit.iter()
                        .skip(lit.partition_point(|window| window.end <= cell.start))
                        .take_while(move |window| window.start < cell.end)
                        .map(move |window| (index, Range { start: window.start.max(cell.start), end: window.end.min(cell.end) }))
                })
                .flat_map(|(index, part)| {
                    let half = part.end.duration_since(part.start).as_secs_f64() / 2.0;
                    let output = &output;
                    rule.as_node_weight_pairs().iter().map(move |&(node, weight)| {
                        let (prepared, sampled) = sun.position(at(part, node.midpoint(1.0))?)?;
                        Ok(output(index, prepared, sampled, Time::new::<second>(half * weight)))
                    })
                })
                .collect::<Result<Vec<_>, _>>()
        },
    )
}

fn crossings(sun: &Sun, interval: Range<Timestamp>, elevation: Angle, delta_t: f64) -> Result<(HorizonState, impl Iterator<Item = Result<(Timestamp, HorizonState), SiteError>> + use<>), SiteError> {
    let searched = positioning(Operation::Search(interval));
    let target = ElevationTarget { angle: elevation.get::<degree>(), height: sun.place.elevation.get::<meter>(), refraction: sun.refraction };
    let (_, initial) = prepared(sun, interval.start, delta_t).map_err(searched)?;
    let state_at_start = [HorizonState::Below, HorizonState::Above][usize::from(initial.elevation_angle() >= target.angle)];
    let positions = SolarPositions::new();
    let site = location(sun);
    let step = move |(from, state)| {
        let (next, target_state) = match state {
            HorizonState::Below => (positions.next_elevation_rise(from, interval.end, site, delta_t, target), HorizonState::Above),
            HorizonState::Above | HorizonState::OnHorizon => (positions.next_elevation_set(from, interval.end, site, delta_t, target), HorizonState::Below),
        };
        next.map(|next| next.map(|at| (at, target_state)))
    };
    let crossings = iter::successors(Some(step((interval.start, state_at_start))), move |previous| previous.as_ref().ok().copied().flatten().map(step))
        .map_while(Result::transpose)
        .map(move |crossing| crossing.map_err(searched));
    Ok((state_at_start, crossings))
}
