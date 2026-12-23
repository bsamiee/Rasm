use core::borrow::Borrow;
use core::cell::RefCell;
use core::ffi::{CStr, c_char, c_void};
use core::mem::DropGuard;
use core::num::NonZero;
use core::ptr::{self, NonNull};
use core::str::Utf8Error;
use std::ffi::CString;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::rc::Rc;

use geo::MapCoordsInPlace;
use geo_types::{Coord, Point, Rect};
use itertools::Itertools as _;
use nalgebra::Point3;
use proj::{Area, ProjCreateError, ProjError};
use proj_sys::{
    PJ, PJ_COMPARISON_CRITERION_PJ_COMP_EQUIVALENT_EXCEPT_AXIS_ORDER_GEOGCRS, PJ_CONTEXT, PJ_COORD, PJ_DIRECTION, PJ_DIRECTION_PJ_FWD, PJ_DIRECTION_PJ_INV, PJ_TYPE_PJ_TYPE_BOUND_CRS,
    PJ_TYPE_PJ_TYPE_COMPOUND_CRS, PJ_TYPE_PJ_TYPE_DERIVED_PROJECTED_CRS, PJ_TYPE_PJ_TYPE_PROJECTED_CRS, PROJ_ERR_COORD_TRANSFM_INVALID_COORD, PROJ_ERR_COORD_TRANSFM_NO_CONVERGENCE,
    PROJ_ERR_COORD_TRANSFM_OUTSIDE_PROJECTION_DOMAIN, PROJ_ERR_OTHER,
};
use serde::{Deserialize, Serialize};
use uom::si::angle::radian;
use uom::si::f64::{Angle, Length, Ratio};
use uom::si::length::meter;
use uom::si::ratio::ratio;

