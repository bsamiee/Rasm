use core::iter;
use std::sync::Arc;

use hayro_syntax::object::dict::keys;
use itertools::Itertools;
use kurbo::{Affine, BezPath, Line, ParamCurveArclen, PathEl, PathSeg, Point, Rect, Shape, Vec2};
use lopdf::{Dictionary, Object, ObjectId, dictionary, text_string};
use pdf_oxide::annotation_types::AnnotationSubtype;
use pdf_oxide::annotations::SubtypeEntries;
use pdf_oxide::measure::{NumberFormat, RectilinearMeasure};
use pdf_oxide::object::ObjectRef;
use rasm_drawing::{Placement, PositiveLength};
use rasm_drawing::pages::{self, Page, Scale, Viewport};
use rasm_drawing::regions::Region;
use uom::si::f64::{Area, Length};
use uom::si::length::{Units, point_computer};
use uom::si::ratio::ratio;
use uom::str::ParseQuantityError;
use validated::Validated;

use crate::document::frame;
use crate::editing::annotations::Annotation;
use crate::measurement::append_viewports;
use crate::objects::{entry, page_id, resolved, version};
use crate::{Document, PdfError, Refusal, Subject};

// --- [VALUES] --------------------------------------------------------------------------

const RECTILINEAR: &[u8] = b"RL";
const VIEWPORT_VERSION: &[u8] = b"1.6";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Measure {
    pub mut(self) area: Rect,
    pub mut(self) model: Affine,
    pub mut(self) unit: Length,

    pub name: Option<Arc<str>>,
    pub ratio: Option<Arc<str>>,
}

impl Measure {
    #[must_use]
    pub fn coordinates(&self, point: Point) -> [Length; 2] {
        let Point { x, y } = self.model * point;
        [self.unit * x, self.unit * y]
    }

    #[must_use]
    pub fn display_point(&self, coordinates: [Length; 2]) -> Point {
        let [x, y] = coordinates.map(|axis| (axis / self.unit).get::<ratio>());
        let transform = self.model.with_translation(Vec2::ZERO).inverse();
        transform * Point::new(x - self.model.translation().x, y - self.model.translation().y)
    }

    #[must_use]
    pub fn distance(&self, reference: Line) -> Length {
        let display = (reference.p1 - reference.p0).to_point();
        self.unit * (self.model.with_translation(Vec2::ZERO) * display).to_vec2().hypot()
    }

    #[must_use]
    pub fn perimeter(&self, shape: &impl Shape, accuracy: PositiveLength) -> Length {
        let linear = self.model.with_translation(Vec2::ZERO);
        let accuracy = (*accuracy / self.unit).get::<ratio>();
        let perimeter = match (shape.as_line(), shape.as_circle()) {
            (Some(line), _) => {
                let delta = linear * (line.p1 - line.p0).to_point();
                delta.to_vec2().hypot()
            }
            (_, Some(circle)) => (linear * circle).perimeter(accuracy),
            _ => {
                let stretch = linear.as_coeffs().into_iter().fold(0.0_f64, f64::hypot);
                let bounds = shape.bounding_box().size();
                let coordinate_precision = bounds.width.max(bounds.height) * f64::EPSILON;
                let tolerance = (accuracy / stretch).max(coordinate_precision).max(f64::MIN_POSITIVE);
                let path = shape.path_elements(tolerance).map(|element| linear * element).collect::<BezPath>();
                let precision = accuracy / path.segments().count().max(1) as f64;
                path.segments().map(|segment| segment.arclen(precision)).sum()
            }
        };
        self.unit * perimeter
    }

