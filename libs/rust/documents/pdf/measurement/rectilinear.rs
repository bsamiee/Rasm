use core::iter;
use std::borrow::Cow;
use std::collections::BTreeSet;
use std::sync::Arc;

use hayro_syntax::object::dict::keys;
use itertools::{Itertools, process_results};
use kurbo::{Affine, BezPath, Line, PathEl, PathSeg, Point, Rect, Shape, Vec2, segments};
use lopdf::{Dictionary, Object, ObjectId, dictionary, text_string};
use pdf_oxide::annotation_types::AnnotationSubtype;
use pdf_oxide::annotations::SubtypeEntries;
use pdf_oxide::measure::{self, RectilinearMeasure};
use pdf_oxide::object::ObjectRef;
use rasm_drawing::pages::{self, Page, Scale, Viewport};
use rasm_drawing::regions::Region;
use rasm_drawing::{LineworkError, Placement, PositiveLength};
use typed_floats::tf64::NonNaNFinite;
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

const VIEWPORT_VERSION: &[u8] = b"1.6";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Factor {
    Horizontal,
    Vertical,
    VerticalToHorizontal,
}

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
        match (shape.as_line(), shape.as_circle()) {
            (Some(line), _) => self.distance(line),
            (_, Some(circle)) => self.unit * (linear * circle).perimeter(accuracy),
            _ => {
                let path = shape.as_path_slice().map_or_else(
                    || {
                        let stretch = linear.as_coeffs().into_iter().fold(0.0_f64, f64::hypot);
                        let bounds = shape.bounding_box().size();
                        let tolerance = (accuracy / stretch).max(bounds.width.max(bounds.height) * f64::EPSILON).max(f64::MIN_POSITIVE);
                        Cow::Owned(shape.to_path(tolerance).into_elements())
                    },
                    Cow::Borrowed,
                );
                let precision = accuracy / path.len().max(1) as f64;
                self.unit * segments(path.iter().copied()).map(|segment| (linear * segment).perimeter(precision)).sum::<f64>()
            }
        }
    }

    #[must_use]
    pub fn area(&self, shape: &impl Shape) -> Area { self.unit * self.unit * (shape.area() * self.model.determinant()).abs() }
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