use super::{Context, Crs, Operation, rects};
use crate::{Elevation, Position, SiteError};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [COORDINATE_OPERATIONS]

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct GridUnits {
    pub easting: Length,
    pub northing: Length,
    pub vertical: Length,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Factors {
    pub position: Position,
    pub meridian_convergence: Angle,
    pub meridional_scale: Ratio,
    pub parallel_scale: Ratio,
    pub areal_scale: Ratio,
    pub elevation_scale: Ratio,
}

#[derive(Debug)]
pub struct Projection {
    horizontal: Object,
    geographic: Object,
    wgs84: Option<Object>,
    crs: Crs,
    axes: [Length; 3],
    semi_minor: f64,
    eccentricity_squared: f64,
    prime_meridian: f64,
}

impl Projection {
    #[expect(unsafe_code, reason = "PROJ supplies geographic CRS, ellipsoid and coordinate-system metadata through its native API")]
    pub(super) fn new(crs: &Crs, context: Context<'_>) -> Result<Self, SiteError> {
        fn components(reference: Object, definition: &Crs) -> Result<(Object, Option<Object>, Option<Object>), SiteError> {
            match unsafe { proj_sys::proj_get_type(reference.handle.as_ptr()) } {
                PJ_TYPE_PJ_TYPE_COMPOUND_CRS => {
                    let component = |index| reference.with(|ctx, compound| unsafe { proj_sys::proj_crs_get_sub_crs(ctx, compound, index) }).map_err(definition.refused());
                    let (projected, bound, _) = components(component(0)?, definition)?;
                    Ok((projected, bound, Some(component(1)?)))
                }
                PJ_TYPE_PJ_TYPE_BOUND_CRS => {
                    let (projected, _, vertical) = components(reference.derive(proj_sys::proj_get_source_crs).map_err(definition.refused())?, definition)?;
                    Ok((projected, Some(reference), vertical))
                }
                PJ_TYPE_PJ_TYPE_PROJECTED_CRS | PJ_TYPE_PJ_TYPE_DERIVED_PROJECTED_CRS => Ok((reference, None, None)),
                _ => Err(SiteError::Unprojected { crs: definition.clone() }),
            }
        }

        let native = NativeContext::new(context.search_path, || Operation::Crs(crs.clone()))?;
        let reference = native.create(crs).map_err(crs.refused())?;
        let (horizontal, bound, height_crs) = components(reference, crs)?;
        let prepare = || {
            let visual = horizontal.derive(proj_sys::proj_normalize_for_visualization)?;
            let axes = visual.grid_units(height_crs.as_ref())?;
            let base = horizontal.derive(proj_sys::proj_crs_get_geodetic_crs)?;
            let (semi_minor, eccentricity_squared) = base.ellipsoid()?;
            let prime_meridian = base.prime_meridian()?;
            let degree_base = base.with(|ctx, geodetic| unsafe { proj_sys::proj_crs_alter_cs_angular_unit(ctx, geodetic, ptr::null(), 0.0, ptr::null(), ptr::null()) })?;
            let geographic = visual.between(&degree_base, None)?;
            let world = native.create(&Crs::WGS84)?;
            let same_datum = unsafe {
                proj_sys::proj_is_equivalent_to_with_ctx(
                    native.handle.as_ptr(),
                    degree_base.handle.as_ptr(),
                    world.handle.as_ptr(),
                    PJ_COMPARISON_CRITERION_PJ_COMP_EQUIVALENT_EXCEPT_AXIS_ORDER_GEOGCRS,
                ) != 0
            };
            let wgs84 = match bound {
                Some(bound) => Some(bound.rebase(&visual)?.between(&world, context.area)?),
                None if same_datum => None,
                None => Some(visual.between(&world, context.area)?),
            };
            Ok(Self { horizontal, geographic, wgs84, crs: crs.clone(), axes, semi_minor, eccentricity_squared, prime_meridian })
        };
        prepare().map_err(crs.refused())
    }

    #[must_use]
    pub const fn units(&self) -> GridUnits {
        let [easting, northing, vertical] = self.axes;
        GridUnits { easting, northing, vertical: Length { value: vertical.value.abs(), ..vertical } }
    }

    pub(crate) const fn vertical_unit(&self) -> Length { self.axes[2] }

    pub fn grid_position(&self, position: Position, elevation: Elevation) -> Result<Point3<f64>, SiteError> {
        let projection = self.wgs84.as_ref().unwrap_or(&self.geographic);
        let [x, y] = projection.transform(PJ_DIRECTION_PJ_INV, position.0.x_y()).map_err(|code| self.crs.failed()(projection.context.conversion(code.get())))?;
        let grid = Point3::new(x, y, (*elevation / self.vertical_unit()).get::<ratio>());
        grid.iter().all(|coordinate| coordinate.is_finite()).then_some(grid).ok_or_else(|| SiteError::Domain { crs: self.crs.clone(), grid, source: None })
    }

    #[expect(unsafe_code, reason = "PROJ evaluates cartographic factors at geographic longitude and latitude in radians")]
    pub fn factors(&self, grid: Point3<f64>) -> Result<Factors, SiteError> {
        let outside = |source| SiteError::Domain { crs: self.crs.clone(), grid, source };
        let locate = |projection: &Object| {
            projection.transform(PJ_DIRECTION_PJ_FWD, (grid.x, grid.y)).map_err(|code| {
                let source = projection.context.conversion(code.get());
                match u32::try_from(code.get()) {
                    Ok(PROJ_ERR_COORD_TRANSFM_INVALID_COORD | PROJ_ERR_COORD_TRANSFM_NO_CONVERGENCE | PROJ_ERR_COORD_TRANSFM_OUTSIDE_PROJECTION_DOMAIN) => outside(Some(source)),
                    _ => self.crs.failed()(source),
                }
            })
        };
        let native = locate(&self.geographic)?;
        let [east, north] = self.wgs84.as_ref().map_or(Ok(native), locate)?;
        let position = Position::from_point(Point::new(east, north)).ok_or_else(|| outside(None))?;
        let [longitude, latitude] = native.map(f64::to_radians);

        let factors = self
            .horizontal
            .run(|horizontal| unsafe { proj_sys::proj_factors(horizontal, PJ_COORD { v: [longitude + self.prime_meridian, latitude, 0.0, 0.0] }) })
            .map_err(|code| outside(Some(self.horizontal.context.conversion(code.get()))))?;
        let sin = latitude.sin();
        let radius = self.semi_minor / (self.eccentricity_squared * sin).mul_add(-sin, 1.0);
        let raised = grid.z.mul_add(self.vertical_unit().get::<meter>(), radius);
        let elevation_scale = radius / raised;
        (elevation_scale.is_finite() && elevation_scale > 0.0).ok_or_else(|| outside(None))?;
        Ok(Factors {
            position,
            meridian_convergence: Angle::new::<radian>(factors.meridian_convergence),
            meridional_scale: Ratio::new::<ratio>(factors.meridional_scale),
            parallel_scale: Ratio::new::<ratio>(factors.parallel_scale),
            areal_scale: Ratio::new::<ratio>(factors.areal_scale),
            elevation_scale: Ratio::new::<ratio>(elevation_scale),
        })
    }
}

#[derive(Debug)]
pub struct Transformation {
    project: Object,
    operation: Operation,
}

impl Transformation {
    pub fn new(from: Crs, to: Crs, context: Context<'_>) -> Result<Self, SiteError> {
        let native = NativeContext::new(context.search_path, || Operation::Transformation([from.clone(), to.clone()]))?;
        let project = native.create(&from).and_then(|source| source.between(&native.create(&to)?, context.area));
        let operation = Operation::Transformation([from, to]);
        Ok(Self { project: project.map_err(|source| SiteError::Create { operation: operation.clone(), source })?, operation })
    }

    pub fn apply<G>(&self, mut geometry: G) -> Result<G, SiteError>
    where G: MapCoordsInPlace<f64> {
        geometry.try_map_coords_in_place(|coordinate| self.coordinate(coordinate))?;
        Ok(geometry)
    }

    pub fn coordinate(&self, Coord { x, y }: Coord<f64>) -> Result<Coord<f64>, SiteError> {
        self.project.transform(PJ_DIRECTION_PJ_FWD, (x, y)).map(|[x, y]| Coord { x, y }).map_err(|code| self.failed(self.project.context.conversion(code.get())))
    }

    pub fn bounds<I>(&self, region: I, densify_points: i32) -> Result<Vec<Rect<f64>>, SiteError>
    where I: IntoIterator<Item: Borrow<Rect<f64>>> {
        region.into_iter().map(|rect| self.project.bounds(*rect.borrow(), densify_points).map(rects)).process_results(|parts| parts.flatten().collect()).map_err(|source| self.failed(source))
    }

    fn failed(&self, source: ProjError) -> SiteError { SiteError::Proj { operation: self.operation.clone(), source } }
}

// --- [NATIVE_RESOURCES]

#[derive(Debug)]
struct Object {
    handle: NonNull<PJ>,
    context: Rc<NativeContext>,
}

#[expect(unsafe_code, reason = "PROJ owns the opaque objects, and their reference-counted context outlives them")]
impl Object {
    fn derive(&self, create: unsafe extern "C" fn(*mut PJ_CONTEXT, *const PJ) -> *mut PJ) -> Result<Self, ProjCreateError> { self.with(|ctx, object| unsafe { create(ctx, object) }) }

    fn with(&self, create: impl FnOnce(*mut PJ_CONTEXT, *const PJ) -> *mut PJ) -> Result<Self, ProjCreateError> { self.context.own(create(self.context.handle.as_ptr(), self.handle.as_ptr())) }

    fn rebase(&self, visual: &Self) -> Result<Self, ProjCreateError> {
        let hub = self.derive(proj_sys::proj_get_target_crs)?;
        let shift = self.derive(proj_sys::proj_crs_get_coordoperation)?;
        visual.with(|ctx, base| unsafe { proj_sys::proj_crs_create_bound_crs(ctx, base, hub.handle.as_ptr(), shift.handle.as_ptr()) })
    }

    fn grid_units(&self, height_crs: Option<&Self>) -> Result<[Length; 3], ProjCreateError> {
        let axes = self.derive(proj_sys::proj_crs_get_coordinate_system)?;
        let easting = axes.rate(0)?;
        let northing = axes.rate(1)?;
        let vertical = match height_crs {
            Some(component) => component.derive(proj_sys::proj_crs_get_coordinate_system)?.rate(0)?,
            None if unsafe { proj_sys::proj_cs_get_axis_count(self.context.handle.as_ptr(), axes.handle.as_ptr()) } >= 3 => axes.rate(2)?,
            None => easting,
        };
        Ok([easting, northing, vertical].map(Length::new::<meter>))
    }

    fn prime_meridian(&self) -> Result<f64, ProjCreateError> {
        let meridian = self.derive(proj_sys::proj_get_prime_meridian)?;
        let (mut longitude, mut radians) = (0.0, 0.0);
        let result = unsafe { proj_sys::proj_prime_meridian_get_parameters(self.context.handle.as_ptr(), meridian.handle.as_ptr(), &raw mut longitude, &raw mut radians, ptr::null_mut()) };
        (result != 0).then_some(longitude * radians).ok_or_else(|| self.context.refused())
    }

    fn ellipsoid(&self) -> Result<(f64, f64), ProjCreateError> {
        let ellipsoid = self.derive(proj_sys::proj_get_ellipsoid)?;
        let (mut major, mut minor) = (0.0, 0.0);
        let read = unsafe { proj_sys::proj_ellipsoid_get_parameters(self.context.handle.as_ptr(), ellipsoid.handle.as_ptr(), &raw mut major, &raw mut minor, ptr::null_mut(), ptr::null_mut()) };
        (read != 0).then_some(()).ok_or_else(|| self.context.refused())?;
        let flattening = 1.0 - minor / major;
        Ok((minor, flattening * (2.0 - flattening)))
    }

    fn rate(&self, axis: i32) -> Result<f64, ProjCreateError> {
        let (mut rate, mut direction) = (0.0, ptr::null());
        let read = unsafe {
            proj_sys::proj_cs_get_axis_info(
                self.context.handle.as_ptr(),
                self.handle.as_ptr(),
                axis,
                ptr::null_mut(),
                ptr::null_mut(),
                &raw mut direction,
                &raw mut rate,
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut(),
            )
        };
        (read != 0)
            .then(|| match unsafe { CStr::from_ptr(direction) } {
                direction if direction == c"down" => -rate,
                _ => rate,
            })
            .ok_or_else(|| self.context.refused())
    }

    fn between(&self, target: &Self, interest: Option<Area>) -> Result<Self, ProjCreateError> {
        let area = interest
            .map(|Area { west, south, east, north }| unsafe {
                let area = NonNull::new(proj_sys::proj_area_create()).ok_or_else(|| self.context.refused())?;
                proj_sys::proj_area_set_bbox(area.as_ptr(), west, south, east, north);
                Ok::<_, ProjCreateError>(DropGuard::new(area, |area| proj_sys::proj_area_destroy(area.as_ptr())))
            })
            .transpose()?;
        self.with(|ctx, from| unsafe { proj_sys::proj_create_crs_to_crs_from_pj(ctx, from, target.handle.as_ptr(), area.as_ref().map_or(ptr::null_mut(), |area| area.as_ptr()), ptr::null()) })?
            .derive(proj_sys::proj_normalize_for_visualization)
    }

    fn run<T>(&self, transform: impl FnOnce(*mut PJ) -> T) -> Result<T, NonZero<i32>> {
        let handle = self.handle.as_ptr();
        unsafe { proj_sys::proj_errno_reset(handle) };
        let result = transform(handle);
        NonZero::new(unsafe { proj_sys::proj_errno(handle) }).map_or(Ok(result), Err)
    }

    fn transform(&self, direction: PJ_DIRECTION, (x, y): (f64, f64)) -> Result<[f64; 2], NonZero<i32>> {
        self.run(|handle| unsafe {
            let [x, y, ..] = proj_sys::proj_trans(handle, direction, PJ_COORD { v: [x, y, 0.0, f64::INFINITY] }).v;
            [x, y]
        })
    }

    fn bounds(&self, region: Rect<f64>, densify: i32) -> Result<[f64; 4], ProjError> {
        let ([mut west, mut south, mut east, mut north], min, max) = ([0.0; 4], region.min(), region.max());
        let handle = self.handle.as_ptr();
        let success = unsafe {
            proj_sys::proj_errno_reset(handle);
            proj_sys::proj_trans_bounds(self.context.handle.as_ptr(), handle, PJ_DIRECTION_PJ_FWD, min.x, min.y, max.x, max.y, &raw mut west, &raw mut south, &raw mut east, &raw mut north, densify)
        };
        let bounds = [west, south, east, north];
        (success != 0 && bounds.into_iter().all(f64::is_finite)).then_some(bounds).ok_or_else(|| self.context.conversion(unsafe { proj_sys::proj_errno(handle) }))
    }
}

impl Drop for Object {
    #[expect(unsafe_code, reason = "the native object must be destroyed before its context")]
    fn drop(&mut self) { unsafe { proj_sys::proj_destroy(self.handle.as_ptr()) }; }
}

#[derive(Debug)]
struct NativeContext {
    handle: NonNull<PJ_CONTEXT>,
    resources: Option<ResourceSearch>,
}

#[expect(unsafe_code, reason = "the context owns the native handle and keeps its resource callback data alive")]
impl NativeContext {
    fn new(search: Option<&Path>, operation: impl FnOnce() -> Operation) -> Result<Rc<Self>, SiteError> {
        let resources = search.map(ResourceSearch::new).transpose()?;
        let handle = NonNull::new(unsafe { proj_sys::proj_context_create() })
            .ok_or_else(|| SiteError::Create { operation: operation(), source: ProjCreateError::ProjError(format!("PROJ error number {PROJ_ERR_OTHER}")) })?;
        let context = Rc::new(Self { handle, resources });
        context.resources.iter().for_each(|finder| unsafe {
            proj_sys::proj_context_set_file_finder(handle.as_ptr(), Some(ResourceSearch::find), ptr::from_ref(finder).cast_mut().cast());
        });
        Ok(context)
    }

    fn create(self: &Rc<Self>, crs: &Crs) -> Result<Object, ProjCreateError> {
        let definition = CString::new(crs.as_ref()).map_err(ProjCreateError::ArgumentNulError)?;
        self.own(unsafe { proj_sys::proj_create(self.handle.as_ptr(), definition.as_ptr()) })
    }

    fn own(self: &Rc<Self>, pointer: *mut PJ) -> Result<Object, ProjCreateError> { NonNull::new(pointer).map(|handle| Object { handle, context: self.clone() }).ok_or_else(|| self.refused()) }

    fn refused(&self) -> ProjCreateError { ProjCreateError::ProjError(self.message(unsafe { proj_sys::proj_context_errno(self.handle.as_ptr()) })) }

    fn conversion(&self, errno: i32) -> ProjError { ProjError::Conversion(self.message(errno)) }

    fn message(&self, errno: i32) -> String {
        let fallback = || format!("PROJ error number {}", NonZero::new(errno).map_or_else(|| PROJ_ERR_OTHER.to_string(), |code| code.to_string()));
        NonNull::new(unsafe { proj_sys::proj_context_errno_string(self.handle.as_ptr(), errno) }.cast_mut())
            .map_or_else(fallback, |message| unsafe { CStr::from_ptr(message.as_ptr()) }.to_string_lossy().into_owned())
    }
}

impl Drop for NativeContext {
    #[expect(unsafe_code, reason = "the native context is destroyed before the file finder data is released")]
    fn drop(&mut self) { unsafe { proj_sys::proj_context_destroy(self.handle.as_ptr()) }; }
}

#[derive(Debug)]
struct ResourceSearch {
    directory: PathBuf,
    resolved: RefCell<Vec<u8>>,
}

impl ResourceSearch {
    fn new(path: &Path) -> Result<Self, SiteError> {
        let failed = |source| SiteError::Proj { operation: Operation::Search(path.to_path_buf()), source };
        CString::new(path.as_os_str().to_str().ok_or_else(|| failed(ProjError::Path))?).map_err(|source| failed(ProjError::Creation(source)))?;
        Ok(Self { directory: path.to_path_buf(), resolved: RefCell::default() })
    }

    #[expect(unsafe_code, reason = "PROJ reads the callback's returned path while its owning context is alive")]
    unsafe extern "C" fn find(_: *mut PJ_CONTEXT, name: *const c_char, resources: *mut c_void) -> *const c_char {
        let resources = unsafe { &*resources.cast::<Self>() };
        match unsafe { CStr::from_ptr(name) }.to_str() {
            Ok(name) => {
                let path = resources.directory.join(name);
                match fs_err::metadata(&path) {
                    Ok(metadata) if !metadata.is_file() => ptr::null(),
                    Err(error) if matches!(error.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) => ptr::null(),
                    _ => {
                        let mut resolved = resources.resolved.borrow_mut();
                        resolved.clear();
                        resolved.extend_from_slice(path.as_os_str().as_encoded_bytes());
                        resolved.push(0);
                        resolved.as_ptr().cast()
                    }
                }
            }
            Err(Utf8Error { .. }) => ptr::null(),
        }
    }
}
