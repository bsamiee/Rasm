use core::borrow::Borrow;
use core::ffi::CStr;
use core::iter;
use core::mem::DropGuard;
use core::ptr::{self, NonNull};
use std::borrow::Cow;
use std::ffi::CString;
use std::path::Path;

use geo_types::{Point, Rect, coord};
use itertools::Itertools as _;
use nalgebra::Point3;
use proj::wkt::WktVersion;
use proj::{Area, Identifier, Proj, ProjBuilder, ProjCreateError, ProjError, Transform};
use proj_sys::{
    PJ, PJ_COMPARISON_CRITERION_PJ_COMP_EQUIVALENT_EXCEPT_AXIS_ORDER_GEOGCRS, PJ_CONTEXT, PJ_COORD, PJ_DIRECTION_PJ_FWD, PJ_TYPE_PJ_TYPE_BOUND_CRS, PJ_TYPE_PJ_TYPE_COMPOUND_CRS,
    PJ_TYPE_PJ_TYPE_DERIVED_PROJECTED_CRS, PJ_TYPE_PJ_TYPE_PROJECTED_CRS, PROJ_ERR_OTHER,
};
use serde::{Deserialize, Deserializer, Serialize, de};
use uom::si::angle::radian;
use uom::si::f64::{Angle, Length, Ratio};
use uom::si::length::meter;
use uom::si::ratio::ratio;

use crate::{Operation, Position, SiteError, half_turn, located};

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

