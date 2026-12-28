use std::borrow::Cow;
use std::collections::HashMap;

use geo_types::Coord;
use hayro_syntax::PdfVersion;
use hayro_syntax::object::dict::keys::{ADBE, BASE_VERSION, BBOX, BOUNDS, EXTENSION_LEVEL, EXTENSIONS, MEASURE, NAME, SUBTYPE, TYPE, VERSION};
use kurbo::{Affine, BezPath, ParamCurveNearest, PathSeg, Point, Rect, Shape, Vec2};
use lopdf::{Dictionary, Object, dictionary, text_string};
use nalgebra::{MatrixXx2, MatrixXx3, linalg::SVD};
use pdf_oxide::PdfDocument;
use pdf_oxide::measure::{CoordinateSystem, GeospatialMeasure, Measure};
use pdf_oxide::object::{self, ObjectRef};
use rasm_site::SiteError;
use rasm_site::crs::{Context, Crs, Encoding, Transformation};
use serde_json::Value;
use typed_floats::tf64::PositiveFinite;
use uom::si::angle::degree;
use uom::si::f64::Angle;

use crate::document::frame;
use crate::extraction::resources::ImagePlacement;
use crate::measurement::append_viewports;
use crate::objects::{entry, nested, page_id, version};
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum GeospatialError {
    #[error(transparent)]
    Pdf(#[from] PdfError),
    #[error(transparent)]
    Object(#[from] lopdf::Error),
    #[error(transparent)]
    Native(#[from] pdf_oxide::Error),
    #[error(transparent)]
    Crs(#[from] SiteError),
    #[error(transparent)]
    Encoding(#[from] serde_json::Error),
    #[error("missing geospatial coordinate system")]
    MissingCrs,
    #[error("unsupported two-dimensional coordinate system {0}")]
    CrsKind(String),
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
    projected_matrix: Result<Option<Affine>, ()>,
}

#[derive(Debug, Clone)]
pub struct Map<'reference> {
    pub mut(self) crs: Crs,
    pub mut(self) display_to_crs: Affine,
    pub mut(self) max_control_error: Option<f64>,
    reference: &'reference Georeference,
}

#[derive(Debug, Clone, Copy)]
pub struct Calibration<'source> {
    pub area: Rect,
    pub crs: &'source Crs,
    pub controls: &'source [(Point, Coord<f64>)],
    pub neatline: &'source [Point] = &[],
    pub name: Option<&'source str> = None,
}

// --- [READING] -------------------------------------------------------------------------

pub fn viewports(document: &Document, page: usize) -> Result<Vec<Result<Georeference, GeospatialError>>, GeospatialError> {
    let engine = document.engine()?;
    let sheet = document.page(page)?;
    let (to_display, size) = frame(sheet);
    let raw = engine.get_page(page)?;
    let resolve = |node: &object::Object| engine.resolve_object(node).unwrap_or(object::Object::Null);
    let viewports = raw.as_dict().and_then(|page| page.get("VP")).map(resolve);
    let matrices = viewports.as_ref().and_then(object::Object::as_array).into_iter().flatten().filter_map(|viewport| {
        let object::Object::Dictionary(dictionary) = resolve(viewport) else { return None };
        let bounds = resolve(dictionary.get("BBox")?);
        let bounds = bounds.as_array()?;
        (bounds.len() == 4 && bounds.iter().all(|n| number(n).is_some())).then(|| matrix(&engine, &dictionary))
    });
    let iso = document.as_ref().version() >= PdfVersion::Pdf20;
    Ok(engine.page_viewports(page)?.into_iter().zip(matrices).filter_map(|(viewport, projected_matrix)| {
        let Measure::Geospatial(measure) = viewport.measure? else { return None };
        let [x0, y0, x1, y1] = viewport.bbox;
        let bounds = Rect::from_points((x0, y0), (x1, y1));
        Some(Georeference::new(viewport.name, measure, to_display * Affine::map_unit_square(bounds), size.to_rect(), iso, projected_matrix))
    }).collect())
}

pub fn xobject(document: &Document, page: usize, object: ObjectRef, object_to_page: Affine) -> Result<Option<Georeference>, GeospatialError> {
    let (to_display, size) = frame(document.page(page)?);
    read_object(document, object, to_display * object_to_page, size.to_rect())
}

pub fn image(document: &Document, placement: &ImagePlacement<'_>) -> Result<Option<Georeference>, GeospatialError> {
    let Some(id) = placement.source.as_ref().map(hayro_syntax::object::Stream::obj_id) else { return Ok(None) };
    let id = ObjectRef::new(id.obj_number, u16::try_from(id.gen_number).map_err(lopdf::Error::from)?);
    let [width, height] = placement.pixels.map(f64::from);
    let to_pixels = Affine::new([width, 0.0, 0.0, -height, 0.0, height]);
    read_object(document, id, placement.transform * to_pixels, placement.clip_bounds)
}

fn read_object(document: &Document, id: ObjectRef, to_display: Affine, clip: Rect) -> Result<Option<Georeference>, GeospatialError> {
    let engine = document.engine()?;
    let Some(Measure::Geospatial(measure)) = engine.measure_of(id)? else { return Ok(None) };
    let object::Object::Stream { dict, .. } = engine.load_object(id)? else { return Ok(None) };
    let resolve = |key| dict.get(key).map(|value| engine.resolve_object(value)).transpose();
    let bounds = match resolve("Subtype")?.as_ref().and_then(object::Object::as_name) {
        Some("Image") => Rect::new(0.0, 0.0, 1.0, 1.0),
        Some("Form") => {
            let raw = resolve("BBox")?.ok_or(GeospatialError::Bounds)?;
            let [a, b, c, d] = raw.as_array().and_then(|array| array.as_slice().as_array::<4>()).ok_or(GeospatialError::Bounds)?;
            let [a, b, c, d] = [a, b, c, d].map(|value| engine.resolve_object(value).ok().as_ref().and_then(number).ok_or(GeospatialError::Bounds));
            Rect::from_points((a?, b?), (c?, d?))
        }
        _ => return Ok(None),
    };
    Georeference::new(None, measure, to_display * Affine::map_unit_square(bounds), clip, document.as_ref().version() >= PdfVersion::Pdf20, matrix(&engine, &dict)).map(Some)
}

fn number(value: &object::Object) -> Option<f64> {
    match value {
        object::Object::Integer(value) => Some(*value as f64),
        object::Object::Real(value) => Some(*value),
        _ => None,
    }
}

fn matrix(engine: &PdfDocument, dictionary: &HashMap<String, object::Object>) -> Result<Option<Affine>, ()> {
    let measure = dictionary.get("Measure").and_then(|value| engine.resolve_object(value).ok());
    let Some(raw) = measure.as_ref().and_then(object::Object::as_dict).and_then(|measure| measure.get("PCSM")) else { return Ok(None) };
    match engine.resolve_object(raw).map_err(|_| ())? {
        object::Object::Null => Ok(None),
        object::Object::Array(coefficients) => {
            let coefficients = coefficients.iter().map(|value| engine.resolve_object(value).ok().as_ref().and_then(number)).collect::<Option<Vec<_>>>().ok_or(())?;
            let [xx, xy, _, yx, yy, _, _, _, _, tx, ty, _] = coefficients.as_slice() else { return Err(()) };
            (coefficients.iter().all(|value| value.is_finite())).then(|| valid_affine(Affine::new([*xx, *xy, *yx, *yy, *tx, *ty]))).flatten().map(Some).ok_or(())
        }
        _ => Err(()),
    }
}

impl Georeference {
    fn new(name: Option<String>, measure: GeospatialMeasure, unit_to_display: Affine, clip: Rect, iso: bool, projected_matrix: Result<Option<Affine>, ()>) -> Result<Self, GeospatialError> {
        valid_affine(unit_to_display).ok_or(GeospatialError::Bounds)?;
        let boundary = pairs(&measure.bounds).ok_or(GeospatialError::Bounds)?.map(|[x, y]| Point::new(x, y));
        let neatline = unit_to_display * polygon(boundary)?;
        Ok(Self { name, measure, neatline, unit_to_display, clip, iso, projected_matrix })
    }

    pub fn display_crs(&self) -> Result<Option<Crs>, GeospatialError> { self.measure.dcs.as_ref().map(coordinate_system).transpose() }

    pub fn affine(&self, tolerance: PositiveFinite) -> Result<Map<'_>, GeospatialError> {
        let coordinate_system = self.measure.gcs.as_ref().ok_or(GeospatialError::MissingCrs)?;
        let crs = self::coordinate_system(coordinate_system)?;
        let projected = matches!(coordinate_system.kind.as_str(), "PROJCS");
        let model = description(&crs)?;
        match (coordinate_system.kind.as_str(), projected_kind(&model)?) {
            ("PROJCS", true) | ("GEOGCS", false) => (),
            (kind, _) => return Err(GeospatialError::CrsKind(kind.to_owned())),
        }
        let matrix = (self.iso && projected).then(|| self.projected_matrix.map_err(|()| GeospatialError::Matrix)).transpose()?.flatten();
        let (unit_to_crs, max_control_error) = match matrix {
            Some(matrix) => (matrix, None),
            None => {
                let (unit_to_crs, observed) = self.fit_controls(&crs, &model, projected)?;
                (observed <= tolerance.get()).then_some(()).ok_or(GeospatialError::Residual { observed, tolerance })?;
                (unit_to_crs, Some(observed))
            }
        };
        let crs = match projected {
            true => crs,
            false => geographic_degrees(model)?.unwrap_or(crs),
        };
        let display_to_crs = valid_affine(unit_to_crs * self.unit_to_display.inverse()).ok_or(GeospatialError::Controls)?;
        Ok(Map { crs, display_to_crs, max_control_error, reference: self })
    }

    fn fit_controls(&self, crs: &Crs, model: &Value, projected: bool) -> Result<(Affine, f64), GeospatialError> {
        let transform = (projected && !self.iso).then(|| Transformation::new(geographic_base(&model)?, crs.clone(), Context::default()).map_err(GeospatialError::from)).transpose()?;
        let local = pairs(&self.measure.local_points).ok_or(GeospatialError::Controls)?;
        let geographic = pairs(&self.measure.geo_points).ok_or(GeospatialError::Controls)?;
        (local.len() == geographic.len()).then_some(()).ok_or(GeospatialError::Controls)?;
        let controls = local.zip(geographic).map(|([x, y], [first, second])| {
            let (local, geographic) = (Point::new(x, y), !projected || !self.iso);
            let coordinate = match geographic {
                true => geographic_coordinate(Coord { x: second, y: first })?,
                false => Coord { x: first, y: second },
            };
            let coordinate = transform.as_ref().map_or(Ok(coordinate), |transform| transform.coordinate(coordinate))?;
            unit_point(local).then_some((local, Point::new(coordinate.x, coordinate.y))).ok_or(GeospatialError::Controls)
        }).collect::<Result<Vec<_>, _>>()?;
        longitude_extent(projected, controls.iter().map(|(_, point)| point.x))?;
        fit(&controls)
    }

    fn includes(&self, point: Point) -> bool {
        let scale = point.x.abs().max(point.y.abs()).max(1.0);
        let nearest = |segment| matches!(segment, PathSeg::Line(line) if line.nearest(point, 0.0).distance_sq <= (scale * f64::EPSILON).powi(2));
        includes(self.clip, point) && (self.neatline.contains(point) || self.neatline.segments().any(nearest))
    }
}

impl Map<'_> {
    #[must_use]
    pub fn coordinate(&self, point: Point) -> Option<Coord<f64>> {
        self.reference.includes(point).then(|| {
            let Point { x, y } = self.display_to_crs * point;
            Coord { x, y }
        }).filter(|coordinate| coordinate.x.is_finite() && coordinate.y.is_finite())
    }

    #[must_use]
    pub fn page_point(&self, Coord { x, y }: Coord<f64>) -> Option<Point> {
        let [xx, xy, yx, yy, tx, ty] = self.display_to_crs.as_coeffs();
        let point = Affine::new([xx, xy, yx, yy, 0.0, 0.0]).inverse() * Point::new(x - tx, y - ty);
        self.reference.includes(point).then_some(point)
    }
}

// --- [WRITING] -------------------------------------------------------------------------

pub fn register<'source>(document: &Document, calibrations: impl IntoIterator<Item = (usize, Calibration<'source>)>) -> Result<Document, GeospatialError> {
    let iso = document.as_ref().version() >= PdfVersion::Pdf20;
    let additions = calibrations.into_iter().map(|(index, calibration)| {
        let page = document.page(index)?;
        let (to_display, _) = frame(page);
        let area = crate::placement::area(calibration.area)?;
        let bounds = crate::placement::area(to_display.inverse().transform_rect_bbox(area))?;
        let to_unit = (to_display * Affine::map_unit_square(bounds)).inverse();
        let viewport = viewport(calibration, bounds, to_unit, iso)?;
        Ok::<_, GeospatialError>((page_id(page)?, viewport))
    }).collect::<Result<Vec<_>, _>>()?;
    Ok(append_viewports(document, additions, |prior| match iso {
        true => Ok(None),
        false => adobe_extension(prior).map(Some),
    })?)
}

