use core::iter;

use color::{OpaqueColor, Srgb};
use hayro_syntax::page::Page;
use krilla::SerializeSettings;
use krilla::blend::BlendMode;
use krilla::color::rgb;
use krilla::configure::{ConfigurationBuilder, PdfVersion};
use krilla::geom::{self, Path, PathBuilder, Transform};
use krilla::mask::{Mask, MaskType};
use krilla::page::PageSettings;
use krilla::paint::{Fill, FillRule};
use krilla::pdf::PdfDocument;
use krilla::surface::Surface;
use kurbo::{Affine, Point, Rect, Size};
use nonempty_collections::NEVec;
use validated::Validated;

use super::visible;
use crate::authoring::extent;
use crate::document::frame;
use crate::layers::{self, Group};
use crate::measurement::fit;
use crate::placement::{Placement, area};
use crate::prepress::{Intent, Sheet, imposed};
use crate::{Document, PdfError, Subject};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Registration {
    pub pages: [usize; 2],
    pub transforms: [Affine; 2] = [Affine::IDENTITY; 2],
    pub area: Option<Rect> = None,
}

impl Registration {
    pub(super) fn resolve(self, sources: [&Document; 2]) -> Result<([Frame<'_>; 2], Rect), PdfError> {
        let [first, second] = [0, 1].map(|part| {
            let resolved = sources[part].page(self.pages[part]).and_then(|page| {
                let (display, size) = frame(page);
                let transform = *rasm_drawing::Placement::try_new(self.transforms[part])?;
                let placement = *rasm_drawing::Placement::try_new(transform * display)?;
                let bounds = area(transform.transform_rect_bbox(size.to_rect()))?;
                Ok(Frame { page, placement, bounds, size })
            });
            Validated::from(resolved).map_err(Subject::Part(part).located())
        });
        let frames = first.map2(second, |before, after| [before, after]).ok()?;
        let window = visible(frames[0].bounds.union(frames[1].bounds), self.area)?;
        Ok((frames, window))
    }
}

#[derive(Clone, Copy)]
pub(super) struct Frame<'document> {
    pub(super) page: &'document Page<'document>,
    pub(super) placement: Affine,
    pub(super) bounds: Rect,
    size: Size,
}

#[derive(Debug, Clone)]
pub enum Overlay {
    Tinted([OpaqueColor<Srgb>; 2]),
    Layers([Group; 2]),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ALIGNMENT]

#[must_use]
pub fn align_points(points: &[[Point; 2]]) -> Option<Affine> {
    points.iter().flatten().all(|point| point.is_finite()).then_some(())?;
    let transform = match *points {
        [] => None,
        [[source, target]] => Some(Affine::translate(target - source)),
        [[source, target], [second_source, second_target]] => {
            let direction = second_source - source;
            let length = direction.hypot();
            let target_direction = (second_target - target) / length;
            let x = direction / length;
            let [real, imaginary] = [x.dot(target_direction), x.cross(target_direction)];
            Some(Affine::new([real, imaginary, -imaginary, real, 0.0, 0.0]).pre_translate(-source.to_vec2()).then_translate(target.to_vec2()))
        }
        _ => fit(&points.iter().copied().map(Into::into), |upper, linear| {
            let covariance = upper.tr_mul(&(upper * linear));
            upper.determinant().abs() > f64::EPSILON.sqrt() * upper.norm_squared() && covariance.determinant().abs() > f64::EPSILON * covariance.norm_squared()
        }),
    }?;
    match rasm_drawing::Placement::try_new(transform) {
        Ok(placement) => Some(placement.into_inner()),
        Err(_) => None,
    }
}

pub fn align_regions([source, target]: [Rect; 2]) -> Result<Affine, PdfError> {
    let transform = Affine::map_unit_square(area(target)?) * Affine::map_unit_square(area(source)?).inverse();
    Ok(rasm_drawing::Placement::try_new(transform)?.into_inner())
}

// --- [WRITING]

pub fn overlay(sources: [&Document; 2], registrations: impl IntoIterator<Item = Registration>, appearance: Overlay) -> Result<Document, PdfError> {
    let mut registrations = registrations.into_iter().peekable();
    registrations.peek().ok_or(PdfError::NoPagePairs)?;
    let sheets = registrations.map(|registration| {
        let (frames, window) = registration.resolve(sources)?;
        let size = area(window)?.size();
        let transforms = registration.transforms.map(|transform| transform.then_translate(-window.origin().to_vec2()));
        Ok((Registration { transforms, ..registration }, frames.map(|frame| frame.size), size))
    });
    match appearance {
        Overlay::Tinted(colors) => tinted(sources, sheets, colors),
        Overlay::Layers(groups) => layered(sources, sheets, groups),
    }
}

