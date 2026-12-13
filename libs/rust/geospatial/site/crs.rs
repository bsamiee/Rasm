use core::borrow::Borrow;
use core::ffi::CStr;
use core::iter;
use core::ptr::NonNull;
use std::borrow::Cow;
use std::ffi::CString;
use std::path::Path;

use geo::BoundingRect;
use geo_types::{Point, Rect, coord};
use itertools::Itertools as _;
use nalgebra::Point3;
use proj::wkt::WktVersion;
use proj::{Area, Proj, ProjBuilder, ProjCreateError, ProjError, Transform};
use proj_sys::{PJ, PJ_CONTEXT, PJ_COORD, PJ_FACTORS, PROJ_ERR_OTHER};
use projjson::common::{CustomUnit, Measure, PredefinedUnit, Unit, UnitType, ValueAndUnit};
use projjson::crs::{self, GeodeticCrs, GeodeticCrsType};
use projjson::cs::{Axis, AxisDirection, CoordinateSystem, CoordinateSystemSubtype};
use projjson::datum::{DatumEnsemble, Ellipsoid, FlattenedEllipsoid, GeodeticDatum, Sphere, TwoAxisEllipsoid};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::value::Serializer;
use uom::si::angle::{degree, radian};
use uom::si::f64::{Angle, Length, Ratio};
use uom::si::length::meter;
use uom::si::ratio::ratio;