    #[must_use]
    pub fn area(&self, shape: &impl Shape) -> Area {
        self.unit * self.unit * (shape.area() * self.model.determinant()).abs()
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Calibration<'source> {
    pub area: Rect,
    pub reference: Line,
    pub distance: PositiveLength,
    pub transverse: Option<(Line, PositiveLength)> = None,
    pub unit: Units,
    pub name: Option<&'source str> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

pub fn measures(document: &Document, index: usize) -> Result<Vec<Measure>, PdfError> {
    let page = document.page(index)?;
    let (to_display, size) = frame(page);
    document.engine()?.page_viewports(index)?.into_iter()
        .filter_map(|viewport| {
            let pdf_oxide::measure::Measure::Rectilinear(measure) = viewport.measure? else { return None };
            read(measure, viewport.bbox, viewport.name, to_display).map(|metric| metric.map(|metric| Measure {
                area: metric.area.intersect(size.to_rect()), ..metric
            })).transpose()
        })
        .collect::<Validated<Vec<_>, _>>()
        .map_err(Subject::Page(index).located())
        .ok()
        .map_err(PdfError::Refused)
}

#[must_use]
pub fn locate(measures: &[Measure], point: Point) -> Option<&Measure> { measures.iter().rfind(|measure| measure.area.contains(point)) }

pub fn annotation(document: &Document, annotation: &Annotation) -> Result<Option<(Measure, BezPath)>, PdfError> {
    let Annotation { object: Some(id @ (number, generation)), source, transform } = annotation else { return Ok(None) };
    let Some(bounds) = source.rect else { return Ok(None) };
    let native = document.engine()?.measure_of(ObjectRef::new(*number, *generation))?;
    let Some(pdf_oxide::measure::Measure::Rectilinear(measure)) = native else { return Ok(None) };
    let geometry = match (&source.subtype_enum, &source.subtype_entries) {
        (AnnotationSubtype::Line, Some(SubtypeEntries::Line { points: Some([x, y, end_x, end_y]), .. })) => {
            [PathEl::MoveTo(Point::new(*x, *y)), PathEl::LineTo(Point::new(*end_x, *end_y))].into_iter().collect()
        }
        (kind @ (AnnotationSubtype::PolyLine | AnnotationSubtype::Polygon), _) => {
            let structure = document.structure()?;
            let Some(geometry) = polygon(structure, structure.get_dictionary(*id)?, matches!(kind, AnnotationSubtype::Polygon))? else { return Ok(None) };
            geometry
        }
        _ => return Ok(None),
    };
    Ok(read(measure, bounds, source.name.clone(), *transform)?.map(|metric| (metric, *transform * geometry)))
}

fn polygon(structure: &lopdf::Document, shape: &Dictionary, closed: bool) -> Result<Option<BezPath>, PdfError> {
    let decode = |value: &Object| structure.dereference(value).and_then(|(_, value)| value.as_float_f64());
    let point = |[x, y]: &[Object; 2]| Ok::<_, lopdf::Error>(Point::new(decode(x)?, decode(y)?));
    let mut geometry = match entry(structure, shape, b"Path")? {
        Some(path) => {
            let Some((start, rest)) = path.as_array()?.split_first() else { return Ok(None) };
            let start = resolved(structure, start)?.as_array()?;
            let Some(start) = start.as_slice().as_array::<2>() else { return Ok(None) };
            iter::once(Ok(PathEl::MoveTo(point(start)?))).chain(rest.iter().map(|step| {
                match resolved(structure, step)?.as_array()?.as_slice() {
                    [x, y] => Ok(PathEl::LineTo(Point::new(decode(x)?, decode(y)?))),
                    [x1, y1, x2, y2, x, y] => Ok(PathEl::CurveTo(Point::new(decode(x1)?, decode(y1)?), Point::new(decode(x2)?, decode(y2)?), Point::new(decode(x)?, decode(y)?))),
                    _ => Err(lopdf::Error::DictKey(String::from("Path operands"))),
                }
            })).collect::<Result<BezPath, _>>()?
        }
        None => {
            let Some(vertices) = entry(structure, shape, b"Vertices")?.map(Object::as_array).transpose()? else { return Ok(None) };
            let (pairs, tail) = vertices.as_chunks::<2>();
            let minimum = 2 + usize::from(closed);
            let Some((first, rest)) = pairs.split_first().filter(|_| tail.is_empty() && pairs.len() >= minimum) else { return Ok(None) };
            iter::once(Ok(PathEl::MoveTo(point(first)?))).chain(rest.iter().map(|vertex| point(vertex).map(PathEl::LineTo))).collect::<Result<BezPath, _>>()?
        }
    };
    closed.then(|| geometry.close_path());
    Ok(Some(geometry))
}

fn read(measure: RectilinearMeasure, [x0, y0, x1, y1]: [f64; 4], name: Option<String>, to_display: Affine) -> Result<Option<Measure>, PdfError> {
    let x = measure.x.first().filter(|format| format.conversion.is_normal() && !format.unit.is_empty());
    let Some(NumberFormat { unit, conversion, .. }) = x else { return Ok(None) };
    let unit = unit_length(unit)?;
    let vertical = match measure.y.first() {
        None => *conversion,
        Some(format) => {
            let factor = measure.cyx.filter(|factor| factor.is_normal() && factor.is_sign_positive())
                .map_or_else(|| unit_length(&format.unit).map(|from| (from / unit).get::<ratio>()), Ok)?;
            format.conversion * factor
        }
    };
    let [origin_x, origin_y] = measure.origin.unwrap_or([x0, y0]);
    let transformed = Affine::scale_non_uniform((x1 - x0).signum() * *conversion, (y1 - y0).signum() * vertical).pre_translate(Vec2::new(-origin_x, -origin_y)) * to_display.inverse();
    Ok(Some(Measure {
        area: to_display.transform_rect_bbox(Rect::new(x0, y0, x1, y1)),
        model: *Placement::try_new(transformed)?,
        unit,
        name: name.map(Arc::from),
        ratio: (!measure.scale_ratio.is_empty()).then(|| measure.scale_ratio.into()),
    }))
}

// --- [WRITING]

pub fn calibrate<'source>(document: &Document, calibrations: impl IntoIterator<Item = (usize, Calibration<'source>)>) -> Result<Document, PdfError> {
    let additions = calibrations.into_iter().map(|(index, Calibration { area, reference, distance, transverse, unit, name })| {
        let page = document.page(index)?;
        let id = page_id(page)?;
        let (display, size) = frame(page);
        let to_user = display.inverse();
        let visible = crate::placement::area(area)?.intersect(size.to_rect());
        let bounds = crate::placement::area(to_user.transform_rect_bbox(visible))?;
        let (label, length) = named_unit(unit)?;
        let linear = to_user.with_translation(Vec2::ZERO);
        let scale = |segment: Line, measured: PositiveLength| {
            let reference = (linear * (segment.p1 - segment.p0).to_point()).to_vec2();
            let known = (*measured / length).get::<ratio>();
            (reference, known / reference.hypot())
        };
        let (along, measured) = scale(reference, distance);
        let [horizontal, vertical] = match transverse {
            None => [measured, measured],
            Some((reference, distance)) => {
                let (across, measured_across) = scale(reference, distance);
                let Vec2 { x: xx, y: xy } = directions(along);
                let Vec2 { x: yx, y: yy } = directions(across);
                let equations = Affine::new([xx, yx, xy, yy, 0.0, 0.0]);
                (equations.determinant().abs() > f64::EPSILON).then_some(()).ok_or(PdfError::MeasureGeometry(equations))?;
                let Point { x, y } = equations.inverse() * Point::new(measured.powi(2), measured_across.powi(2));
                [x.sqrt(), y.sqrt()]
            }
        };
        let metric = Affine::scale_non_uniform(horizontal, vertical);
        Placement::try_new(metric).map_err(|_| PdfError::MeasureGeometry(metric))?;
        let label_ratio = scale_ratio(length, (horizontal, vertical), display, None);
        let mut viewport = viewport([bounds.origin(), Point::new(bounds.x1, bounds.y1)], to_user * reference.p0, (horizontal, vertical, label), &label_ratio);
        name.into_iter().for_each(|name| viewport.set(keys::NAME, text_string(name)));
        Ok::<_, PdfError>((id, viewport))
    }).collect::<Result<Vec<_>, _>>()?;
    append_viewports(document, additions, |prior| {
        let bump = version(prior)?.as_bytes() < VIEWPORT_VERSION;
        bump.then(|| {
            let mut catalog = prior.catalog()?.clone();
            catalog.set(keys::VERSION, Object::Name(VIEWPORT_VERSION.to_vec()));
            Ok::<_, PdfError>(catalog)
        }).transpose()
    })
}