impl Calibration<'_> {
    fn factors(self, linear: Affine, unit: Length) -> Result<[f64; 2], PdfError> {
        let equation = |segment: Line, distance: PositiveLength| {
            let vector = (linear * (segment.p1 - segment.p0).to_point()).to_vec2();
            let span = vector.hypot();
            let Vec2 { x, y } = vector / span;
            (Vec2::new(x * x, y * y), (*distance / unit).get::<ratio>() / span)
        };
        let (along, measured) = equation(self.reference, self.distance);
        let factors @ [horizontal, vertical] = match self.transverse {
            None => [measured; 2],
            Some((reference, distance)) => {
                let (across, second) = equation(reference, distance);
                let equations = Affine::new([along.x, across.x, along.y, across.y, 0.0, 0.0]);
                (equations.determinant().abs() > f64::EPSILON).ok_or(PdfError::MeasureGeometry(equations))?;
                let Point { x, y } = equations.inverse() * Point::new(measured.powi(2), second.powi(2));
                [x.sqrt(), y.sqrt()]
            }
        };
        Placement::try_new(Affine::scale_non_uniform(horizontal, vertical)).map_err(|error| match error {
            LineworkError::Placement(metric) => PdfError::MeasureGeometry(metric),
            other => PdfError::Linework(other),
        })?;
        Ok(factors)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

pub fn measures(document: &Document, index: usize) -> Result<Vec<Measure>, PdfError> {
    let (to_display, size) = frame(document.page(index)?);
    document
        .reader()?
        .page_viewports(index)?
        .into_iter()
        .filter_map(|viewport| match viewport.measure? {
            measure::Measure::Rectilinear(scale) =>
                Some(read(scale, viewport.bbox, viewport.name.as_deref(), to_display).map(|metric| Measure { area: metric.area.intersect(size.to_rect()), ..metric })),
            _ => None,
        })
        .collect::<Validated<Vec<_>, _>>()
        .map_err(Subject::Page(index).located())
        .ok()
        .map_err(PdfError::Refused)
}

#[must_use]
pub fn locate(measures: &[Measure], point: Point) -> Option<&Measure> { measures.iter().rfind(|measure| measure.area.contains(point)) }

pub fn annotation(document: &Document, annotation: &Annotation) -> Result<Option<(Measure, BezPath)>, PdfError> {
    let Annotation { object, source, transform } = annotation;
    match (*object, source.rect, source.subtype_enum) {
        (Some(id @ (number, generation)), Some(bounds), kind @ (AnnotationSubtype::Line | AnnotationSubtype::PolyLine | AnnotationSubtype::Polygon)) =>
            match document.reader()?.measure_of(ObjectRef::new(number, generation))? {
                Some(measure::Measure::Rectilinear(scale)) => {
                    let metric = read(scale, bounds, source.name.as_deref(), *transform)?;
                    let geometry = match (kind, &source.subtype_entries) {
                        (AnnotationSubtype::Line, Some(SubtypeEntries::Line { points: Some([x, y, end_x, end_y]), .. })) => Ok(Line::new((*x, *y), (*end_x, *end_y)).into_path(0.0)),
                        (AnnotationSubtype::Line, _) => {
                            let structure = document.structure()?;
                            let operands = entry(structure, structure.get_dictionary(id)?, keys::L)?.map(Object::as_array).transpose()?.map_or(0, Vec::len);
                            Err(PdfError::MeasurePath { annotation: id, operands })
                        }
                        _ => polygon(document.structure()?, id, kind == AnnotationSubtype::Polygon),
                    }?;
                    Ok(Some((metric, *transform * geometry)))
                }
                _ => Ok(None),
            },
        _ => Ok(None),
    }
}

fn polygon(structure: &lopdf::Document, annotation: ObjectId, closed: bool) -> Result<BezPath, PdfError> {
    let shape = structure.get_dictionary(annotation)?;
    let invalid = |operands| PdfError::MeasurePath { annotation, operands };
    let point = |x, y| Ok::<_, lopdf::Error>(Point::new(resolved(structure, x)?.as_float_f64()?, resolved(structure, y)?.as_float_f64()?));
    let command = |step| match resolved(structure, step)?.as_array()? {
        [x, y] => Ok(PathEl::LineTo(point(x, y)?)),
        [x1, y1, x2, y2, x, y] => Ok(PathEl::CurveTo(point(x1, y1)?, point(x2, y2)?, point(x, y)?)),
        operands => Err(invalid(operands.len())),
    };
    let mut geometry = match entry(structure, shape, keys::PATH)? {
        Some(path) => {
            let (first, rest) = path.as_array()?.split_first().ok_or_else(|| invalid(0))?;
            let start = resolved(structure, first)?.as_array()?;
            let [x, y] = start.as_array::<2>().ok_or_else(|| invalid(start.len()))?;
            iter::once(Ok(PathEl::MoveTo(point(x, y)?))).chain(rest.iter().map(command)).collect::<Result<BezPath, _>>()?
        }
        None => {
            let vertices = shape.get_deref(keys::VERTICES, structure)?.as_array()?;
            let (pairs, tail) = vertices.as_chunks::<2>();
            (tail.is_empty() && pairs.len() >= 2 + usize::from(closed)).ok_or_else(|| invalid(vertices.len()))?;
            pairs
                .iter()
                .enumerate()
                .map(|(index, [x, y])| {
                    Ok::<_, lopdf::Error>(match index {
                        0 => PathEl::MoveTo(point(x, y)?),
                        _ => PathEl::LineTo(point(x, y)?),
                    })
                })
                .collect::<Result<BezPath, _>>()?
        }
    };
    closed.then(|| geometry.close_path());
    Ok(geometry)
}

fn read(measure: RectilinearMeasure, [x0, y0, x1, y1]: [f64; 4], name: Option<&str>, to_display: Affine) -> Result<Measure, PdfError> {
    let x = measure.x.first().filter(|format| format.conversion.is_normal() && !format.unit.is_empty()).ok_or(PdfError::MeasureFactor(Factor::Horizontal))?;
    let unit = unit_length(&x.unit)?;
    let vertical = match (measure.y.first(), measure.cyx) {
        (None, _) => Ok(x.conversion),
        (Some(y), Some(factor)) if factor.is_normal() && factor.is_sign_positive() => Ok(y.conversion * factor),
        (Some(y), None) if y.unit == x.unit => Ok(y.conversion),
        (Some(y), None) => Ok(y.conversion * (unit_length(&y.unit)? / unit).get::<ratio>()),
        (Some(_), Some(_)) => Err(PdfError::MeasureFactor(Factor::VerticalToHorizontal)),
    }?;
    vertical.is_normal().ok_or(PdfError::MeasureFactor(Factor::Vertical))?;
    let [origin_x, origin_y] = measure.origin.unwrap_or([x0, y0]);
    let axes = Affine::scale_non_uniform((x1 - x0).signum() * x.conversion, (y1 - y0).signum() * vertical);
    Ok(Measure {
        area: to_display.transform_rect_bbox(Rect::new(x0, y0, x1, y1)),
        model: *Placement::try_new(axes.pre_translate(Vec2::new(-origin_x, -origin_y)) * to_display.inverse())?,
        unit,
        name: name.map(Arc::from),
        ratio: (!measure.scale_ratio.is_empty()).then(|| measure.scale_ratio.into()),
    })
}

// --- [WRITING]

pub fn calibrate<'source>(document: &Document, calibrations: impl IntoIterator<Item = (usize, Calibration<'source>)>) -> Result<Document, PdfError> {
    let additions = calibrations
        .into_iter()
        .map(|(index, calibration)| {
            let page = document.page(index)?;
            let (display, size) = frame(page);
            let to_user = display.inverse();
            let visible = crate::placement::area(calibration.area)?.intersect(size.to_rect());
            let bounds = crate::placement::area(to_user.transform_rect_bbox(visible))?;
            let (unit, length) = named_unit(calibration.unit)?;
            let origin = to_user * calibration.reference.p0;
            let factors = calibration.factors(to_user.with_translation(Vec2::ZERO), length)?;
            let mut view = viewport(bounds, origin, factors, unit, &scale_ratio(length, factors, display, None));
            calibration.name.into_iter().for_each(|name| view.set(keys::NAME, text_string(name)));
            Ok::<_, PdfError>((page_id(page)?, view))
        })
        .collect::<Result<Vec<_>, _>>()?;
    append_viewports(document, additions, |prior| {
        (version(prior)?.as_bytes() < VIEWPORT_VERSION)
            .then(|| {
                let mut catalog = prior.catalog()?.clone();
                catalog.set(keys::VERSION, Object::Name(VIEWPORT_VERSION.to_vec()));
                Ok(catalog)
            })
            .transpose()
    })
}