fn layered(sources: [&Document; 2], sheets: impl Iterator<Item = Result<(Registration, [Size; 2], Size), PdfError>>, groups: [Group; 2]) -> Result<Document, PdfError> {
    let layouts = sheets
        .map(|sheet| {
            let (registration, _, size) = sheet?;
            let placements =
                [0, 1].map(|part| Placement { source: (sources[part], registration.pages[part]), transform: registration.transforms[part], clip: registration.area.map(|_| size.to_rect()), .. });
            Ok(Sheet { size, placements: placements.into(), intent: Intent::Omit, .. })
        })
        .collect::<Result<Vec<_>, PdfError>>()?;
    let (mut output, page_ids) = imposed(&NEVec::try_from_vec(layouts).ok_or(PdfError::NoPagePairs)?)?;
    output.version = output.version.as_str().max("1.5").to_owned();
    let groups = Vec::from(groups.map(|group| (group, 1)));
    layers::bind(&mut output, &page_ids, &vec![groups; page_ids.len()], None)?;
    Document::from_structure(output)
}

fn tinted(sources: [&Document; 2], sheets: impl Iterator<Item = Result<(Registration, [Size; 2], Size), PdfError>>, colors: [OpaqueColor<Srgb>; 2]) -> Result<Document, PdfError> {
    let version = match sources.map(|document| document.as_ref().version()).into_iter().max() {
        Some(hayro_syntax::PdfVersion::Pdf20) => PdfVersion::Pdf20,
        _ => PdfVersion::default(),
    };
    let configuration = ConfigurationBuilder::new().with_version(version).finish().map_err(PdfError::Configuration)?;
    let mut output = krilla::Document::new_with(SerializeSettings { configuration, enable_tagging: false, ..SerializeSettings::default() });
    let [before, after] = [0, 1].map(|part| Validated::from(sources[part].embedded()).map_err(Subject::Part(part).located()));
    let embedded = before.map2(after, |first, second| [first, second]).ok()?;
    let colors = colors.map(|color| {
        let [red, green, blue, _] = color.to_rgba8().to_u8_array();
        rgb::Color::new(red, green, blue)
    });
    let inks = [0, 1].map(|part| (&embedded[part], colors[part]));
    sheets
        .enumerate()
        .map(|(sheet_index, request)| request.and_then(|sheet| tint_sheet(&mut output, sheet, inks)).map_err(|error| (Subject::Page(sheet_index), error)))
        .collect::<Validated<(), _>>()
        .ok()?;
    Document::new(output.finish()?, None)
}

fn tint_sheet(output: &mut krilla::Document, (registration, sizes, sheet): (Registration, [Size; 2], Size), inks: [(&PdfDocument, rgb::Color); 2]) -> Result<(), PdfError> {
    let frames = [0, 1].try_map(|part| {
        let size = extent(sizes[part])?;
        let coefficients = registration.transforms[part].as_coeffs().map(f64::cast::<f32>);
        rasm_drawing::Placement::try_new(Affine::new(coefficients.map(f64::from)))?;
        let [xx, yx, xy, yy, tx, ty] = coefficients;
        let invalid = || PdfError::Area(sizes[part].to_rect());
        let mut path = PathBuilder::new();
        path.push_rect(geom::Rect::from_xywh(0.0, 0.0, size.width(), size.height()).ok_or_else(invalid)?);
        Ok::<_, PdfError>((size, path.finish().ok_or_else(invalid)?, Transform::from_row(xx, yx, xy, yy, tx, ty)))
    })?;
    let mut page = output.start_page_with(PageSettings::new(extent(sheet)?));
    let mut surface = page.surface();
    surface.push_blend_mode(BlendMode::Multiply);
    iter::zip(frames, iter::zip(registration.pages, inks)).for_each(|((size, path, transform), (index, (document, color)))| {
        surface.push_transform(&transform);
        draw_tint(&mut surface, (document, index), size, &path, color);
        surface.pop();
    });
    surface.pop();
    Ok(())
}

fn draw_tint(surface: &mut Surface<'_>, (document, index): (&PdfDocument, usize), size: geom::Size, path: &Path, tint: rgb::Color) {
    let fill = |color: rgb::Color| Some(Fill { paint: color.into(), ..Fill::default() });
    let mut builder = surface.stream_builder();
    let mut mask = builder.surface();
    mask.set_fill(fill(rgb::Color::white()));
    mask.draw_path(path);
    mask.push_clip_path(path, &FillRule::NonZero);
    mask.draw_pdf_page(document, size, index);
    mask.push_blend_mode(BlendMode::Difference);
    mask.draw_path(path);
    mask.pop();
    mask.pop();
    mask.finish();
    let luminosity = Mask::new(builder.finish(), MaskType::Luminosity);
    surface.push_mask(luminosity);
    surface.set_fill(fill(tint));
    surface.draw_path(path);
    surface.pop();
}
