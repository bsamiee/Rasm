use core::iter;
use core::num::ParseIntError;
use core::str::Utf8Error;
use std::borrow::Cow;

use geo_types::Coord;
use hayro_syntax::object::dict::keys::{ADBE, BASE_VERSION, BBOX, BOUNDS, EXTENSION_LEVEL, EXTENSIONS, FORM, IMAGE, MEASURE, NAME, SUBTYPE, TYPE, VERSION, VP};
use kurbo::{Affine, BezPath, ParamCurveNearest, PathSeg, Point, Rect, Shape, Vec2};
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, dictionary, text_string};
use nalgebra::{Matrix2, MatrixXx2};
use pdf_oxide::measure::{CoordinateSystem, GeospatialMeasure};
use pdf_oxide::object::ObjectRef;
use rasm_site::SiteError;
use rasm_site::crs::{Crs, Encoding};
use typed_floats::tf64::PositiveFinite;

use self::coordinates::{GEOGRAPHIC, Grid, PROJECTED};
use crate::document::frame;
use crate::extraction::resources::ImagePlacement;
use crate::measurement::append_viewports;
use crate::objects::{PDF_2_0, entry, nested, page_id, place, resolved, version};
use crate::{Document, PdfError};

// --- [MODULES] -------------------------------------------------------------------------

