use core::iter;
use std::sync::Arc;

use color::OpaqueColor;
use hayro_syntax::page::Page;
use image::DynamicImage;
use itertools::{Either, Itertools as _};
use kurbo::{Affine, BezPath, Cap, Join, PathEl, Point, Rect, Shape as _, Size};
use linesweeper::FillRule;
use pdf_oxide::elements::{LineCap, LineJoin, PathContent, PathOperation};
use pdf_oxide::ocr::{OcrEngine, OcrOutput};
use pdf_oxide::{PdfDocument, geometry, layout};
use rasm_drawing::pages::Layer;
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::{MiterLimit, Pen};
use rasm_drawing::{Color, Element, LineworkError, Path, Visibility};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use validated::Validated;

use crate::document::frame;
use crate::layers::{self, Group};
use crate::proofs::{self, Raster};
use crate::{Document, PageError, PdfError, Subject};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Paths {
    pub size: Size,
    pub elements: Vec<Element>,
    pub layers: Vec<Layer>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRAVERSAL]

pub fn extract<T, E, P>(document: &Document, pages: P, mut read: impl FnMut(&PdfDocument, usize) -> Result<T, E>) -> Result<Vec<T>, PdfError>
where
    P: IntoIterator<Item = usize>,
    PdfError: From<E>,
{
    page_results(document, pages, move |engine, index, _| read(engine, index).map_err(PdfError::from))?
        .map(|result| result.map_err(Into::into))
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(PdfError::Refused)
}