fn viewport(Calibration { area, crs, controls, neatline, name }: Calibration<'_>, bounds: Rect, to_unit: Affine, iso: bool) -> Result<Dictionary, GeospatialError> {
    let description = description(crs)?;
    let projected = projected_kind(&description)?;
    let wire_crs = match (projected, iso) {
        (true, true) => None,
        (true, false) => Some(geographic_base(&description)?),
        (false, _) => geographic_degrees(description)?,
    };
    let transform = wire_crs.map(|target| Transformation::new(crs.clone(), target, Context::default())).transpose()?;
    let normalized = |point| includes(area, point).then(|| {
        let point = to_unit * point;
        Point::new(point.x.clamp(0.0, 1.0), point.y.clamp(0.0, 1.0))
    });
    let pairs = controls.iter().map(|&(local, coordinate)| {
        let local = normalized(local).ok_or(GeospatialError::Controls)?;
        let wire = transform.as_ref().map_or(Ok(coordinate), |transform| transform.coordinate(coordinate))?;
        let geo = match projected && iso {
            true => Point::new(wire.x, wire.y),
            false => {
                let Coord { x, y } = geographic_coordinate(wire)?;
                Point::new(y, x)
            }
        };
        geo.is_finite().then_some((local, geo)).ok_or(GeospatialError::Controls)
    }).collect::<Result<Vec<_>, _>>()?;
    let _ = fit(&pairs)?;
    let crs_type = match projected { true => b"PROJCS", false => b"GEOGCS" };
    let mut system = dictionary! {
        TYPE => Object::Name(crs_type.to_vec()),
        b"WKT" => Object::string_literal(crs.encode(Encoding::Wkt(None))?),
    };
    crs.as_ref().strip_prefix("EPSG:").and_then(|code| code.parse::<u32>().ok()).into_iter().for_each(|code| system.set(b"EPSG", code));
    let mut measure = dictionary! {
        SUBTYPE => Object::Name(b"GEO".to_vec()),
        b"GCS" => system,
        b"GPTS" => points(pairs.iter().map(|(_, point)| *point)),
        b"LPTS" => points(pairs.iter().map(|(point, _)| *point)),
    };
    match neatline {
        [] => (),
        shape => {
            let boundary = shape.iter().map(|&point| normalized(point).ok_or(GeospatialError::Bounds)).collect::<Result<Vec<_>, _>>()?;
            polygon(boundary.iter().copied())?;
            measure.set(BOUNDS, points(boundary.into_iter()));
        }
    }
    let mut viewport = dictionary! {
        BBOX => [bounds.x0, bounds.y0, bounds.x1, bounds.y1].map(Object::from).to_vec(),
        MEASURE => measure,
    };
    name.into_iter().for_each(|name| viewport.set(NAME, text_string(name)));
    Ok(viewport)
}