fn directions(reference: Vec2) -> Vec2 {
    let Vec2 { x, y } = reference / reference.hypot();
    Vec2::new(x * x, y * y)
}

pub(crate) fn write<'page>(structure: &mut lopdf::Document, sheets: &[ObjectId], pages: impl IntoIterator<Item = (&'page Page, Affine)>, selected: Units) -> Result<(), PdfError> {
    let (unit, measured) = named_unit(selected)?;
    let ordered = |sign: f64, low: f64, high: f64| match sign {
        ..0.0 => [high, low],
        _ => [low, high],
    };

    iter::zip(sheets, pages).try_for_each(|(&id, (page, user))| {
        let Page { size, unit: length, viewports, .. } = page;
        let scale = (**length / measured).get::<ratio>();
        let entries = viewports
            .iter()
            .map(|view| {
                let Viewport { boundary, scale: Scale { paper, model }, .. } = view;
                let placed = user * *pages::affine(view)?;
                let [xx, yx, xy, yy, _, _] = placed.inverse().as_coeffs();
                let (x, y) = (Vec2::new(xx, yx), Vec2::new(xy, yy));
                let cosine = (x / x.hypot()).dot(y / y.hypot());
                (cosine.abs() <= f64::EPSILON * 4.0).then_some(()).ok_or(PdfError::MeasureGeometry(placed))?;
                let (horizontal, vertical) = (x.hypot() * scale, y.hypot() * scale);
                let origin = placed * Point::ORIGIN;
                let label_ratio = scale_ratio(measured, (horizontal, vertical), Affine::IDENTITY, Some((paper.get(), model.get())));
                let bounds = boundary.as_ref().map_or_else(|| Ok(vec![user.transform_rect_bbox(size.to_rect())]), |clip| rectangles(clip, user))?;
                Ok::<_, PdfError>(bounds.into_iter().map(move |Rect { x0, y0, x1, y1 }| {
                    let ([left, right], [bottom, top]) = (ordered(xx, x0, x1), ordered(yy, y0, y1));
                    Object::Dictionary(viewport([Point::new(left, bottom), Point::new(right, top)], origin, (horizontal, vertical, unit), &label_ratio))
                }))
            })
            .process_results(|groups| groups.flatten().collect::<Vec<_>>())?;
        match entries {
            [] => Ok(()),
            entries => structure.get_dictionary_mut(id).map(|sheet| sheet.set(keys::VP, entries)).map_err(PdfError::from),
        }
    })
}

