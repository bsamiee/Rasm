use grib::def::grib2::GridDefinitionTemplate;
use grib::def::grib2::table::ScanningMode;
use grib::def::grib2::template::param_set::{EarthShape, Grid, Rotation};
use grib::def::grib2::template::{Template3_10, Template3_20, Template3_30};
use grib::projection::{self, Lcc, LccParams, Merc, MercParams, Project, Stere, StereParams};
use grib::{GridPointIndex, LatLons};
use itertools::Itertools as _;
use nalgebra::{Rotation2, Rotation3, Vector2, Vector3};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::{meter, millimeter};
use validated::Validated;

use super::{Cell, GRID_RELATIVE};
use crate::Malformed;

// --- [VALUES] --------------------------------------------------------------------------

const MICRODEGREE: f64 = 1.0e-6;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn geographic<G>(grid: &G, geometry: impl Fn(&mut G) -> &mut Grid, basis: Option<(Rotation3<f64>, bool)>, locations: &[(f64, f64)]) -> Result<Vec<Cell<(usize, usize)>>, Malformed>
where G: Clone + GridPointIndex + LatLons {
    let full = Angle::FULL_TURN.get::<degree>();
    let (ni, nj) = grid.grid_shape();
    (ni >= 2 && nj >= 2).ok_or(Malformed::Grid)?;
    let sign = directed(grid.scanning_mode().scans_positively_for_i());
    let [mut meridian, mut parallel] = [grid.clone(), grid.clone()];
    geometry(&mut meridian).ni = 2;
    geometry(&mut parallel).nj = 2;
    let coordinates = |view: &G, coordinate: fn((usize, usize), (f64, f64)) -> Option<(usize, f64)>| {
        Validated::from(view.ij()).map2(Validated::from(view.latlons()), |indices, points| indices.zip(points).filter_map(|(index, point)| coordinate(index, point)).collect_vec())
    };
    let (mut latitudes, mut meridians) = coordinates(&meridian, |(column, row), (latitude, _)| (column == 0).then_some((row, latitude)))
        .map2(coordinates(&parallel, |(column, row), (_, longitude)| (row == 0).then_some((column, longitude))), |latitudes, meridians| (latitudes, meridians))
        .ok()
        .map_err(Malformed::Decode)?;
    let &(_, origin) = meridians.iter().find(|&&(column, _)| column == 0).ok_or(Malformed::Grid)?;
    latitudes.sort_by(|south, north| south.1.total_cmp(&north.1));
    meridians.iter_mut().for_each(|(_, longitude)| *longitude = sign.mul_add((sign * (*longitude - origin)).rem_euclid(full), origin));
    meridians.sort_by(|west, east| west.1.total_cmp(&east.1));
    let angular_error = 8.0 * f64::EPSILON * full;
    meridians.dedup_by(|east, west| east.1 - west.1 <= angular_error);
    let closing = meridians.first().zip(meridians.get(1)).zip(meridians.last()).and_then(|((&(column, first), &(_, next)), &(_, last))| {
        let step = next - first;
        ((first + full - last - step).abs() < step / 2.0).then_some((column, first + full))
    });
    meridians.extend(closing);
    let bracket = |axis: &[(usize, f64)], at: f64| {
        let (first, last) = (axis.first()?.1, axis.last()?.1);
        let aligned = (first - angular_error..=last + angular_error).contains(&at).then(|| at.clamp(first, last))?;
        let index = axis.partition_point(|&(_, node)| node < aligned).saturating_sub(1).min(axis.len().saturating_sub(2));
        let &[(lower, start), (upper, end)] = axis.get(index..)?.first_chunk()?;
        let share = match aligned {
            node if node - start <= angular_error => 0.0,
            node if end - node <= angular_error => 1.0,
            node => (node - start) / (end - start),
        };
        Some(([lower, upper], share))
    };
    (latitudes.len() >= 2 && meridians.len() >= 2 && latitudes.is_sorted_by(|south, north| south.1 < north.1)).ok_or(Malformed::Grid)?;

    locations
        .iter()
        .map(|&(latitude, longitude)| {
            let (latitude, longitude, rotation) = basis.map_or((latitude, longitude, None), |(basis, relative)| {
                let [(sin_latitude, cos_latitude), (sin_longitude, cos_longitude)] = [latitude, longitude].map(|angle| angle.to_radians().sin_cos());
                let radial = Vector3::new(cos_latitude * cos_longitude, cos_latitude * sin_longitude, sin_latitude);
                let native = basis.inverse_transform_vector(&radial);
                let native_latitude = native.z.atan2(native.x.hypot(native.y));
                let native_longitude = native.y.atan2(native.x);
                let rotation = relative.then(|| {
                    let (sine, cosine) = native_longitude.sin_cos();
                    let grid_east = basis * Vector3::new(-sine, cosine, 0.0);
                    let true_east = Vector3::new(-sin_longitude, cos_longitude, 0.0);
                    let true_north = Vector3::new(-sin_latitude * cos_longitude, -sin_latitude * sin_longitude, cos_latitude);
                    Rotation2::new(grid_east.dot(&true_north).atan2(grid_east.dot(&true_east)))
                });
                (native_latitude.to_degrees(), native_longitude.to_degrees(), rotation)
            });
            let longitude = meridians.first().map_or(longitude, |&(_, first)| {
                let displacement = (longitude - first).rem_euclid(full);
                match displacement {
                    wrapped if full - wrapped <= angular_error => first,
                    _ => first + displacement,
                }
            });
            bracket(&latitudes, latitude).zip(bracket(&meridians, longitude)).map(|(rows, columns)| Cell::new(rows, columns, rotation)).ok_or(Malformed::Outside)
        })
        .collect()
}

