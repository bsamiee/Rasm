use core::borrow::Borrow;

use color::{OpaqueColor, Srgb};
use itertools::Itertools as _;
use krilla::image::Image;
use krilla::page::PageSettings;
use kurbo::{Affine, Rect};
use pdf_oxide::annotation_types::AnnotationSubtype;
use pdf_oxide::redaction::{DEFAULT_EDGE_PADDING, RedactionOptions, RedactionRegion, RedactionReport};
use validated::Validated;

use crate::authoring::extent;
use crate::placement::area;
use crate::proofs::{Raster, Rasterized, Renderer};
use crate::{Document, PdfError, Subject, frame};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Redaction {
    pub page: usize,
    pub area: Rect,
    pub fill: Option<OpaqueColor<Srgb>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn apply(document: &Document, redactions: impl IntoIterator<Item: Borrow<Redaction>>, options: RedactionOptions) -> Result<(Document, RedactionReport), PdfError> {
    let selected = regions(document, redactions)?;
    document.edit(|editor| {
        selected.into_iter().try_for_each(|(page, region)| editor.add_redaction(page, region.bbox, region.fill))?;
        editor.apply_redactions_destructive(options)
    })
}

pub fn image_only(document: &Document, redactions: impl IntoIterator<Item: Borrow<Redaction>>, raster: &Raster) -> Result<Document, PdfError> {
    let mut selected = regions(document, redactions)?.into_iter().into_group_map();
    let mut renderer = Renderer::new(document, raster)?;
    let engine = document.engine()?;
    let mut output = krilla::Document::new();
    (0..document.page_count()).try_for_each(|index| {
        let (display, size) = frame(document.page(index)?);
        let paper = extent(size)?;
        let mut rendered = renderer.render(index, None)?;
        let transform = rendered.pixels_to_page.inverse() * display;
        let pending = engine.get_annotations(index)?;
        pending.into_iter().filter(|annotation| annotation.subtype_enum == AnnotationSubtype::Redact).try_for_each(|annotation| {
            let [left, bottom, right, top] = annotation.rect.ok_or_else(|| pdf_oxide::Error::InvalidPdf("redaction has no rectangle".to_owned()))?;
            let region = region(area(Rect::new(left, bottom, right, top).abs())?, None);
            erase(&mut rendered, transform, region)
        })?;
        selected.remove(&index).into_iter().flatten().try_for_each(|region| erase(&mut rendered, transform, region))?;
        let (width, height) = rendered.image.dimensions();
        let image = Image::from_rgba8(rendered.image.into_raw(), width, height);
        output.start_page_with(PageSettings::new(paper)).surface().draw_image(image, paper);
        Ok::<_, PdfError>(())
    })?;
    document.sealed(output.finish()?)
}

fn regions(document: &Document, redactions: impl IntoIterator<Item: Borrow<Redaction>>) -> Result<Vec<(usize, RedactionRegion)>, PdfError> {
    redactions.into_iter().map(|redaction| {
        let &Redaction { page, area: bounds, fill } = redaction.borrow();
        document.page(page).and_then(|sheet| {
            let placed = frame(sheet).0.inverse().transform_rect_bbox(area(bounds)?);
            Ok((page, region(placed, fill)))
        }).map_err(|error| (Subject::Page(page), error))
    }).collect::<Validated<Vec<_>, _>>().ok().map_err(PdfError::Refused)
}

fn region(Rect { x0, y0, x1, y1 }: Rect, fill: Option<OpaqueColor<Srgb>>) -> RedactionRegion {
    let [x0, y0, x1, y1] = [x0, y0, x1, y1].map(f64::cast::<f32>);
    RedactionRegion::from_rect(x0, y0, x1, y1, fill.map(|color| color.components))
}

fn erase(rendered: &mut Rasterized, transform: Affine, region: RedactionRegion) -> Result<(), PdfError> {
    let image = &mut rendered.image;
    let padded = region.padded_rect(DEFAULT_EDGE_PADDING);
    let bounds = Rect::new(0., 0., f64::from(image.width()), f64::from(image.height()));
    let placed = Rect::new(padded.x.into(), padded.y.into(), (padded.x + padded.width).into(), (padded.y + padded.height).into());
    let clipped = area(transform.transform_rect_bbox(area(placed)?).expand().intersect(bounds))?;
    let [x0, y0, x1, y1] = [clipped.x0, clipped.y0, clipped.x1, clipped.y1].map(f64::to_int_saturating::<usize>);
    let fill = OpaqueColor::<Srgb>::new(region.fill.unwrap_or_else(|| RedactionOptions::default().default_fill)).to_rgba8().to_u8_array();
    let stride = image.sample_layout().height_stride;
    image.as_flat_samples_mut().samples.chunks_exact_mut(stride).take(y1).skip(y0).for_each(|row| row.as_chunks_mut::<4>().0[x0..x1].fill(fill));
    Ok(())
}