mod coordinates;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum RegistrationError {
    #[error(transparent)]
    Pdf(#[from] PdfError),
    #[error(transparent)]
    Object(#[from] lopdf::Error),
    #[error(transparent)]
    Crs(#[from] SiteError),
    #[error(transparent)]
    Encoding(#[from] serde_json::Error),
    #[error(transparent)]
    Definition(#[from] serde_path_to_error::Error<serde_json::Error>),
    #[error(transparent)]
    Text(#[from] Utf8Error),
    #[error(transparent)]
    Epsg(#[from] ParseIntError),
    #[error("missing geospatial coordinate system")]
    MissingCrs,
    #[error("unsupported or mismatched two-dimensional coordinate system {0}")]
    CrsKind(Crs),
    #[error("the coordinate system lacks a two-dimensional geographic base")]
    GeographicBase,
    #[error("the viewport or its neatline has invalid bounds")]
    Bounds,
    #[error("the controls must contain matching, finite, non-collinear coordinate pairs")]
    Controls,
    #[error("longitude coverage exceeds half a turn and requires a continuous coordinate system")]
    Longitude,
    #[error("invalid latitude {0} in geospatial controls")]
    Latitude(f64),
    #[error("the projected coordinate system matrix must define an invertible two-dimensional transformation")]
    Matrix,
    #[error("the legacy geospatial dictionary declares a PDF 2.0 projected matrix")]
    LegacyMatrix,
    #[error("control residual {observed} exceeds the tolerance of {tolerance}")]
    Residual { observed: f64, tolerance: PositiveFinite },
}

#[derive(Debug, Clone)]
pub struct Georeference {
    pub mut(self) name: Option<String>,
    pub mut(self) measure: GeospatialMeasure,
    pub mut(self) neatline: BezPath,
    pub mut(self) unit_to_display: Affine,
    clip: Rect,
    iso: bool,
    projected_matrix: Option<Affine>,
}

impl Georeference {
    fn read(
        source: &lopdf::Document,
        owner: &Dictionary,
        clip: Rect,
        iso: bool,
        placement: impl FnOnce() -> Result<(Option<String>, Affine), RegistrationError>,
    ) -> Result<Option<Self>, RegistrationError> {
        match nested(source, owner, &[MEASURE])? {
            Some(fields) if entry(source, fields, SUBTYPE)?.map(Object::as_name).transpose()? == Some(b"GEO") => {
                let (name, transform) = placement()?;
                let unit_to_display = invertible(transform).ok_or(RegistrationError::Bounds)?;
                let mut measure = GeospatialMeasure::default();
                measure.gcs = system(source, fields, b"GCS")?;
                measure.dcs = system(source, fields, b"DCS")?;
                measure.display_units =
                    array(source, fields, b"PDU")?.iter().map(|value| Ok::<_, RegistrationError>(str::from_utf8(resolved(source, value)?.as_name()?)?.to_owned())).collect::<Result<_, _>>()?;
                [measure.local_points, measure.geo_points] = controls(source, fields)?;
                measure.bounds = match entry(source, fields, BOUNDS)? {
                    Some(boundary) => values(source, boundary.as_array()?)?,
                    None => vec![0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 0.0],
                };
                let neatline = unit_to_display * polygon(pairs(&measure.bounds).ok_or(RegistrationError::Bounds)?)?;
                let projected_matrix = match measure.gcs.as_ref() {
                    Some(system)
                        if iso
                            && system.kind == PROJECTED
                            && let Some(matrix) = entry(source, fields, b"PCSM")? =>
                    {
                        let [xx, xy, _, yx, yy, _, _, _, _, tx, ty, _] = numbers(source, matrix, || RegistrationError::Matrix)?;
                        Some(invertible(Affine::new([xx, xy, yx, yy, tx, ty])).ok_or(RegistrationError::Matrix)?)
                    }
                    _ => None,
                };
                Ok(Some(Self { name, measure, neatline, unit_to_display, clip, iso, projected_matrix }))
            }
            _ => Ok(None),
        }
    }

    pub fn display_crs(&self) -> Result<Option<Crs>, RegistrationError> { self.measure.dcs.as_ref().map(crs).transpose() }

    pub fn affine(&self, tolerance: PositiveFinite) -> Result<Map<'_>, RegistrationError> {
        let (crs, coordinates) = Grid::declared(self.measure.gcs.as_ref(), self.iso)?;
        let (unit_to_crs, max_control_error) = match self.projected_matrix {
            Some(matrix) => (matrix, None),
            None => {
                let controls = coordinates.decode(&crs, &self.measure.local_points, &self.measure.geo_points)?.collect::<Result<Vec<_>, _>>()?;
                coordinates.longitude_extent(controls.iter().map(|(_, point)| point.x))?;
                let transform = fit(&controls.iter().copied())?;
                let observed = controls
                    .iter()
                    .map(|&(local, projected)| (transform * local).distance(projected))
                    .try_fold(0.0_f64, |max, next| next.is_finite().then(|| max.max(next)))
                    .ok_or(RegistrationError::Controls)?;
                (observed <= tolerance.get()).ok_or(RegistrationError::Residual { observed, tolerance })?;
                (transform, Some(observed))
            }
        };
        let display_to_crs = invertible(unit_to_crs * self.unit_to_display.inverse()).ok_or(RegistrationError::Controls)?;
        let crs = match coordinates {
            Grid::Geographic(Some(degrees)) => degrees,
            Grid::Geographic(None) | Grid::Legacy(_) | Grid::Projected => crs,
        };
        Ok(Map { crs, display_to_crs, max_control_error, reference: self })
    }

    fn includes(&self, point: Point) -> bool {
        let scale = point.x.abs().max(point.y.abs()).max(1.0);
        let nearest = |segment| matches!(segment, PathSeg::Line(line) if ParamCurveNearest::nearest(&line, point, 0.0).distance_sq <= (scale * f64::EPSILON).powi(2));
        includes(self.clip, point) && (Shape::contains(&self.neatline, point) || self.neatline.segments().any(nearest))
    }
}

#[derive(Debug, Clone)]
pub struct Map<'reference> {
    pub mut(self) crs: Crs,
    pub mut(self) display_to_crs: Affine,
    pub mut(self) max_control_error: Option<f64>,
    reference: &'reference Georeference,
}

impl Map<'_> {
    #[must_use]
    pub fn coordinate(&self, point: Point) -> Option<Coord<f64>> {
        self.reference.includes(point).then(|| self.display_to_crs * point).filter(|position| position.is_finite()).map(|Point { x, y }| Coord { x, y })
    }

    #[must_use]
    pub fn page_point(&self, Coord { x, y }: Coord<f64>) -> Option<Point> {
        let point = self.display_to_crs.with_translation(Vec2::ZERO).inverse() * (Point::new(x, y) - self.display_to_crs.translation());
        self.reference.includes(point).then_some(point)
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Calibration<'source> {
    pub area: Rect,
    pub crs: &'source Crs,
    pub controls: &'source [(Point, Coord<f64>)],
    pub neatline: &'source [Point] = &[],
    pub name: Option<&'source str> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

pub fn viewports(document: &Document, page: usize) -> Result<Vec<Result<Georeference, RegistrationError>>, RegistrationError> {
    let sheet = document.page(page)?;
    let source = document.structure()?;
    let (to_display, size) = frame(sheet);
    let iso = version(source)? >= PDF_2_0;
    let read = |value| {
        let viewport = resolved(source, value)?.as_dict()?;
        Georeference::read(source, viewport, size.to_rect(), iso, || {
            let name = entry(source, viewport, NAME)?.map(decode_text_string).transpose()?;
            Ok((name, to_display * Affine::map_unit_square(bounds(source, viewport)?)))
        })
    };
    Ok(array(source, source.get_dictionary(page_id(sheet)?)?, VP)?.iter().map(read).filter_map(Result::transpose).collect())
}

pub fn xobject(document: &Document, page: usize, object: ObjectRef, object_to_page: Affine) -> Result<Option<Georeference>, RegistrationError> {
    let (to_display, size) = frame(document.page(page)?);
    read_object(document, (object.id, object.r#gen), to_display * object_to_page, size.to_rect())
}

pub fn image(document: &Document, placement: &ImagePlacement<'_>) -> Result<Option<Georeference>, RegistrationError> {
    match &placement.source {
        Some(stream) => {
            let id = stream.obj_id();
            let [width, height] = placement.pixels.map(f64::from);
            let to_pixels = Affine::new([width, 0.0, 0.0, -height, 0.0, height]);
            read_object(document, (id.obj_number, u16::try_from(id.gen_number).map_err(lopdf::Error::from)?), placement.transform * to_pixels, placement.clip_bounds)
        }
        None => Ok(None),
    }
}

fn read_object(document: &Document, id: ObjectId, to_display: Affine, clip: Rect) -> Result<Option<Georeference>, RegistrationError> {
    let source = document.structure()?;
    match source.get_object(id)? {
        Object::Stream(stream) => match entry(source, &stream.dict, SUBTYPE)?.map(Object::as_name).transpose()? {
            Some(IMAGE) => Georeference::read(source, &stream.dict, clip, version(source)? >= PDF_2_0, || Ok((None, to_display))),
            Some(FORM) => Georeference::read(source, &stream.dict, clip, version(source)? >= PDF_2_0, || Ok((None, to_display * Affine::map_unit_square(bounds(source, &stream.dict)?.abs())))),
            _ => Ok(None),
        },
        _ => Ok(None),
    }
}

fn array<'source>(source: &'source lopdf::Document, fields: &'source Dictionary, key: &[u8]) -> Result<&'source [Object], lopdf::Error> {
    Ok(entry(source, fields, key)?.map(Object::as_array).transpose()?.map_or(&[], Vec::as_slice))
}

fn bounds(source: &lopdf::Document, owner: &Dictionary) -> Result<Rect, RegistrationError> {
    let bbox = entry(source, owner, BBOX)?.ok_or(RegistrationError::Bounds)?;
    let [left, bottom, right, top] = numbers(source, bbox, || RegistrationError::Bounds)?;
    Ok(Rect::new(left, bottom, right, top))
}

fn numbers<const N: usize>(source: &lopdf::Document, data: &Object, error: fn() -> RegistrationError) -> Result<[f64; N], RegistrationError> {
    let values = data.as_array()?.as_array::<N>().ok_or_else(error)?.each_ref().try_map(|value| resolved(source, value)?.as_float_f64())?;
    values.into_iter().all(f64::is_finite).then_some(values).ok_or_else(error)
}

fn values(source: &lopdf::Document, data: &[Object]) -> Result<Vec<f64>, lopdf::Error> { data.iter().map(|value| resolved(source, value)?.as_float_f64()).collect() }

fn controls(source: &lopdf::Document, fields: &Dictionary) -> Result<[Vec<f64>; 2], lopdf::Error> { [b"LPTS", b"GPTS"].try_map(|key| values(source, array(source, fields, key)?)) }

fn system(source: &lopdf::Document, fields: &Dictionary, key: &[u8]) -> Result<Option<CoordinateSystem>, RegistrationError> {
    nested(source, fields, &[key])?
        .map(|definition| {
            let mut system = CoordinateSystem::default();
            system.kind = str::from_utf8(entry(source, definition, TYPE)?.ok_or(RegistrationError::MissingCrs)?.as_name()?)?.to_owned();
            system.epsg = entry(source, definition, b"EPSG")?.map(Object::as_i64).transpose()?;
            system.wkt = entry(source, definition, b"WKT")?
                .map(|value| match value.as_str()? {
                    [0xFE, 0xFF, ..] => Ok::<_, RegistrationError>(decode_text_string(value)?),
                    utf8 => Ok(str::from_utf8(utf8)?.trim_start_matches('\u{feff}').to_owned()),
                })
                .transpose()?;
            Ok(system)
        })
        .transpose()
}

fn crs(system: &CoordinateSystem) -> Result<Crs, RegistrationError> {
    let declared =
        system.wkt.as_deref().map(str::trim).filter(|wkt| !wkt.is_empty()).map(str::to_owned).or_else(|| system.epsg.map(|code| format!("EPSG:{code}"))).ok_or(RegistrationError::MissingCrs)?;
    Ok(Crs::try_from(Cow::Owned(declared))?)
}

// --- [WRITING]

pub fn register<'source>(document: &Document, calibrations: impl IntoIterator<Item = (usize, Calibration<'source>)>) -> Result<Document, RegistrationError> {
    let iso = version(document.structure()?)? >= PDF_2_0;
    let additions = calibrations
        .into_iter()
        .map(|(index, calibration)| {
            let page = document.page(index)?;
            let (to_display, _) = frame(page);
            let area = crate::placement::area(calibration.area)?;
            let bounds = crate::placement::area(to_display.inverse().transform_rect_bbox(area))?;
            let to_unit = (to_display * Affine::map_unit_square(bounds)).inverse();
            Ok::<_, RegistrationError>((page_id(page)?, viewport(calibration, bounds, to_unit, iso)?))
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(append_viewports(document, additions, |prior| (!iso).then(|| adobe_extension(prior)).transpose())?)
}

fn viewport(Calibration { area, crs, controls, neatline, name }: Calibration<'_>, bounds: Rect, to_unit: Affine, iso: bool) -> Result<Dictionary, RegistrationError> {
    let coordinates = Grid::new(crs, iso)?;
    let normalized = |point| {
        includes(area, point).then(|| {
            let point = to_unit * point;
            Point::new(point.x.clamp(0.0, 1.0), point.y.clamp(0.0, 1.0))
        })
    };
    let pairs = coordinates.encode(crs, controls, normalized)?;
    coordinates.longitude_extent(pairs.iter().map(|(_, point)| point.y))?;
    fit(&iter::zip(&pairs, controls).map(|(&(local, _), &(_, Coord { x, y }))| (local, Point::new(x, y))))?;
    let mut system = dictionary! {
        TYPE => coordinates.name(),
        b"WKT" => Object::string_literal(crs.encode(Encoding::Wkt(None))?),
    };
    place(&mut system, b"EPSG", crs.as_ref().strip_prefix("EPSG:").map(str::parse::<u32>).transpose()?.map(Object::from));
    let mut measure = dictionary! {
        SUBTYPE => "GEO",
        b"GCS" => system,
        b"GPTS" => points(pairs.iter().map(|(_, point)| *point)),
        b"LPTS" => points(pairs.iter().map(|(point, _)| *point)),
    };
    (!neatline.is_empty())
        .then(|| {
            let boundary = neatline.iter().map(|&point| normalized(point).ok_or(RegistrationError::Bounds)).collect::<Result<Vec<_>, _>>()?;
            polygon(boundary.iter().copied())?;
            measure.set(BOUNDS, points(boundary.into_iter()));
            Ok::<_, RegistrationError>(())
        })
        .transpose()?;
    let mut viewport = dictionary! {
        BBOX => [bounds.x0, bounds.y0, bounds.x1, bounds.y1].map(Object::from).to_vec(),
        MEASURE => measure,
    };
    place(&mut viewport, NAME, name.map(text_string));
    Ok(viewport)
}

fn adobe_extension(structure: &lopdf::Document) -> Result<Dictionary, PdfError> {
    let mut catalog = structure.catalog()?.clone();
    let mut extensions = nested(structure, &catalog, &[EXTENSIONS])?.cloned().unwrap_or_default();
    let mut adobe = nested(structure, &extensions, &[ADBE])?.cloned().unwrap_or_default();
    let level = entry(structure, &adobe, EXTENSION_LEVEL)?.map(Object::as_i64).transpose()?;
    level.is_none_or(|current| current < 3).then(|| {
        adobe.set(BASE_VERSION, "1.7");
        adobe.set(EXTENSION_LEVEL, 3);
        extensions.set(ADBE, adobe);
        catalog.set(EXTENSIONS, extensions);
    });
    (version(structure)? < "1.7").then(|| catalog.set(VERSION, "1.7"));
    Ok(catalog)
}

pub(super) fn promote(measure: &Dictionary, source: &lopdf::Document) -> Result<Option<Dictionary>, RegistrationError> {
    match system(source, measure, b"GCS")? {
        Some(gcs) if gcs.kind == GEOGRAPHIC => Ok(None),
        gcs => {
            entry(source, measure, b"PCSM")?.is_none().ok_or(RegistrationError::LegacyMatrix)?;
            let (crs, coordinates) = Grid::declared(gcs.as_ref(), false)?;
            let [local, geographic] = controls(source, measure)?;
            let projected = coordinates.decode(&crs, &local, &geographic)?;
            let mut updated = measure.clone();
            updated.set(b"GPTS", itertools::process_results(projected, |pairs| points(pairs.map(|(_, target)| target)))?);
            Ok(Some(updated))
        }
    }
}

// --- [GEOMETRY]

fn invertible(affine: Affine) -> Option<Affine> { (affine.is_finite() && affine.determinant().is_normal() && affine.inverse().is_finite()).then_some(affine) }

fn includes(bounds: Rect, point: Point) -> bool { bounds.contains_rect(Rect::from_points(point, point)) }

fn unit_point(point: Point) -> bool { includes(Rect::new(0.0, 0.0, 1.0, 1.0), point) }

fn polygon(boundary: impl Iterator<Item = Point>) -> Result<BezPath, RegistrationError> {
    let mut boundary = boundary.map(|point| unit_point(point).then_some(point).ok_or(RegistrationError::Bounds));
    let start = boundary.next().transpose()?.ok_or(RegistrationError::Bounds)?;
    let mut path = BezPath::new();
    path.move_to(start);
    boundary.try_for_each(|point| point.map(|point| path.line_to(point)))?;
    path.close_path();
    Shape::area(&path).is_normal().then_some(path).ok_or(RegistrationError::Bounds)
}

fn points(points: impl Iterator<Item = Point>) -> Vec<Object> { points.flat_map(|point| [point.x, point.y].map(Object::from)).collect() }

fn pairs(values: &[f64]) -> Option<impl ExactSizeIterator<Item = Point>> {
    let (pairs, trailing) = values.as_chunks::<2>();
    trailing.is_empty().then(|| pairs.iter().map(|&[x, y]| Point::new(x, y)))
}

fn fit(points: &(impl ExactSizeIterator<Item = (Point, Point)> + Clone)) -> Result<Affine, RegistrationError> {
    (points.len() >= 3).ok_or(RegistrationError::Controls)?;
    let count = points.len() as f64;
    let first = points.clone().next().ok_or(RegistrationError::Controls)?;
    let center = |axis: fn((Point, Point)) -> Point| {
        let origin = axis(first);
        let offsets = points.clone().map(|pair| axis(pair) - origin);
        let mean = offsets.clone().map(|offset| offset / count).sum::<Vec2>();
        let matrix = MatrixXx2::from_row_iterator(
            points.len(),
            offsets.flat_map(|offset| {
                let Vec2 { x, y } = offset - mean;
                [x, y]
            }),
        );
        (origin.to_vec2() + mean, matrix)
    };
    let (source_center, source) = center(|pair| pair.0);
    let (target_center, mut target) = center(|pair| pair.1);
    let qr = source.qr();
    qr.q_tr_mul(&mut target);
    let upper = qr.unpack_r().fixed_view::<2, 2>(0, 0).into_owned();
    let full_rank = |matrix: &Matrix2<f64>| matrix.determinant().abs() > f64::EPSILON * count * matrix.norm_squared();
    let linear = full_rank(&upper).then(|| upper.solve_upper_triangular(&target.fixed_rows::<2>(0))).flatten().filter(full_rank).ok_or(RegistrationError::Controls)?;
    let [[xx, yx], [xy, yy]]: [[f64; 2]; 2] = linear.into();
    invertible(Affine::new([xx, xy, yx, yy, 0.0, 0.0]).pre_translate(-source_center).then_translate(target_center)).ok_or(RegistrationError::Controls)
}