use crate::{Boundary, Operation, Position, SiteError, half_turn, located};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(derive_more::Debug)]
pub enum Encoding {
    Wkt(#[debug(skip)] Option<WktVersion>),
    Projjson,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Factors {
    pub position: Position,
    pub meridian_convergence: Angle,
    pub meridional_scale: Ratio,
    pub parallel_scale: Ratio,
    pub areal_scale: Ratio,
    pub elevation_scale: Ratio,
    pub grid_unit: Length,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Extent {
    pub description: Option<String>,
    pub bounds: Vec<Rect<f64>>,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct Context<'path> {
    pub area: Option<Area>,
    pub search_path: Option<&'path Path>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, derive_more::Display, derive_more::AsRef, Serialize, Deserialize)]
#[as_ref(str)]
#[serde(try_from = "Cow<'static, str>")]
pub struct Crs(Cow<'static, str>);

impl Crs {
    pub const WGS84: Self = Self(Cow::Borrowed("EPSG:4326"));

    #[must_use]
    pub fn universal(position: Position) -> Self {
        let (east, north) = position.0.x_y();
        let zone = match (north, east) {
            (56.0..64.0, 3.0..12.0) => 32,
            (72.0.., 0.0..9.0) => 31,
            (72.0.., 9.0..21.0) => 33,
            (72.0.., 21.0..33.0) => 35,
            (72.0.., 33.0..42.0) => 37,
            _ => (east.floor() + 180.0).rem_euclid(360.0).div_euclid(6.0).to_int_saturating::<u32>() + 1,
        };
        let code = match north {
            84.0.. => 32_661,
            ..-80.0 => 32_761,
            ..0.0 => 32_700_u32 + zone,
            _ => 32_600_u32 + zone,
        };
        Self(Cow::Owned(format!("EPSG:{code}")))
    }

    pub fn factors(&self) -> Result<(Length, impl Fn(Point3<f64>) -> Result<Factors, SiteError> + use<>), SiteError> {
        fn projected(definition: crs::Crs) -> Option<crs::ProjectedCrs> {
            match definition {
                crs::Crs::Projected(projected) => Some(*projected),
                crs::Crs::Compound(compound) => become projected(compound.components.into_iter().next()?),
                crs::Crs::Bound(bound) => become projected(bound.source_crs),
                crs::Crs::Geodetic(_)
                | crs::Crs::Vertical(_)
                | crs::Crs::Engineering(_)
                | crs::Crs::Parametric(_)
                | crs::Crs::Temporal(_)
                | crs::Crs::DerivedGeodetic(_)
                | crs::Crs::DerivedProjected(_)
                | crs::Crs::DerivedVertical(_)
                | crs::Crs::DerivedEngineering(_)
                | crs::Crs::DerivedParametric(_)
                | crs::Crs::DerivedTemporal(_) => None,
            }
        }
        let unprojected = || SiteError::Unprojected { crs: self.clone() };
        let linear = |unit: &Unit| match unit {
            Unit::Predefined(PredefinedUnit::Metre) => Some(1.0),
            Unit::Custom(CustomUnit { r#type: UnitType::LinearUnit, conversion_factor: Some(factor), .. }) => Some(f64::from(*factor)),
            Unit::Predefined(PredefinedUnit::Degree | PredefinedUnit::Unity) | Unit::Custom(CustomUnit { .. }) => None,
        };
        let metres = |measure: &Measure| match measure {
            Measure::Value(value) => Some(f64::from(*value)),
            Measure::ValueAndUnit(ValueAndUnit { value, unit }) => linear(unit).map(|unit| f64::from(*value) * unit),
        };
        let projected = projected(self.projjson(&self.proj()?)?).ok_or_else(unprojected)?;
        let ellipsoid = match (&projected.base_crs.datum, &projected.base_crs.datum_ensemble) {
            (Some(GeodeticDatum::GeodeticReferenceFrame(datum)), _) => Some(&datum.ellipsoid),
            (Some(GeodeticDatum::DynamicGeodeticReferenceFrame(datum)), _) => Some(&datum.ellipsoid),
            (None, Some(DatumEnsemble { ellipsoid: Some(ellipsoid), .. })) => Some(ellipsoid),
            (None, None | Some(DatumEnsemble { ellipsoid: None, .. })) => None,
        }
        .ok_or_else(unprojected)?;
        let (major, flattening) = match ellipsoid {
            Ellipsoid::InverseFlattening(FlattenedEllipsoid { semi_major_axis, inverse_flattening, .. }) => metres(semi_major_axis).map(|major| (major, f64::from(*inverse_flattening).recip())),
            Ellipsoid::SemiMinorAxis(TwoAxisEllipsoid { semi_major_axis, semi_minor_axis, .. }) =>
                metres(semi_major_axis).zip(metres(semi_minor_axis)).map(|(major, minor)| (major, 1.0 - minor / major)),
            Ellipsoid::Sphere(Sphere { radius, .. }) => metres(radius).map(|radius| (radius, 0.0)),
        }
        .ok_or_else(unprojected)?;
        let grid_unit = Length::new::<meter>(projected.coordinate_system.axis.first().and_then(|axis| axis.unit.as_ref()).and_then(linear).ok_or_else(unprojected)?);
        let axis = |name: &str, abbreviation: &str, direction| Axis {
            schema: None,
            r#type: None,
            name: name.into(),
            abbreviation: abbreviation.into(),
            direction,
            meridian: None,
            unit: Some(Unit::Predefined(PredefinedUnit::Degree)),
            minimum_value: None,
            maximum_value: None,
            range_meaning: None,
            id: None,
            ids: None,
        };
        let projection = serde_path_to_error::serialize(&projected, Serializer).map_err(self.converted())?.to_string();
        let geographic = GeodeticCrs {
            r#type: Some(GeodeticCrsType::GeographicCrs),
            coordinate_system: Some(CoordinateSystem {
                schema: None,
                r#type: None,
                name: None,
                subtype: CoordinateSystemSubtype::Ellipsoidal,
                axis: vec![axis("Longitude", "lon", AxisDirection::East), axis("Latitude", "lat", AxisDirection::North)],
                id: None,
                ids: None,
            }),
            ..projected.base_crs
        };
        let geographic = serde_path_to_error::serialize(&geographic, Serializer).map_err(self.converted())?.to_string();
        let inverse = Proj::new_known_crs(self.as_ref(), &geographic, None).map_err(self.refused())?;
        let wgs84 = Proj::new_known_crs(self.as_ref(), Self::WGS84.as_ref(), None).map_err(self.refused())?;
        let (crs, distortion, eccentricity_squared) = (self.clone(), Distortion::new(self, &projection)?, flattening * (2.0 - flattening));
        Ok((grid_unit, move |grid: Point3<f64>| {
            let (outside, point) = (|| SiteError::Domain { crs: crs.clone(), grid }, Point::new(grid.x, grid.y));
            let position = located(wgs84.convert(point).map_err(crs.failed())?).ok_or_else(outside)?;
            let geodetic: Point<f64> = inverse.convert(point).map_err(crs.failed())?;
            let factors = distortion.at(geodetic).ok_or_else(outside)?;
            let sin = Angle::new::<degree>(geodetic.y()).get::<radian>().sin();
            let radius = major * (1.0 - eccentricity_squared).sqrt() / (eccentricity_squared * sin).mul_add(-sin, 1.0);
            let raised = grid.z.mul_add(grid_unit.get::<meter>(), radius);
            let elevation_scale = (raised.is_finite() && raised > 0.0).then_some(raised).map(|height| radius / height).filter(|scale| scale.is_finite() && *scale > 0.0).ok_or_else(outside)?;
            Ok(Factors {
                position,
                meridian_convergence: Angle::new::<radian>(factors.meridian_convergence),
                meridional_scale: Ratio::new::<ratio>(factors.meridional_scale),
                parallel_scale: Ratio::new::<ratio>(factors.parallel_scale),
                areal_scale: Ratio::new::<ratio>(factors.areal_scale),
                elevation_scale: Ratio::new::<ratio>(elevation_scale),
                grid_unit,
            })
        }))
    }

    pub fn area_of_use(&self) -> Result<Extent, SiteError> {
        match self.proj()?.area_of_use() {
            Ok((area, description)) => Ok(Extent { description, bounds: area.into_iter().flat_map(|Area { north, south, east, west }| rects([west, south, east, north])).collect() }),
            Err(ProjError::UnknownAreaOfUse) => Ok(Extent { description: None, bounds: Vec::new() }),
            Err(source) => Err(self.failed()(source)),
        }
    }

    pub fn encode(&self, encoding: Encoding) -> Result<String, SiteError> {
        let proj = self.proj()?;
        match encoding {
            Encoding::Wkt(version) => proj.as_wkt(version, None),
            Encoding::Projjson => proj.to_projjson(None, None, None),
        }
        .map_err(self.failed())
    }

    fn proj(&self) -> Result<Proj, SiteError> { Proj::new(self.as_ref()).map_err(self.refused()) }

    fn projjson<T>(&self, proj: &Proj) -> Result<T, SiteError>
    where T: DeserializeOwned {
        let text = proj.to_projjson(None, None, None).map_err(self.failed())?;
        let mut document = serde_json::Deserializer::from_str(&text);
        serde_path_to_error::deserialize(&mut document)
            .and_then(|decoded| document.end().map(|()| decoded).map_err(|source| serde_path_to_error::Error::new(serde_path_to_error::Track::new().path(), source)))
            .map_err(self.converted())
    }

    fn refused(&self) -> impl Fn(ProjCreateError) -> SiteError { move |source| SiteError::Create { operation: Operation::Crs(self.clone()), source } }

    fn failed(&self) -> impl Fn(ProjError) -> SiteError { move |source| SiteError::Proj { operation: Operation::Crs(self.clone()), source } }

    fn converted(&self) -> impl Fn(serde_path_to_error::Error<serde_json::Error>) -> SiteError { move |source| SiteError::Projjson { crs: self.clone(), source } }
}

impl TryFrom<Cow<'static, str>> for Crs {
    type Error = SiteError;

    fn try_from(value: Cow<'static, str>) -> Result<Self, SiteError> {
        let crs = Self(value);
        let proj = crs.proj()?;
        proj.create_crs_to_crs_from_pj(&proj, None, None).map_err(crs.refused())?;
        let stated = crs.as_ref().split_once(':');
        let canonical = proj.identifiers().map_err(crs.failed())?.into_iter().try_find(|identifier| {
            if stated == Some((identifier.auth_name.as_str(), identifier.code.as_str())) {
                Ok(true)
            } else {
                match proj.identify(Some(&identifier.auth_name)) {
                    Ok(candidates) => candidates
                        .into_iter()
                        .filter(|&(_, confidence)| confidence == 100)
                        .try_fold(false, |matched, (candidate, _)| Ok(matched || candidate.identifiers().map_err(crs.failed())?.contains(identifier))),
                    Err(ProjError::Identify) => Ok(false),
                    Err(source) => Err(crs.failed()(source)),
                }
            }
        })?;
        Ok(canonical.map_or(crs, |identifier| Self(Cow::Owned(identifier.to_string()))))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct Transformation {
    proj: Proj,
    from: Crs,
    to: Crs,
}

impl Transformation {
    pub fn new(from: Crs, to: Crs, context: Context<'_>) -> Result<Self, SiteError> {
        let builder = context.search_path.into_iter().try_fold(ProjBuilder::new(), |mut builder, path| {
            builder.set_search_paths(path).map(|()| builder).map_err(|source| SiteError::Proj { operation: Operation::Search(path.to_path_buf()), source })
        })?;
        let proj = builder
            .proj_known_crs(from.as_ref(), to.as_ref(), context.area)
            .map_err(|source| SiteError::Create { operation: Operation::Transformation { from: from.clone(), to: to.clone() }, source })?;
        Ok(Self { proj, from, to })
    }

    pub fn apply<G>(&self, mut geometry: G) -> Result<G, SiteError>
    where G: Transform<f64> {
        geometry.transform(&self.proj).map(|()| geometry).map_err(|source| self.failed(source))
    }

    pub fn bounds<I>(&self, region: I, densify_points: i32) -> Result<Vec<Rect<f64>>, SiteError>
    where I: IntoIterator<Item: Borrow<Rect<f64>>> {
        region
            .into_iter()
            .map(|rect| {
                let (min, max) = (rect.borrow().min(), rect.borrow().max());
                self.proj.transform_bounds(min.x, min.y, max.x, max.y, densify_points).map(rects)
            })
            .process_results(|parts| parts.flatten().collect())
            .map_err(|source| self.failed(source))
    }

    fn failed(&self, source: ProjError) -> SiteError { SiteError::Proj { operation: Operation::Transformation { from: self.from.clone(), to: self.to.clone() }, source } }
}

struct Distortion {
    context: NonNull<PJ_CONTEXT>,
    crs: NonNull<PJ>,
}

#[expect(unsafe_code, reason = "PROJ proj_factors uses proj-sys FFI until proj provides a safe wrapper")]
impl Distortion {
    fn new(crs: &Crs, projection: &str) -> Result<Self, SiteError> {
        let refused = |message: String| crs.refused()(ProjCreateError::ProjError(message));
        let message = |context: *mut PJ_CONTEXT, errno: i32| {
            let text = unsafe { proj_sys::proj_context_errno_string(context, errno) };
            NonNull::new(text.cast_mut()).map_or_else(|| format!("PROJ error number {errno}"), |text| unsafe { CStr::from_ptr(text.as_ptr()) }.to_string_lossy().into_owned())
        };
        let definition = CString::new(projection).map_err(|source| crs.refused()(ProjCreateError::ArgumentNulError(source)))?;
        let context = NonNull::new(unsafe { proj_sys::proj_context_create() }).ok_or_else(|| refused(message(core::ptr::null_mut(), PROJ_ERR_OTHER.cast_signed())))?;
        NonNull::new(unsafe { proj_sys::proj_create(context.as_ptr(), definition.as_ptr()) }).map(|created| Self { context, crs: created }).ok_or_else(|| {
            let failure = refused(message(context.as_ptr(), unsafe { proj_sys::proj_context_errno(context.as_ptr()) }));
            unsafe { proj_sys::proj_context_destroy(context.as_ptr()) };
            failure
        })
    }

    fn at(&self, geodetic: Point<f64>) -> Option<PJ_FACTORS> {
        let [longitude, latitude] = [geodetic.x(), geodetic.y()].map(|degrees| Angle::new::<degree>(degrees).get::<radian>());
        let factors = unsafe {
            proj_sys::proj_errno_reset(self.crs.as_ptr());
            proj_sys::proj_factors(self.crs.as_ptr(), PJ_COORD { v: [longitude, latitude, 0.0, 0.0] })
        };
        (unsafe { proj_sys::proj_errno(self.crs.as_ptr()) } == 0).then_some(factors)
    }
}

#[expect(unsafe_code, reason = "PROJ context and CRS handles release through proj-sys FFI")]
impl Drop for Distortion {
    fn drop(&mut self) {
        unsafe { proj_sys::proj_destroy(self.crs.as_ptr()) };
        unsafe { proj_sys::proj_context_destroy(self.context.as_ptr()) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl From<&Boundary> for Area {
    fn from(value: &Boundary) -> Self {
        let half = half_turn();
        let whole = value.extent;
        let split = whole.min().x.total_cmp(&-half).is_eq() && whole.max().x.total_cmp(&half).is_eq();
        let (west, east) = if split {
            value
                .iter()
                .filter_map(BoundingRect::bounding_rect)
                .fold((half, -half), |(west, east), rect| if rect.center().x >= 0.0 { (west.min(rect.min().x), east) } else { (west, east.max(rect.max().x)) })
        } else {
            (whole.min().x, whole.max().x)
        };
        Self { west, south: whole.min().y, east, north: whole.max().y }
    }
}

fn rects([west, south, east, north]: [f64; 4]) -> impl Iterator<Item = Rect<f64>> {
    let span = |left: f64, right: f64| Rect::new(coord! { x: left, y: south }, coord! { x: right, y: north });
    let split = west > east;
    iter::once(span(west, if split { half_turn() } else { east })).chain(split.then(|| span(-half_turn(), east)))
}