pub(super) fn rotated(grid: &Grid, rotation: &Rotation) -> Result<(Rotation3<f64>, bool), Malformed> {
    let unit = match (grid.initial_production_domain_basic_angle, grid.basic_angle_subdivisions) {
        (0, _) => Some(MICRODEGREE),
        (_, 0 | u32::MAX) => None,
        (basic, subdivisions) => Some(f64::from(basic) / f64::from(subdivisions)),
    }
    .ok_or(Malformed::Grid)?;
    let latitude = f64::from(rotation.south_pole_lat).mul_add(unit, 90.0).to_radians();
    let longitude = (f64::from(rotation.south_pole_lon) * unit).to_radians();
    let around_pole = |angle| Rotation3::from_axis_angle(&Vector3::z_axis(), angle);
    let basis = around_pole(longitude) * Rotation3::from_axis_angle(&Vector3::y_axis(), -latitude) * around_pole(-f64::from(rotation.rot_angle).to_radians());
    Ok((basis, grid.resolution_and_component_flags.0 & GRID_RELATIVE != 0))
}

pub(super) fn projected((ni, nj): (usize, usize), template: &GridDefinitionTemplate, relative: bool, locations: &[(f64, f64)]) -> Result<Vec<Cell<(usize, usize)>>, Malformed> {
    (ni >= 2 && nj >= 2).ok_or(Malformed::Grid)?;
    let ellipsoid = |shape: &EarthShape| shape.radii().map(|(major, minor)| projection::Ellipsoid::from_a_and_b(major, minor)).ok_or(Malformed::Grid);
    let spacing = |scanning: &ScanningMode, dx: u32, dy: u32| {
        [(dx, scanning.scans_positively_for_i()), (dy, scanning.scans_positively_for_j())].map(|(step, positive)| Length::new::<millimeter>(f64::from(step)).get::<meter>() * directed(positive))
    };
    let radians = |longitude: f64, latitude: f64| (longitude.to_radians(), latitude.to_radians());
    let locate = |projection: &dyn Project, first: (f64, f64), [dx, dy]: [f64; 2]| -> Result<Vec<Cell<(usize, usize)>>, Malformed> {
        ([dx, dy].into_iter().all(|step| step.is_finite() && step != 0.0)).ok_or(Malformed::Grid)?;
        let forward = |point: (f64, f64)| projection.project(&point, false).map_err(Malformed::Projection);
        let origin = forward(first)?;
        let cell = |at: f64, count: usize| {
            let last = (count - 1) as f64;
            let nearest = at.round();
            let relative_error = 8.0 * f64::EPSILON * last;
            let position = match nearest {
                node if (at - node).abs() <= relative_error => node,
                _ => at,
            };
            (0.0..=last).contains(&position).then(|| {
                let lower = position.floor().to_int_saturating::<usize>().min(count - 2);
                ([lower, lower + 1], position - lower as f64)
            })
        };
        let meridian = |longitude| -> Result<_, Malformed> {
            let (south_x, south_y) = forward((longitude, 0.0))?;
            let (north_x, north_y) = forward((longitude, 1.0_f64.to_radians()))?;
            Ok(Rotation2::rotation_between(&Vector2::new(north_x - south_x, north_y - south_y), &Vector2::y()))
        };
        locations
            .iter()
            .map(|&(latitude, longitude)| -> Result<_, Malformed> {
                let site = radians(longitude, latitude);
                let (x, y) = forward(site)?;
                let (rows, columns) = cell((y - origin.1) / dy, nj).zip(cell((x - origin.0) / dx, ni)).ok_or(Malformed::Outside)?;
                let rotation = relative.then(|| meridian(site.0)).transpose()?;
                Ok(Cell::new(rows, columns, rotation))
            })
            .collect()
    };
    match template {
        GridDefinitionTemplate::_3_30(Template3_30 { earth_shape, first_point_lat, first_point_lon, lad, lov, dx, dy, scanning_mode, latin1, latin2, .. }) => {
            let projection = Lcc::new(&LccParams {
                ellipsoid: ellipsoid(earth_shape)?,
                lat_0: f64::from(*lad) * MICRODEGREE,
                lon_0: f64::from(*lov) * MICRODEGREE,
                lat_1: f64::from(*latin1) * MICRODEGREE,
                lat_2: f64::from(*latin2) * MICRODEGREE,
            })
            .map_err(Malformed::Projection)?;
            locate(&projection, radians(f64::from(*first_point_lon) * MICRODEGREE, f64::from(*first_point_lat) * MICRODEGREE), spacing(scanning_mode, *dx, *dy))
        }
        GridDefinitionTemplate::_3_20(Template3_20 { earth_shape, first_point_lat, first_point_lon, lad, lov, dx, dy, projection_centre, scanning_mode, .. }) if !projection_centre.is_bipolar() => {
            let projection = Stere::new(&StereParams {
                ellipsoid: ellipsoid(earth_shape)?,
                lat_ts: f64::from(*lad) * MICRODEGREE,
                lat_0: 90.0 * directed(projection_centre.contains_north_pole_on_projection_plane()),
                lon_0: f64::from(*lov) * MICRODEGREE,
                k_0: 1.0,
            })
            .map_err(Malformed::Projection)?;
            locate(&projection, radians(f64::from(*first_point_lon) * MICRODEGREE, f64::from(*first_point_lat) * MICRODEGREE), spacing(scanning_mode, *dx, *dy))
        }
        GridDefinitionTemplate::_3_10(Template3_10 { earth_shape, first_point_lat, first_point_lon, lad, last_point_lat, last_point_lon, scanning_mode, orientation: 0, .. }) => {
            let full = Angle::FULL_TURN.get::<degree>();
            let [west, east] = [first_point_lon, last_point_lon].map(|&longitude| f64::from(longitude) * MICRODEGREE);
            let (west, east) = match (scanning_mode.scans_positively_for_i(), east - west) {
                (true, gap) if gap < 0.0 => (west, east + full),
                (false, gap) if gap > 0.0 => (west + full, east),
                (true | false, _) => (west, east),
            };
            let projection = Merc::new(&MercParams { ellipsoid: ellipsoid(earth_shape)?, lat_ts: f64::from(*lad) * MICRODEGREE, lon_0: west.midpoint(east) }).map_err(Malformed::Projection)?;
            let [start, end] = [(west, *first_point_lat), (east, *last_point_lat)]
                .try_map(|(longitude, latitude)| projection.project(&radians(longitude, f64::from(latitude) * MICRODEGREE), false).map_err(Malformed::Projection))?;
            let increments = [(end.0 - start.0, ni), (end.1 - start.1, nj)].map(|(span, count)| span / (count - 1) as f64);
            locate(&projection, radians(west, f64::from(*first_point_lat) * MICRODEGREE), increments)
        }
        _ => Err(Malformed::Grid),
    }
}

fn directed(positive: bool) -> f64 { f64::from(positive).mul_add(2.0, -1.0) }
