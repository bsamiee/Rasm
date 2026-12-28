use core::iter;
use std::borrow::Cow;

use geo_types::Coord;
use itertools::Itertools;
use kurbo::{Point, Rect};
use pdf_oxide::measure::CoordinateSystem;
use rasm_site::crs::{Context, Crs, Encoding, Transformation};
use serde::de::IgnoredAny;
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use uom::si::angle::degree;
use uom::si::f64::Angle;

use super::geospatial::RegistrationError;

// --- [VALUES] --------------------------------------------------------------------------

pub(super) const GEOGRAPHIC: &str = "GEOGCS";
pub(super) const PROJECTED: &str = "PROJCS";

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CONTROL_POINTS]

pub(super) enum Grid {
    Geographic(Option<Crs>),
    Projected,
    Legacy(Crs),
}

impl Grid {
    pub(super) fn declared(system: Option<&CoordinateSystem>, iso: bool) -> Result<(Crs, Self), RegistrationError> {
        let system = system.ok_or(RegistrationError::MissingCrs)?;
        let crs = crs(system)?;
        let coordinates = Self::new(&crs, iso)?;
        match coordinates.name() {
            name if name == system.kind => Ok((crs, coordinates)),
            _ => Err(RegistrationError::CrsKind(crs)),
        }
    }

    pub(super) fn new(crs: &Crs, iso: bool) -> Result<Self, RegistrationError> {
        let json = crs.encode(Encoding::Projjson)?;
        let definition = Definition::parse(&json)?;
        (definition.coordinate_system.axis.len() == 2).ok_or_else(|| RegistrationError::CrsKind(crs.clone()))?;
        match definition.kind {
            Kind::Projected if iso => Ok(Self::Projected),
            Kind::Projected => {
                let base = definition.base_crs.ok_or(RegistrationError::GeographicBase)?;
                Ok(Self::Legacy(Definition::parse(base.get())?.degrees()?))
            }
            Kind::Geographic if definition.coordinate_system.axis.iter().all(|axis| matches!(axis.unit, Unit::Degree)) => Ok(Self::Geographic(None)),
            Kind::Geographic => Ok(Self::Geographic(Some(definition.degrees()?))),
            Kind::Other => Err(RegistrationError::CrsKind(crs.clone())),
        }
    }

    pub(super) const fn name(&self) -> &'static str {
        match self {
            Self::Geographic(_) => GEOGRAPHIC,
            Self::Legacy(_) | Self::Projected => PROJECTED,
        }
    }

    pub(super) fn decode<'points>(&self, crs: &Crs, local: &'points [f64], world: &'points [f64]) -> Result<impl Iterator<Item = Result<(Point, Point), RegistrationError>>, RegistrationError> {
        (!local.is_empty() && local.len() == world.len()).ok_or(RegistrationError::Controls)?;
        let [positions, targets] = [local, world].try_map(|data| pairs(data).ok_or(RegistrationError::Controls))?;
        let transform = match self {
            Self::Legacy(base) => Some(Transformation::new(base.clone(), crs.clone(), Context::default())?),
            Self::Geographic(_) | Self::Projected => None,
        };
        Ok(iter::zip(positions, targets).map(move |(position, target)| {
            let target = match self {
                Self::Projected => target,
                Self::Geographic(_) | Self::Legacy(_) => {
                    let coordinate = geographic(target.y, target.x)?;
                    let Coord { x, y } = transform.as_ref().map_or(Ok(coordinate), |project| project.coordinate(coordinate))?;
                    Point::new(x, y)
                }
            };
            (unit_point(position) && target.is_finite()).then_some((position, target)).ok_or(RegistrationError::Controls)
        }))
    }

    pub(super) fn encode(&self, crs: &Crs, controls: &[(Point, Coord<f64>)], normalized: impl Fn(Point) -> Option<Point>) -> Result<Vec<(Point, Point)>, RegistrationError> {
        let transform = match self {
            Self::Geographic(Some(base)) | Self::Legacy(base) => Some(Transformation::new(crs.clone(), base.clone(), Context::default())?),
            Self::Geographic(None) | Self::Projected => None,
        };
        controls
            .iter()
            .map(|&(local, coordinate)| {
                let local = normalized(local).ok_or(RegistrationError::Controls)?;
                let position = transform.as_ref().map_or(Ok(coordinate), |project| project.coordinate(coordinate))?;
                let target = match self {
                    Self::Projected => Point::new(position.x, position.y),
                    Self::Geographic(_) | Self::Legacy(_) => {
                        let Coord { x, y } = geographic(position.x, position.y)?;
                        Point::new(y, x)
                    }
                };
                target.is_finite().then_some((local, target)).ok_or(RegistrationError::Controls)
            })
            .collect()
    }

    pub(super) fn longitude_extent(&self, values: impl Iterator<Item = f64>) -> Result<(), RegistrationError> {
        match self {
            Self::Geographic(_)
                if let Some((west, east)) = Itertools::minmax(values).into_option()
                    && east - west > Angle::HALF_TURN.get::<degree>() =>
                Err(RegistrationError::Longitude),
            Self::Geographic(_) | Self::Legacy(_) | Self::Projected => Ok(()),
        }
    }
}