pub fn page_results<T, P, F>(document: &Document, pages: P, mut read: F) -> Result<impl Iterator<Item = Result<T, PageError>>, PdfError>
where
    P: IntoIterator<Item = usize>,
    F: FnMut(&PdfDocument, usize, &Page<'_>) -> Result<T, PdfError>,
{
    let engine = document.engine()?;
    Ok(pages.into_iter().map(move |index| document.page(index).and_then(|page| read(&engine, index, page)).map_err(|source| PageError { index, source })))
}

// --- [VECTOR_GRAPHICS]

pub fn paths<P>(document: &Document, pages: P, area: Option<Rect>, tolerance: StrictlyPositiveFinite) -> Result<Vec<Paths>, PdfError>
where P: IntoIterator<Item = usize> {
    let paint = |layout::Color { r, g, b }: layout::Color| Color::Srgb(OpaqueColor::new([r, g, b]));
    let painted = |path: &PathContent, frame: Affine, scale: f64| {
        let PathContent { operations, stroke_color, fill_color, stroke_width, line_cap, line_join, .. } = path;
        let cap = match line_cap {
            LineCap::Butt => Cap::Butt,
            LineCap::Round => Cap::Round,
            LineCap::Square => Cap::Square,
        };
        let join = match line_join {
            LineJoin::Miter => Join::Miter,
            LineJoin::Round => Join::Round,
            LineJoin::Bevel => Join::Bevel,
        };

        let user = |x: f32, y: f32| Point::new(f64::from(x), f64::from(y));
        let outline = operations
            .iter()
            .skip_while(|operation| !matches!(operation, PathOperation::MoveTo(..) | PathOperation::Rectangle(..)))
            .flat_map(|&operation| match operation {
                PathOperation::MoveTo(x, y) => Either::Left(iter::once(PathEl::MoveTo(user(x, y)))),
                PathOperation::LineTo(x, y) => Either::Left(iter::once(PathEl::LineTo(user(x, y)))),
                PathOperation::CurveTo(x1, y1, x2, y2, x3, y3) => Either::Left(iter::once(PathEl::CurveTo(user(x1, y1), user(x2, y2), user(x3, y3)))),
                PathOperation::Rectangle(x, y, width, height) => {
                    let (left, bottom) = (f64::from(x), f64::from(y));
                    Either::Right(Rect::new(left, bottom, left + f64::from(width), bottom + f64::from(height)).path_elements(0.0))
                }
                PathOperation::ClosePath => Either::Left(iter::once(PathEl::ClosePath)),
            })
            .map(|element| frame * element)
            .collect::<BezPath>();
        let outline = (!outline.elements().is_empty()).then_some(outline);

        let filled = outline
            .as_ref()
            .zip(fill_color.or_else(|| stroke_color.is_none().then(layout::Color::black)))
            .map(|(outline, color)| Validated::from(Region::new(outline, FillRule::NonZero, tolerance).map(|region| Element::Fill { region, color: paint(color), .. }).map_err(PdfError::from)));
        let stroked = outline.zip(*stroke_color).map(|(outline, color)| {
            let width = PositiveFinite::new(f64::from(*stroke_width) * scale).map_err(PdfError::Width);
            let centerline = Path::try_new(outline).map_err(|error| PdfError::from(LineworkError::from(error)));
            Validated::from(width).map2(Validated::from(centerline), |width, centerline| Element::Stroke {
                path: centerline,
                pen: Pen { width, color: paint(color), cap, join, miter_limit: const { MiterLimit::try_new(10.0).ok().unwrap() }, .. },
                linetype: None,
            })
        });
        iter::chain(filled, stroked)
    };

    let groups = layers::groups(document)?;
    page_results(document, pages, move |engine, index, page| {
        let (frame, size) = frame(page);
        let [horizontal, vertical, ..] = frame.as_coeffs();
        let scale = horizontal.hypot(vertical);
        let window = area.map(|area| {
            let Rect { x0, y0, x1, y1 } = frame.inverse().transform_rect_bbox(area);
            let [left, bottom, right, top] = [x0, y0, x1, y1].map(f64::cast::<f32>);
            geometry::Rect::from_points(left, bottom, right, top)
        });

        let drawn = |layer: &Arc<str>, members: &[&PathContent]| layered_elements(members, Subject::element(index, layer), |path| painted(path, frame, scale));
        let extracted = engine.extract_paths(index)?;
        let mut layered = extracted.iter().filter(|path| window.as_ref().is_none_or(|region| path.rendered_bbox().intersects(region))).into_group_map_by(|path| path.layer.as_deref());
        let outside = layered.remove(&None).unwrap_or_default();
        let declared = groups.iter().filter_map(|(_, group)| layered.remove(&Some(group.name.as_ref())).map(|members| (group.clone(), members))).collect::<Vec<_>>();
        let undeclared = layered
            .into_iter()
            .filter_map(|(name, members)| name.map(|name| (name, members)))
            .sorted_unstable_by_key(|&(name, _)| name)
            .map(|(name, members)| (Group { name: Arc::from(name), print: Visibility::Visible, view: Visibility::Visible }, members));
        let grouped = iter::chain(declared, undeclared)
            .map(|(Group { name, print, view }, members)| drawn(&name, &members).map(|elements| Layer { name, print, view, elements }))
            .collect::<Validated<Vec<_>, _>>();
        drawn(&Arc::default(), &outside).map2(grouped, |elements, layers| Paths { size, elements, layers }).ok().map_err(PdfError::Refused)
    })?
    .map(|result| result.map_err(Into::into))
    .collect::<Validated<Vec<_>, _>>()
    .ok()
    .map_err(PdfError::Refused)
}

fn layered_elements<'path, I>(members: &[&'path PathContent], locate: impl Fn(usize) -> Subject + Copy, painted: impl Fn(&'path PathContent) -> I) -> Validated<Vec<Element>, (Subject, PdfError)>
where I: IntoIterator<Item = Validated<Element, PdfError>> {
    members
        .iter()
        .enumerate()
        .flat_map(|(position, &path)| iter::zip(iter::repeat(position), painted(path)))
        .map(|(position, outcome)| outcome.map_err(|errors| locate(position).located()(errors)))
        .collect()
}

// --- [TEXT_RECOGNITION]

pub fn recognize(document: &Document, index: usize, engine: &OcrEngine, raster: &Raster, area: Option<Rect>) -> Result<OcrOutput, PdfError> {
    let (image, origin) = proofs::render_window(document, index, raster, area)?;
    match image.dimensions() {
        (0, _) | (_, 0) => Ok(OcrOutput { spans: Vec::new(), total_confidence: 0.0 }),
        _ => {
            let mut output = engine.ocr_image(&DynamicImage::ImageRgba8(image))?;
            let [left, top] = [origin.x, origin.y].map(f64::cast::<f32>);
            output.spans.iter_mut().for_each(|span| span.polygon = span.polygon.map(|[x, y]| [x + left, y + top]));
            Ok(output)
        }
    }
}