fn rectangles(clip: &Region, to_user: Affine) -> Result<Vec<Rect>, PdfError> {
    let unsupported = || PdfError::MeasureBoundary(to_user.transform_rect_bbox(clip.bounding_box()));
    let [xx, xy, yx, yy, ..] = to_user.as_coeffs();
    let axis_aligned = (xy == 0.0 && yx == 0.0) || (xx == 0.0 && yy == 0.0);
    let Some(rectangle) = clip.as_rect().filter(|_| axis_aligned) else { return rectangulate(clip, to_user, unsupported) };
    Ok(vec![to_user.transform_rect_bbox(rectangle)])
}

fn rectangulate(clip: &Region, to_user: Affine, unsupported: impl Fn() -> PdfError) -> Result<Vec<Rect>, PdfError> {
    let edges = clip.path_segments(0.0).map(|segment| match to_user * segment {
        PathSeg::Line(Line { p0, p1 }) if p0.y == p1.y => Ok(None),
        PathSeg::Line(Line { p0, p1 }) if p0.x == p1.x => Ok(Some((p0.x, p0.y.min(p1.y), p0.y.max(p1.y)))),
        _ => Err(unsupported()),
    }).process_results(|edges| edges.flatten().collect::<Vec<_>>())?;
    let levels = edges.iter().flat_map(|&(_, lower, upper)| [lower, upper]).sorted_by(f64::total_cmp).dedup();
    levels.tuple_windows().map(|(bottom, top)| {
        let crossings = edges.iter().filter_map(move |&(x, lower, upper)| (lower <= bottom && upper >= top).then_some(x)).sorted_by(f64::total_cmp).collect::<Vec<_>>();
        let (pairs, tail) = crossings.as_chunks::<2>();
        tail.is_empty().then(|| pairs.iter().filter_map(|&[left, right]| (left < right).then(|| Rect::new(left, bottom, right, top))).collect::<Vec<_>>()).ok_or_else(&unsupported)
    }).process_results(|slabs| slabs.flatten().collect())
}