// --- [PROJJSON]

#[derive(Clone, Copy, Default, Serialize, Deserialize)]
enum Kind {
    #[default]
    #[serde(rename = "GeographicCRS")]
    Geographic,
    #[serde(rename = "ProjectedCRS")]
    Projected,
    #[serde(other)]
    Other,
}

#[derive(Serialize, Deserialize)]
struct Definition<'json> {
    #[serde(rename = "type", default)]
    kind: Kind,
    name: String,
    coordinate_system: Axes,
    #[serde(borrow, skip_serializing)]
    base_crs: Option<&'json RawValue>,
    #[serde(borrow, skip_serializing_if = "Option::is_none")]
    datum: Option<&'json RawValue>,
    #[serde(borrow, skip_serializing_if = "Option::is_none")]
    datum_ensemble: Option<&'json RawValue>,
    #[serde(borrow, skip_serializing_if = "Option::is_none")]
    deformation_models: Option<&'json RawValue>,
}

impl<'json> Definition<'json> {
    fn parse(json: &'json str) -> Result<Self, RegistrationError> {
        let mut input = serde_json::Deserializer::from_str(json);
        let definition = serde_path_to_error::deserialize(&mut input)?;
        input.end()?;
        Ok(definition)
    }

    fn degrees(mut self) -> Result<Crs, RegistrationError> {
        (matches!(self.kind, Kind::Geographic) && self.coordinate_system.axis.len() == 2).ok_or(RegistrationError::GeographicBase)?;
        self.coordinate_system.axis.iter_mut().for_each(|axis| axis.unit = Unit::Degree);
        Ok(Crs::try_from(Cow::Owned(serde_json::to_string(&self)?))?)
    }
}

#[derive(Serialize, Deserialize)]
struct Axes {
    subtype: String,
    axis: Vec<Axis>,
}

#[derive(Serialize, Deserialize)]
struct Axis {
    name: String,
    abbreviation: String,
    direction: String,
    unit: Unit,
}

#[derive(Serialize, Deserialize)]
enum Unit {
    #[serde(rename = "degree")]
    Degree,
    #[serde(untagged, skip_serializing)]
    Other(IgnoredAny),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn crs(system: &CoordinateSystem) -> Result<Crs, RegistrationError> {
    let declared =
        system.wkt.as_deref().map(str::trim).filter(|wkt| !wkt.is_empty()).map(str::to_owned).or_else(|| system.epsg.map(|code| format!("EPSG:{code}"))).ok_or(RegistrationError::MissingCrs)?;
    Ok(Crs::try_from(Cow::Owned(declared))?)
}

fn geographic(x: f64, y: f64) -> Result<Coord<f64>, RegistrationError> { (y.abs() <= Angle::HALF_TURN.get::<degree>() * 0.5).then_some(Coord { x, y }).ok_or(RegistrationError::Latitude(y)) }

pub(super) fn includes(bounds: Rect, point: Point) -> bool { bounds.contains_rect(Rect::from_points(point, point)) }

pub(super) fn unit_point(point: Point) -> bool { includes(Rect::new(0.0, 0.0, 1.0, 1.0), point) }

pub(super) fn pairs(values: &[f64]) -> Option<impl ExactSizeIterator<Item = Point>> {
    let (pairs, trailing) = values.as_chunks::<2>();
    trailing.is_empty().then(|| pairs.iter().map(|&[x, y]| Point::new(x, y)))
}