fn adobe_extension(structure: &lopdf::Document) -> Result<Dictionary, PdfError> {
    let mut catalog = structure.catalog()?.clone();
    let mut extensions = nested(structure, &catalog, &[EXTENSIONS])?.cloned().unwrap_or_default();
    let previous = nested(structure, &extensions, &[ADBE])?;
    let mut adobe = previous.cloned().unwrap_or_default();
    let level = entry(structure, &adobe, EXTENSION_LEVEL)?.map(Object::as_i64).transpose()?.unwrap_or_default();
    match level {
        3.. => (),
        _ => {
            adobe.set(BASE_VERSION, Object::Name(b"1.7".to_vec()));
            adobe.set(EXTENSION_LEVEL, 3);
            extensions.set(ADBE, adobe);
            catalog.set(EXTENSIONS, extensions);
        }
    }
    (version(structure)? < "1.7").then(|| catalog.set(VERSION, Object::Name(b"1.7".to_vec())));
    Ok(catalog)
}

pub(crate) fn promote(measure: &mut Dictionary, source: &lopdf::Document) -> Result<(), GeospatialError> {
    let subtype = entry(source, measure, SUBTYPE)?.map(Object::as_name).transpose()?;
    let Some(b"GEO") = subtype else { return Ok(()) };
    let gcs = nested(source, measure, &[b"GCS"])?.ok_or(GeospatialError::MissingCrs)?;
    let kind = entry(source, gcs, TYPE)?.map(Object::as_name).transpose()?.unwrap_or_default();
    match kind {
        b"GEOGCS" => Ok(()),
        b"PROJCS" => {
            entry(source, measure, b"PCSM")?.is_none().then_some(()).ok_or(GeospatialError::LegacyMatrix)?;
            let wkt = entry(source, gcs, b"WKT")?.map(Object::as_str).transpose()?.map(String::from_utf8_lossy);
            let epsg = entry(source, gcs, b"EPSG")?.map(Object::as_i64).transpose()?;
            let target = system(wkt.as_deref(), epsg)?;
            let definition = description(&target)?;
            projected_kind(&definition)?.then_some(()).ok_or_else(|| GeospatialError::CrsKind(kind.escape_ascii().to_string()))?;
            let project = Transformation::new(geographic_base(&definition)?, target, Context::default())?;
            let points = |key: &[u8]| entry(source, measure, key)?.ok_or(GeospatialError::Controls)?.as_array().map_err(GeospatialError::from);
            let (encoded, local) = (points(b"GPTS")?, points(b"LPTS")?);
            let (geographic, tail) = encoded.as_chunks::<2>();
            (encoded.len() == local.len() && tail.is_empty() && !geographic.is_empty()).then_some(()).ok_or(GeospatialError::Controls)?;
            let decode = |value: &Object| source.dereference(value).and_then(|(_, value)| value.as_float_f64());
            let projected = geographic.iter().map(|[latitude, longitude]| {
                let position = geographic_coordinate(Coord { x: decode(longitude)?, y: decode(latitude)? })?;
                let Coord { x, y } = project.coordinate(position)?;
                (x.is_finite() && y.is_finite()).then_some([Object::from(x), Object::from(y)]).ok_or(GeospatialError::Controls)
            }).collect::<Result<Vec<_>, _>>()?;
            measure.set(b"GPTS", projected.into_iter().flatten().collect::<Vec<_>>());
            Ok(())
        }
        kind => Err(GeospatialError::CrsKind(kind.escape_ascii().to_string())),
    }
}