fn scale_ratio(unit: Length, (horizontal, vertical): (f64, f64), raw_to_display: Affine, nominal: Option<(u32, u32)>) -> String {
    let Point { x, y } = raw_to_display.with_translation(Vec2::ZERO) * Point::new(1.0, 0.0);
    let display_scale = x.hypot(y);
    let [horizontal, vertical] = [horizontal, vertical].map(|scale| scale * unit.get::<point_computer>() / display_scale);
    let close = |left: f64, right: f64| (left - right).abs() <= left.abs().max(right.abs()) * f64::EPSILON * 4.0;
    match nominal.filter(|&(paper, model)| {
        let advertised = f64::from(model) / f64::from(paper);
        close(horizontal, advertised) && close(vertical, advertised)
    }) {
        Some((paper, model)) => format!("{paper}:{model}"),
        None => match close(horizontal, vertical) {
            true => format!("1:{horizontal}"),
            false => format!("X 1:{horizontal}, Y 1:{vertical}"),
        },
    }
}

fn viewport([first, last]: [Point; 2], origin: Point, (horizontal, vertical, unit): (f64, f64, &str), label_ratio: &str) -> Dictionary {
    let formats = |label: &str, factor: f64| Object::Array(vec![dictionary! { keys::U => text_string(label), keys::C => factor }.into()]);
    let distinct = horizontal.total_cmp(&vertical).is_ne().then(|| [(keys::Y, formats(unit, vertical)), (keys::CYX, Object::from(1.0))]);
    dictionary! {
        keys::BBOX => [first.x, first.y, last.x, last.y].map(Object::from).to_vec(),
        keys::MEASURE => iter::chain(
            [
                (keys::SUBTYPE, Object::Name(RECTILINEAR.to_vec())),
                (keys::R, text_string(label_ratio)),
                (keys::X, formats(unit, horizontal)),
                (keys::D, formats(unit, 1.0)),
                (keys::A, formats(&format!("{unit}²"), 1.0)),
                (keys::O, Object::Array([origin.x, origin.y].map(Object::from).into())),
            ],
            distinct.into_iter().flatten(),
        ).collect::<Dictionary>(),
    }
}

fn named_unit(selected: Units) -> Result<(&'static str, Length), PdfError> {
    let (short, full) = (selected.abbreviation(), selected.singular());
    let measured = unit_length(full)?;
    let label = unit_length(short).is_ok_and(|length| length == measured).then_some(short).unwrap_or(full);
    Ok((label, measured))
}

fn unit_length(label: &str) -> Result<Length, PdfError> {
    format!("1 {label}")
        .parse()
        .map_err(|(ParseQuantityError::NoSeparator | ParseQuantityError::ValueParseError | ParseQuantityError::UnknownUnit)| PdfError::Named { name: Arc::from(label), refusal: Refusal::Unit })
}