#[derive(Debug, Clone, PartialEq, Eq, Hash, derive_more::Display, derive_more::AsRef, Serialize)]
#[as_ref(str)]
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

    #[expect(unsafe_code, reason = "PROJ provides projected CRS metadata and cartographic factors only through its C API")]
    pub fn factors(&self) -> Result<(Length, impl Fn(Point3<f64>) -> Result<Factors, SiteError> + use<>), SiteError> {
        let refused = |context: *mut PJ_CONTEXT, errno| self.refused()(ProjCreateError::ProjError(proj_message(context, errno)));
        let context = DropGuard::new(NonNull::new(unsafe { proj_sys::proj_context_create() }).ok_or_else(|| refused(ptr::null_mut(), PROJ_ERR_OTHER.cast_signed()))?, |context| {
            unsafe { proj_sys::proj_context_destroy(context.as_ptr()) };
        });
        let ctx = context.as_ptr();
        let failed = || refused(ctx, unsafe { proj_sys::proj_context_errno(ctx) });
        let create = |definition: &str| {
            let definition = CString::new(definition).map_err(|source| self.refused()(ProjCreateError::ArgumentNulError(source)))?;
            owned(unsafe { proj_sys::proj_create(ctx, definition.as_ptr()) }).ok_or_else(failed)
        };
        let original = create(self.as_ref())?;
        let component = |crs| match unsafe { proj_sys::proj_get_type(crs) } {
            PJ_TYPE_PJ_TYPE_COMPOUND_CRS => Some(owned(unsafe { proj_sys::proj_crs_get_sub_crs(ctx, crs, 0) }).ok_or_else(failed)),
            PJ_TYPE_PJ_TYPE_BOUND_CRS => Some(owned(unsafe { proj_sys::proj_get_source_crs(ctx, crs) }).ok_or_else(failed)),
            _ => None,
        };
        let horizontal = iter::successors(component(original.as_ptr()), |crs| component(crs.as_ref().ok()?.as_ptr())).last().transpose()?;
        let projected = horizontal.as_ref().unwrap_or(&original).as_ptr();
        matches!(unsafe { proj_sys::proj_get_type(projected) }, PJ_TYPE_PJ_TYPE_PROJECTED_CRS | PJ_TYPE_PJ_TYPE_DERIVED_PROJECTED_CRS).ok_or_else(|| SiteError::Unprojected { crs: self.clone() })?;
        let normalize = |crs| owned(unsafe { proj_sys::proj_normalize_for_visualization(ctx, crs) }).ok_or_else(failed);
        let transform = |source, target| {
            let operation = owned(unsafe { proj_sys::proj_create_crs_to_crs_from_pj(ctx, source, target, ptr::null_mut(), ptr::null()) }).ok_or_else(failed)?;
            normalize(operation.as_ptr())
        };
        let axis_rate = |crs, axis| {
            let cs = owned(unsafe { proj_sys::proj_crs_get_coordinate_system(ctx, crs) }).ok_or_else(failed)?;
            let mut rate = 0.0;
            let success =
                unsafe { proj_sys::proj_cs_get_axis_info(ctx, cs.as_ptr(), axis, ptr::null_mut(), ptr::null_mut(), ptr::null_mut(), &raw mut rate, ptr::null_mut(), ptr::null_mut(), ptr::null_mut()) };
            (success != 0).then_some(rate).ok_or_else(failed)
        };
        let grid_rate = axis_rate(projected, 0)?;
        let grid_unit = Length::new::<meter>(grid_rate);
        let geographic = owned(unsafe { proj_sys::proj_crs_get_geodetic_crs(ctx, projected) }).ok_or_else(failed)?;
        let inverse = transform(projected, geographic.as_ptr())?;
        let ordered = normalize(geographic.as_ptr())?;
        let angular = [axis_rate(ordered.as_ptr(), 0)?, axis_rate(ordered.as_ptr(), 1)?];
        let ellipsoid = owned(unsafe { proj_sys::proj_get_ellipsoid(ctx, geographic.as_ptr()) }).ok_or_else(failed)?;
        let (mut major, mut minor) = (0.0, 0.0);
        (unsafe { proj_sys::proj_ellipsoid_get_parameters(ctx, ellipsoid.as_ptr(), &raw mut major, &raw mut minor, ptr::null_mut(), ptr::null_mut()) } != 0).ok_or_else(failed)?;
        let eccentricity_squared = (minor / major).mul_add(-minor / major, 1.0);
        let wgs84 = create(Self::WGS84.as_ref())?;
        let equivalent = unsafe {
            proj_sys::proj_get_type(original.as_ptr()) == PJ_TYPE_PJ_TYPE_PROJECTED_CRS
                && proj_sys::proj_is_equivalent_to_with_ctx(ctx, geographic.as_ptr(), wgs84.as_ptr(), PJ_COMPARISON_CRITERION_PJ_COMP_EQUIVALENT_EXCEPT_AXIS_ORDER_GEOGCRS) != 0
        };
        let degree_rate = axis_rate(wgs84.as_ptr(), 0)?;
        let native_wgs84 = equivalent && angular.iter().all(|rate| rate.total_cmp(&degree_rate).is_eq());
        let to_wgs84 = (!native_wgs84).then(|| transform(original.as_ptr(), wgs84.as_ptr())).transpose()?;
        let crs = self.clone();
        let projection = (to_wgs84, inverse, horizontal.unwrap_or(original), context);
        Ok((grid_unit, move |grid: Point3<f64>| {
            let (datum_shift, native_transform, projection_crs, proj_context) = &projection;
            let outside = || SiteError::Domain { crs: crs.clone(), grid };
            let from_grid = |operation: NonNull<PJ>| {
                let operation = operation.as_ptr();
                let [x, y, ..] = unsafe {
                    proj_sys::proj_errno_reset(operation);
                    proj_sys::proj_trans(operation, PJ_DIRECTION_PJ_FWD, PJ_COORD { v: [grid.x, grid.y, 0.0, f64::INFINITY] }).v
                };
                match unsafe { proj_sys::proj_errno(operation) } {
                    0 => Ok(Point::new(x, y)),
                    errno => Err(crs.failed()(ProjError::Conversion(proj_message(proj_context.as_ptr(), errno)))),
                }
            };
            let geodetic = from_grid(**native_transform)?;
            let [longitude, latitude] = [geodetic.x() * angular[0], geodetic.y() * angular[1]];
            let position = datum_shift.as_ref().map_or(Ok(geodetic), |operation| from_grid(**operation))?;
            let position = located(position).ok_or_else(outside)?;
            let factors = unsafe {
                proj_sys::proj_errno_reset(projection_crs.as_ptr());
                proj_sys::proj_factors(projection_crs.as_ptr(), PJ_COORD { v: [longitude, latitude, 0.0, 0.0] })
            };
            (unsafe { proj_sys::proj_errno(projection_crs.as_ptr()) } == 0).ok_or_else(outside)?;
            let sin = latitude.sin();
            let radius = minor / (eccentricity_squared * sin).mul_add(-sin, 1.0);
            let raised = grid.z.mul_add(grid_rate, radius);
            let elevation_scale = (raised.is_finite() && raised > 0.0).then_some(raised).map(|height| radius / height).filter(|&scale| scale.is_finite() && scale > 0.0).ok_or_else(outside)?;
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

    fn refused(&self) -> impl Fn(ProjCreateError) -> SiteError { move |source| SiteError::Create { operation: Operation::Crs(self.clone()), source } }

    fn failed(&self) -> impl Fn(ProjError) -> SiteError { move |source| SiteError::Proj { operation: Operation::Crs(self.clone()), source } }
}

impl<'de> Deserialize<'de> for Crs {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where D: Deserializer<'de> {
        Self::try_from(Cow::deserialize(deserializer)?).map_err(de::Error::custom)
    }
}

impl TryFrom<Cow<'static, str>> for Crs {
    type Error = SiteError;

    fn try_from(value: Cow<'static, str>) -> Result<Self, SiteError> {
        let crs = Self(value);
        let proj = crs.proj()?;
        proj.create_crs_to_crs_from_pj(&proj, None, None).map_err(crs.refused())?;
        let stated = crs.as_ref().split_once(':');
        let exact = |identifier: &Identifier| -> Result<bool, SiteError> {
            let contains = |(candidate, confidence): &(Proj, i32)| Ok::<_, SiteError>(*confidence == 100 && candidate.identifiers().map_err(crs.failed())?.contains(identifier));
            let identified = || match proj.identify(Some(&identifier.auth_name)) {
                Err(ProjError::Identify) => Ok::<_, SiteError>(false),
                candidates => Ok(candidates.map_err(crs.failed())?.into_iter().try_find(contains)?.is_some()),
            };
            Ok(stated == Some((identifier.auth_name.as_str(), identifier.code.as_str())) || identified()?)
        };
        let canonical = proj.identifiers().map_err(crs.failed())?.into_iter().try_find(exact)?;
        Ok(canonical.map_or(crs, |identifier| Self(Cow::Owned(identifier.to_string()))))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct Transformation {
    proj: Proj,
    pair: [Crs; 2],
}

impl Transformation {
    pub fn new(from: Crs, to: Crs, context: Context<'_>) -> Result<Self, SiteError> {
        let builder = context.search_path.into_iter().try_fold(ProjBuilder::new(), |mut builder, path| {
            builder.set_search_paths(path).map(|()| builder).map_err(|source| SiteError::Proj { operation: Operation::Search(path.to_path_buf()), source })
        })?;
        let proj = builder.proj_known_crs(from.as_ref(), to.as_ref(), context.area).map_err(|source| SiteError::Create { operation: Operation::Transformation([from.clone(), to.clone()]), source })?;
        Ok(Self { proj, pair: [from, to] })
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

    fn failed(&self, source: ProjError) -> SiteError { SiteError::Proj { operation: Operation::Transformation(self.pair.clone()), source } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[expect(unsafe_code, reason = "PROJ objects need their matching destructor")]
fn owned(object: *mut PJ) -> Option<DropGuard<NonNull<PJ>, impl FnOnce(NonNull<PJ>)>> {
    NonNull::new(object).map(|object| {
        DropGuard::new(object, |object: NonNull<PJ>| {
            unsafe { proj_sys::proj_destroy(object.as_ptr()) };
        })
    })
}

#[expect(unsafe_code, reason = "PROJ returns a C string for the context's error number")]
fn proj_message(context: *mut PJ_CONTEXT, errno: i32) -> String {
    let message = unsafe { proj_sys::proj_context_errno_string(context, errno) };
    NonNull::new(message.cast_mut()).map_or_else(|| format!("PROJ error number {errno}"), |message| unsafe { CStr::from_ptr(message.as_ptr()) }.to_string_lossy().into_owned())
}

fn rects([west, south, east, north]: [f64; 4]) -> impl Iterator<Item = Rect<f64>> {
    let span = |left: f64, right: f64| Rect::new(coord! { x: left, y: south }, coord! { x: right, y: north });
    let antimeridian = (west > east).then(half_turn);
    iter::once(span(west, antimeridian.unwrap_or(east))).chain(antimeridian.map(|edge| span(-edge, east)))
}