// --- [GEOMETRY] ------------------------------------------------------------------------

fn valid_affine(affine: Affine) -> Option<Affine> { (affine.is_finite() && affine.determinant().is_normal() && affine.inverse().is_finite()).then_some(affine) }

fn includes(bounds: Rect, point: Point) -> bool { (bounds.x0..=bounds.x1).contains(&point.x) && (bounds.y0..=bounds.y1).contains(&point.y) }

fn unit_point(point: Point) -> bool { includes(Rect::new(0.0, 0.0, 1.0, 1.0), point) }

fn polygon(boundary: impl Iterator<Item = Point>) -> Result<BezPath, GeospatialError> {
    let mut boundary = boundary.map(|point| unit_point(point).then_some(point).ok_or(GeospatialError::Bounds));
    let start = boundary.next().transpose()?.ok_or(GeospatialError::Bounds)?;
    let mut path = BezPath::new();
    path.move_to(start);
    boundary.try_for_each(|point| point.map(|point| path.line_to(point)))?;
    path.close_path();
    path.area().is_normal().then_some(path).ok_or(GeospatialError::Bounds)
}

fn points(points: impl Iterator<Item = Point>) -> Vec<Object> { points.flat_map(|point| [point.x, point.y].map(Object::from)).collect() }

fn pairs(values: &[f64]) -> Option<impl ExactSizeIterator<Item = [f64; 2]> + '_> {
    let (pairs, trailing) = values.as_chunks::<2>();
    (trailing.is_empty() && values.iter().all(|value| value.is_finite())).then(|| pairs.iter().copied())
}