pub(crate) fn write<'page>(structure: &mut lopdf::Document, sheets: &[ObjectId], pages: impl IntoIterator<Item = (&'page Page, Affine)>, selected: Units) -> Result<(), PdfError> {
    let (unit, measured) = named_unit(selected)?;
    let ordered = |sign: f64, low: f64, high: f64| match sign {
        ..0.0 => [high, low],
        _ => [low, high],
    };
    iter::zip(sheets, pages).try_for_each(|(&id, (page, user))| {
        let Page { size, unit: length, viewports, .. } = page;
        let conversion = (**length / measured).get::<ratio>();
        let groups = viewports.iter().map(|view| {
            let Viewport { boundary, scale, .. } = view;
            let placed = user * *pages::affine(view)?;
            let [xx, yx, xy, yy, ..] = placed.inverse().as_coeffs();
            let (x, y) = (Vec2::new(xx, yx), Vec2::new(xy, yy));
            let (width, height) = (x.hypot(), y.hypot());
            ((x / width).dot(y / height).abs() <= f64::EPSILON * 4.0).ok_or(PdfError::MeasureGeometry(placed))?;
            let factors = [width * conversion, height * conversion];
            let origin = placed * Point::ORIGIN;
            let label = scale_ratio(measured, factors, Affine::IDENTITY, Some(*scale));
            let bounds = boundary.as_ref().map_or_else(|| Ok(vec![user.transform_rect_bbox(size.to_rect())]), |clip| rectangles(clip, user))?;
            Ok::<_, PdfError>(bounds.into_iter().map(move |Rect { x0, y0, x1, y1 }| {
                let [left, right] = ordered(xx, x0, x1);
                let [bottom, top] = ordered(yy, y0, y1);
                Object::Dictionary(viewport(Rect::new(left, bottom, right, top), origin, factors, unit, &label))
            }))
        });
        match process_results(groups, |entries| entries.flatten().collect::<Vec<_>>())? {
            [] => Ok(()),
            entries => structure.get_dictionary_mut(id).map(|sheet| sheet.set(keys::VP, entries)).map_err(PdfError::from),
        }
    })
}

fn rectangles(clip: &Region, to_user: Affine) -> Result<Vec<Rect>, PdfError> {
    match (to_user.as_coeffs(), clip.as_rect()) {
        ([_, 0.0, 0.0, ..] | [0.0, _, _, 0.0, ..], Some(rect)) => Ok(vec![to_user.transform_rect_bbox(rect)]),
        _ => rectangulate(clip, to_user),
    }
}

