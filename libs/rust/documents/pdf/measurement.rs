use core::borrow::Borrow;
use core::iter;
use std::sync::Arc;

use hayro_syntax::object::dict::keys;
use hayro_syntax::object::{self, Array, Dict, Name};
use kurbo::{Affine, Point, Rect, Shape, Vec2};
use lopdf::{Dictionary, Object, StringFormat, decode_text_string, dictionary, text_string};
use rasm_drawing::pages::{self, Page, Scale, Viewport};
use uom::si::f64::Length;
use uom::si::length::{Units, point_computer};
use uom::si::ratio;
use uom::str::ParseQuantityError;
use validated::Validated;

use crate::{Document, PdfError, Refusal, Subject};

// --- [CONSTANTS] -----------------------------------------------------------------------

const RECTILINEAR: &[u8] = b"RL";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Measure {
    pub area: Rect,
    pub model: Affine,
    pub unit: Length,
    pub name: Option<Arc<str>>,
    pub ratio: Option<Arc<str>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn measures(document: &Document, index: usize) -> Result<Vec<Measure>, PdfError> {
    let text = |string: object::String<'_>| decode_text_string(&Object::String(string.to_vec(), StringFormat::Literal)).map(Arc::<str>::from).map_err(PdfError::from);
    let axis = |formats: Array<'_>| {
        let format = formats.iter::<Dict<'_>>().next()?;
        let factor = format.get::<f64>(keys::C).filter(|factor| factor.is_normal())?;
        Some(text(format.get::<object::String<'_>>(keys::U)?).and_then(|label| unit_length(&label).map(|unit| (factor, unit))))
    };
    let page = document.page(index)?;
    let (frame, _) = crate::document::frame(page);
    let user = frame.inverse();
    page.raw()
        .get::<Array<'_>>(keys::VP)
        .into_iter()
        .flat_map(|viewports| viewports.iter::<Dict<'_>>())
        .filter_map(|viewport| {
            let measure = viewport.get::<Dict<'_>>(keys::MEASURE).filter(|measure| measure.get::<Name<'_>>(keys::SUBTYPE).is_none_or(|subtype| *subtype == *RECTILINEAR))?;
            let ((bounds, horizontal), vertical) = viewport
                .get::<[f64; 4]>(keys::BBOX)
                .zip(measure.get::<Array<'_>>(keys::X).and_then(axis))
                .zip(measure.get::<Array<'_>>(keys::Y).map_or(Some(None), |formats| axis(formats).map(Some)))?;
            Some((viewport, measure, bounds, horizontal, vertical))
        })
        .map(|(viewport, measure, [x0, y0, x1, y1], horizontal, vertical)| {
            let origin = measure.get::<[f64; 2]>(keys::O).map_or_else(|| Point::new(x0, y0), |[x, y]| Point::new(x, y));
            let stated = measure.get::<f64>(keys::CYX).filter(|conversion| conversion.is_normal() && conversion.is_sign_positive());
            Validated::from(horizontal)
                .map2(Validated::from(vertical.transpose()), |(horizontal, unit), vertical| {
                    (
                        horizontal,
                        match (vertical, stated) {
                            (None, _) => horizontal,
                            (Some((factor, _)), Some(conversion)) => factor * conversion,
                            (Some((factor, scale)), None) => factor * (scale / unit).get::<ratio::ratio>(),
                        },
                        unit,
                    )
                })
                .map3(
                    Validated::from(viewport.get::<object::String<'_>>(keys::NAME).map(text).transpose()),
                    Validated::from(measure.get::<object::String<'_>>(keys::R).map(text).transpose()),
                    |(horizontal, vertical, unit), name, ratio| Measure {
                        area: frame.transform_rect_bbox(Rect::new(x0, y0, x1, y1)),
                        model: Affine::scale_non_uniform((x1 - x0).signum() * horizontal, (y1 - y0).signum() * vertical).pre_translate(-origin.to_vec2()) * user,
                        unit,
                        name,
                        ratio,
                    },
                )
                .map_err(Subject::Page(index).located())
                .ok()
                .map_err(PdfError::Refused)
        })
        .collect::<Result<Vec<_>, _>>()
}

#[must_use]
pub fn locate(measures: &[Measure], point: Point) -> Option<&Measure> { measures.iter().rfind(|measure| measure.area.contains(point)) }

pub(crate) fn write<I>(structure: &mut lopdf::Document, pages: I, selected: Units) -> Result<(), PdfError>
where I: IntoIterator<Item: Borrow<Page>> {
    let (short, full) = (selected.abbreviation(), selected.singular());
    let measured = unit_length(full)?;
    let unit = match unit_length(short) {
        Ok(length) if length == measured => short,
        _ => full,
    };
    let formats = |label: &str, factor: f64| Object::from(vec![Object::from(dictionary! { keys::U => text_string(label), keys::C => factor })]);
    let area = formats(&format!("{unit}²"), 1.0);
    let numbers = |values: &[f64]| Object::from(values.iter().copied().map(Object::from).collect::<Vec<_>>());
    let ordered = |sign: f64, low: f64, high: f64| match sign {
        ..0.0 => [high, low],
        _ => [low, high],
    };
    let sheets = structure.page_iter().collect::<Vec<_>>();
    iter::zip(sheets, pages).try_for_each(|(id, page)| {
        let Page { size, unit: length, viewports, .. } = page.borrow();
        let user = Affine::FLIP_Y.then_translate(Vec2::new(0.0, size.height)).then_scale(length.get::<point_computer>());
        let scale = (**length / measured).get::<ratio::ratio>();
        let entries = viewports
            .iter()
            .map(|viewport| {
                let Viewport { boundary, scale: Scale { paper, model }, .. } = viewport;
                let placed = user * *pages::affine(viewport)?;
                let [xx, yx, xy, yy, _, _] = placed.inverse().as_coeffs();
                let (horizontal, vertical) = (xx.hypot(yx) * scale, xy.hypot(yy) * scale);
                let Rect { x0, y0, x1, y1 } = user.transform_rect_bbox(boundary.as_ref().map_or_else(|| size.to_rect(), Shape::bounding_box));
                let ([left, right], [bottom, top]) = (ordered(xx, x0, x1), ordered(yy, y0, y1));
                let origin = placed * Point::ORIGIN;
                let distinct = horizontal.total_cmp(&vertical).is_ne().then(|| [(keys::Y, formats(unit, vertical)), (keys::CYX, Object::from(1.0))]);
                Ok::<_, PdfError>(Object::from(dictionary! {
                    keys::BBOX => numbers(&[left, bottom, right, top]),
                    keys::MEASURE => iter::chain(
                        [
                            (keys::SUBTYPE, Object::Name(RECTILINEAR.to_vec())),
                            (keys::R, text_string(&format!("{paper}:{model}"))),
                            (keys::X, formats(unit, horizontal)),
                            (keys::D, formats(unit, 1.0)),
                            (keys::A, area.clone()),
                            (keys::O, numbers(&[origin.x, origin.y])),
                        ],
                        distinct.into_iter().flatten(),
                    )
                    .collect::<Dictionary>(),
                }))
            })
            .collect::<Result<Vec<_>, _>>()?;
        match entries {
            [] => Ok(()),
            entries => structure.get_dictionary_mut(id).map(|sheet| sheet.set(keys::VP, entries)).map_err(PdfError::from),
        }
    })
}

fn unit_length(label: &str) -> Result<Length, PdfError> {
    format!("1 {label}")
        .parse()
        .map_err(|(ParseQuantityError::NoSeparator | ParseQuantityError::ValueParseError | ParseQuantityError::UnknownUnit)| PdfError::Named { name: Arc::from(label), refusal: Refusal::Unit })
}