fn fit(points: &[(Point, Point)]) -> Result<(Affine, f64), GeospatialError> {
    let count = points.len() as f64;
    (points.len() >= 3).then_some(()).ok_or(GeospatialError::Controls)?;
    let mean = |axis: fn(&(Point, Point)) -> Point| points.iter().map(|paired| axis(paired).to_vec2() / count).sum::<Vec2>().to_point();
    let source_center = mean(|paired| paired.0);
    let target_center = mean(|paired| paired.1);
    let source = MatrixXx3::from_row_iterator(points.len(), points.iter().flat_map(|&(source, _)| {
        let Vec2 { x, y } = source - source_center;
        [x, y, 1.0]
    }));
    let target = MatrixXx2::from_row_iterator(points.len(), points.iter().flat_map(|&(_, target)| {
        let Vec2 { x, y } = target - target_center;
        [x, y]
    }));
    let svd = SVD::new_unordered(source, true, true);
    let precision = f64::EPSILON * count * svd.singular_values.max();
    (svd.rank(precision) == 3).then_some(()).ok_or(GeospatialError::Controls)?;
    let fitted = svd.solve(&target, precision).map_err(|_| GeospatialError::Controls)?;
    let [xx, yx, tx, xy, yy, ty] = fitted.as_slice().as_array::<6>().copied().ok_or(GeospatialError::Controls)?;
    let fitted = Affine::new([xx, xy, yx, yy, tx, ty]).pre_translate(-source_center.to_vec2()).then_translate(target_center.to_vec2());
    let map = valid_affine(fitted).ok_or(GeospatialError::Controls)?;
    let max_error = points.iter().map(|&(local, projected)| (map * local).distance(projected)).try_fold(0.0_f64, |max, next| next.is_finite().then(|| max.max(next))).ok_or(GeospatialError::Controls)?;
    Ok((map, max_error))
}

