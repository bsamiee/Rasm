use core::borrow::Borrow;
use core::iter;
use std::collections::{BTreeMap, btree_map::Entry};
use std::sync::Arc;

use hayro_syntax::object::dict::keys;
use kurbo::{Affine, Line, Point, Rect, Shape, Vec2};
use lopdf::{Dictionary, Object, ObjectId, dictionary, text_string};
use pdf_oxide::measure::NumberFormat;
use rasm_drawing::{Placement, PositiveLength};
use rasm_drawing::pages::{self, Page, Scale, Viewport};
use uom::si::f64::{Area, Length};
use uom::si::length::{Units, point_computer};
use uom::si::ratio;
use uom::str::ParseQuantityError;
use validated::Validated;

use crate::document::frame;
use crate::objects::{entry, page_id, version};
use crate::{Document, PdfError, Refusal, Subject};

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "geospatial")]
pub mod geospatial;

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
    pub fn distance(&self, reference: Line) -> Length {
        let [xx, yx, xy, yy, _, _] = self.model.as_coeffs();
        let Vec2 { x, y } = reference.p1 - reference.p0;
        self.unit * xx.mul_add(x, xy * y).hypot(yx.mul_add(x, yy * y))
    }

    pub fn area(&self, shape: &impl Shape) -> Area {
        self.unit * self.unit * (shape.area() * self.model.determinant()).abs()
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Calibration<'source> {
    pub area: Rect,
    pub reference: Line,
    pub distance: PositiveLength,
    pub unit: Units,
    pub name: Option<&'source str> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

pub fn measures(document: &Document, index: usize) -> Result<Vec<Measure>, PdfError> {
    let page = document.page(index)?;
    let (to_display, _) = frame(page);
    let to_user = to_display.inverse();
    document.engine()?.page_viewports(index)?.into_iter()
        .filter_map(|viewport| {
            let Some(pdf_oxide::measure::Measure::Rectilinear(measure)) = viewport.measure else { return None };
            let NumberFormat { unit, conversion, .. } = measure.x.first().filter(|format| format.conversion.is_normal() && !format.unit.is_empty())?;
            let unit = unit_length(unit);
            Some(unit.and_then(|unit| {
                let [x0, y0, x1, y1] = viewport.bbox;
                let vertical = match measure.y.first() {
                    None => *conversion,
                    Some(format) => {
                        let factor = measure.cyx.filter(|factor| factor.is_normal() && factor.is_sign_positive())
                            .map_or_else(|| unit_length(&format.unit).map(|from| (from / unit).get::<ratio::ratio>()), Ok)?;
                        format.conversion * factor
                    }
                };
                let [origin_x, origin_y] = measure.origin.unwrap_or([x0, y0]);
                let transformed = Affine::scale_non_uniform((x1 - x0).signum() * *conversion, (y1 - y0).signum() * vertical).pre_translate(Vec2::new(-origin_x, -origin_y)) * to_user;
                Ok(Measure {
                    area: to_display.transform_rect_bbox(Rect::new(x0, y0, x1, y1)),
                    model: *Placement::try_new(transformed)?,
                    unit,
                    name: viewport.name.map(Arc::from),
                    ratio: (!measure.scale_ratio.is_empty()).then(|| measure.scale_ratio.into()),
                })
            }))
        })
        .collect::<Validated<Vec<_>, _>>()
        .map_err(Subject::Page(index).located())
        .ok()
        .map_err(PdfError::Refused)
}

#[must_use]
pub fn locate(measures: &[Measure], point: Point) -> Option<&Measure> { measures.iter().rfind(|measure| measure.area.contains(point)) }

// --- [WRITING]

pub fn calibrate<'source>(document: &Document, calibrations: impl IntoIterator<Item = (usize, Calibration<'source>)>) -> Result<Document, PdfError> {
    let additions = calibrations.into_iter().map(|(index, Calibration { area, reference, distance, unit, name })| {
        let page = document.page(index)?;
        let id = page_id(page)?;
        let (display, size) = frame(page);
        let to_user = display.inverse();
        let visible = crate::placement::area(area)?.intersect(size.to_rect());
        let bounds = crate::placement::area(to_user.transform_rect_bbox(visible))?;
        let (label, length) = named_unit(unit)?;
        let known = (*distance / length).get::<ratio::ratio>();
        let [start, end] = [reference.p0, reference.p1].map(|point| to_user * point);
        let factor = known / start.distance(end);
        Placement::try_new(Affine::scale(factor).pre_translate(-start.to_vec2()))?;
        let ratio = format!("{} {} = {known} {label}", reference.length(), Units::point_computer.abbreviation());
        let mut viewport = viewport([bounds.origin(), Point::new(bounds.x1, bounds.y1)], start, (factor, factor, label), &ratio);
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

fn append_viewports(
    document: &Document,
    additions: Vec<(ObjectId, Dictionary)>,
    configure: impl FnOnce(&lopdf::Document) -> Result<Option<Dictionary>, PdfError>,
) -> Result<Document, PdfError> {
    let prior = document.structure()?;
    let mut edits = BTreeMap::<ObjectId, (Dictionary, Vec<Object>)>::new();
    additions.into_iter().try_for_each(|(id, viewport)| {
        let (_, viewports) = match edits.entry(id) {
            Entry::Occupied(sheet) => sheet.into_mut(),
            Entry::Vacant(slot) => {
                let sheet = prior.get_dictionary(id)?;
                let viewports = entry(prior, sheet, keys::VP)?.map(Object::as_array).transpose()?.cloned().unwrap_or_default();
                slot.insert((sheet.clone(), viewports))
            }
        };
        viewports.push(viewport.into());
        Ok::<_, PdfError>(())
    })?;
    let catalog = (!edits.is_empty()).then(|| configure(prior)).transpose()?.flatten().map(|catalog| {
        let root = prior.trailer.get(keys::ROOT)?.as_reference()?;
        Ok::<_, lopdf::Error>((root, Object::Dictionary(catalog)))
    }).transpose()?;
    let sheets = edits.into_iter().map(|(id, (mut sheet, viewports))| {
        sheet.set(keys::VP, viewports);
        (id, Object::Dictionary(sheet))
    });
    document.revised(sheets.chain(catalog))
}

pub(crate) fn write<I>(structure: &mut lopdf::Document, sheets: &[ObjectId], pages: I, selected: Units) -> Result<(), PdfError>
where I: IntoIterator<Item: Borrow<Page>> {
    let (unit, measured) = named_unit(selected)?;
    let ordered = |sign: f64, low: f64, high: f64| match sign {
        ..0.0 => [high, low],
        _ => [low, high],
    };

    iter::zip(sheets, pages).try_for_each(|(&id, page)| {
        let Page { size, unit: length, viewports, .. } = page.borrow();
        let user = Affine::FLIP_Y.then_translate(Vec2::new(0.0, size.height)).then_scale(length.get::<point_computer>());
        let scale = (**length / measured).get::<ratio::ratio>();
        let entries = viewports
            .iter()
            .map(|view| {
                let Viewport { boundary, scale: Scale { paper, model }, .. } = view;
                let placed = user * *pages::affine(view)?;
                let [xx, yx, xy, yy, _, _] = placed.inverse().as_coeffs();
                let (horizontal, vertical) = (xx.hypot(yx) * scale, xy.hypot(yy) * scale);
                let Rect { x0, y0, x1, y1 } = user.transform_rect_bbox(boundary.as_ref().map_or_else(|| size.to_rect(), Shape::bounding_box));
                let ([left, right], [bottom, top]) = (ordered(xx, x0, x1), ordered(yy, y0, y1));
                let origin = placed * Point::ORIGIN;
                Ok::<_, PdfError>(Object::Dictionary(viewport([Point::new(left, bottom), Point::new(right, top)], origin, (horizontal, vertical, unit), &format!("{paper}:{model}"))))
            })
            .collect::<Result<Vec<_>, _>>()?;
        match entries {
            [] => Ok(()),
            entries => structure.get_dictionary_mut(id).map(|sheet| sheet.set(keys::VP, entries)).map_err(PdfError::from),
        }
    })
}

fn viewport([first, last]: [Point; 2], origin: Point, (horizontal, vertical, unit): (f64, f64, &str), ratio: &str) -> Dictionary {
    let formats = |label: &str, factor: f64| Object::Array(vec![dictionary! { keys::U => text_string(label), keys::C => factor }.into()]);
    let distinct = horizontal.total_cmp(&vertical).is_ne().then(|| [(keys::Y, formats(unit, vertical)), (keys::CYX, Object::from(1.0))]);
    dictionary! {
        keys::BBOX => [first.x, first.y, last.x, last.y].map(Object::from).to_vec(),
        keys::MEASURE => iter::chain(
            [
                (keys::SUBTYPE, Object::Name(RECTILINEAR.to_vec())),
                (keys::R, text_string(ratio)),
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