fn rectangulate(clip: &Region, to_user: Affine) -> Result<Vec<Rect>, PdfError> {
    let unsupported = |segment| PdfError::MeasureBoundary { bounds: to_user.transform_rect_bbox(clip.bounding_box()), segment };
    let endpoints = |(index, segment): (_, PathSeg)| match to_user * segment {
        PathSeg::Line(Line { p0, p1 }) => match p1 - p0 {
            Vec2 { y: 0.0, .. } => Ok(None),
            Vec2 { x: 0.0, .. } => {
                let x = NonNaNFinite::new(p0.x)?;
                Ok(Some([(NonNaNFinite::new(p0.y)?, x), (NonNaNFinite::new(p1.y)?, x)]))
            }
            _ => Err(unsupported(Some(index))),
        },
        _ => Err(unsupported(Some(index))),
    };
    let events = process_results(clip.path_segments(0.0).enumerate().map(endpoints), |edges| edges.flatten().flatten().sorted_unstable().collect::<Vec<_>>())?;
    let levels = events.chunk_by(|first, second| first.0 == second.0);
    let mut active = BTreeSet::new();
    let mut regions = Vec::new();
    Itertools::array_windows(levels).try_for_each(|[lower, upper]| {
        lower.iter().for_each(|&(_, x)| {
            (!active.remove(&x)).then(|| active.insert(x));
        });
        active.len().is_multiple_of(2).ok_or_else(|| unsupported(None))?;
        let (bottom, top) = (lower[0].0.get(), upper[0].0.get());
        regions.extend(active.iter().map(NonNaNFinite::get).tuples().map(|(left, right)| Rect::new(left, bottom, right, top)));
        Ok::<_, PdfError>(())
    })?;
    Ok(regions)
}

fn scale_ratio(unit: Length, factors: [f64; 2], raw_to_display: Affine, nominal: Option<Scale>) -> String {
    let [xx, yx, ..] = raw_to_display.as_coeffs();
    let conversion = unit.get::<point_computer>() / xx.hypot(yx);
    let [horizontal, vertical] = factors.map(|scale| scale * conversion);
    let close = |left: f64, right: f64| (left - right).abs() <= left.abs().max(right.abs()) * f64::EPSILON * 4.0;
    match nominal.filter(|scale| {
        let advertised = f64::from(scale.model.get()) / f64::from(scale.paper.get());
        close(horizontal, advertised) && close(vertical, advertised)
    }) {
        Some(Scale { paper, model }) => format!("{paper}:{model}"),
        None if close(horizontal, vertical) => format!("1:{horizontal}"),
        None => format!("X 1:{horizontal}, Y 1:{vertical}"),
    }
}

fn viewport(Rect { x0, y0, x1, y1 }: Rect, origin: Point, [horizontal, vertical]: [f64; 2], unit: &str, label: &str) -> Dictionary {
    let formats = |name: &str, factor: f64| Object::Array(vec![dictionary! { keys::U => text_string(name), keys::C => factor }.into()]);
    let distinct = horizontal.total_cmp(&vertical).is_ne().then(|| [(keys::Y, formats(unit, vertical)), (keys::CYX, Object::from(1.0))]);
    dictionary! {
        keys::BBOX => [x0, y0, x1, y1].map(Object::from).to_vec(),
        keys::MEASURE => iter::chain(
            [
                (keys::SUBTYPE, Object::Name(b"RL".to_vec())),
                (keys::R, text_string(label)),
                (keys::X, formats(unit, horizontal)),
                (keys::D, formats(unit, 1.0)),
                (keys::A, formats(&format!("{unit}²"), 1.0)),
                (keys::O, Object::Array([origin.x, origin.y].map(Object::from).into())),
            ],
            distinct.into_iter().flatten(),
        ).collect::<Dictionary>(),
    }
}

// --- [UNITS]

fn named_unit(selected: Units) -> Result<(&'static str, Length), PdfError> {
    let label = selected.abbreviation();
    Ok((label, unit_length(label)?))
}

fn unit_length(label: &str) -> Result<Length, PdfError> {
    format!("1 {label}")
        .parse()
        .map_err(|(ParseQuantityError::NoSeparator | ParseQuantityError::ValueParseError | ParseQuantityError::UnknownUnit)| PdfError::Named { name: Arc::from(label), refusal: Refusal::Unit })
}