fn longitude_extent(projected: bool, longitude: impl Iterator<Item = f64>) -> Result<(), GeospatialError> {
    let (west, east) = longitude.fold((f64::INFINITY, f64::NEG_INFINITY), |(west, east), value| (west.min(value), east.max(value)));
    (projected || east - west <= Angle::HALF_TURN.get::<degree>()).then_some(()).ok_or(GeospatialError::Longitude)
}

// --- [COORDINATE SYSTEMS] ---------------------------------------------------------------

fn coordinate_system(system: &CoordinateSystem) -> Result<Crs, GeospatialError> {
    self::system(system.wkt.as_deref(), system.epsg)
}

fn system(wkt: Option<&str>, epsg: Option<i64>) -> Result<Crs, GeospatialError> {
    let declared = wkt.map(|wkt| wkt.trim_start_matches('\u{feff}')).filter(|wkt| !wkt.trim().is_empty()).map(str::to_owned)
        .or_else(|| epsg.map(|code| format!("EPSG:{code}"))).ok_or(GeospatialError::MissingCrs)?;
    Ok(Crs::try_from(Cow::Owned(declared))?)
}

fn geographic_coordinate(coordinate: Coord<f64>) -> Result<Coord<f64>, GeospatialError> {
    (coordinate.y.abs() <= Angle::HALF_TURN.get::<degree>() * 0.5).then_some(coordinate).ok_or(GeospatialError::Latitude(coordinate.y))
}

fn description(crs: &Crs) -> Result<Value, GeospatialError> { Ok(serde_json::from_str(&crs.encode(Encoding::Projjson)?)?) }

fn projected_kind(description: &Value) -> Result<bool, GeospatialError> {
    match description.get("type").and_then(Value::as_str) {
        Some("ProjectedCRS") => Ok(true),
        Some("GeographicCRS") => Ok(false),
        kind => Err(GeospatialError::CrsKind(kind.unwrap_or_default().to_owned())),
    }
}

fn geographic_base(description: &Value) -> Result<Crs, GeospatialError> {
    let mut base = description.get("base_crs").and_then(Value::as_object).cloned().ok_or(GeospatialError::GeographicBase)?;
    base.entry("type").or_insert_with(|| Value::String("GeographicCRS".to_owned()));
    let base = Value::Object(base);
    geographic_degrees(base.clone())?.map_or_else(|| Ok(Crs::try_from(Cow::Owned(base.to_string()))?), Ok)
}

fn geographic_degrees(mut definition: Value) -> Result<Option<Crs>, GeospatialError> {
    let axes = definition.pointer_mut("/coordinate_system/axis").and_then(Value::as_array_mut).ok_or(GeospatialError::GeographicBase)?;
    match axes.as_mut_slice() {
        [first, second] => {
            let axes = [first, second].map(|axis| axis.get_mut("unit").ok_or(GeospatialError::GeographicBase));
            let [first, second] = axes;
            let [first, second] = [first?, second?];
            match (first.as_str(), second.as_str()) {
                (Some("degree"), Some("degree")) => return Ok(None),
                _ => [first, second].into_iter().for_each(|unit| *unit = Value::String("degree".to_owned())),
            }
        }
        _ => return Err(GeospatialError::GeographicBase),
    }
    definition.as_object_mut().ok_or(GeospatialError::GeographicBase)?.remove("id");
    Ok(Some(Crs::try_from(Cow::Owned(definition.to_string()))?))
}
