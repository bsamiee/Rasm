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
use kurbo::{Affine, Point, Rect, Size, Vec2};
use nonempty_collections::NEVec;
use validated::Validated;

use super::visible;
use crate::authoring::extent;
use crate::document::frame;
use crate::layers::{self, Group};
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
    pub(super) fn pages(self, sources: [&Document; 2]) -> Result<[(&Page<'_>, Affine, Rect); 2], PdfError> {
        let [first, second] = [0, 1].map(|part| {
            let resolved = sources[part].page(self.pages[part]).and_then(|page| {
                let (display, size) = frame(page);
                let transform = *rasm_drawing::Placement::try_new(self.transforms[part])?;
                let placement = *rasm_drawing::Placement::try_new(transform * display)?;
                let bounds = area(transform.transform_rect_bbox(size.to_rect()))?;
                Ok((page, placement, bounds))
            });
            Validated::from(resolved).map_err(Subject::Part(part).located())
        });
        first.map2(second, |before, after| [before, after]).ok().map_err(PdfError::from)
    }

    pub(super) fn window(self, [before, after]: [Rect; 2]) -> Result<Rect, PdfError> { visible(before.union(after), self.area) }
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
            Some((Affine::new([real, imaginary, -imaginary, real, 0.0, 0.0]) * Affine::translate(-source.to_vec2())).then_translate(target.to_vec2()))
        }
        [first, ..] => fitted(points, first),
    }?;
    match rasm_drawing::Placement::try_new(transform) {
        Ok(placement) => Some(placement.into_inner()),
        Err(_) => None,
    }
}

fn fitted(points: &[[Point; 2]], [first_source, first_target]: [Point; 2]) -> Option<Affine> {
    let relative = points.iter().map(|&[source, target]| (source - first_source, target - first_target));
    let count = points.len() as f64;
    let source_mean = relative.clone().map(|(source, _)| source / count).sum::<Vec2>();
    let target_mean = relative.clone().map(|(_, target)| target / count).sum::<Vec2>();
    let centered = relative.map(|(source, target)| (source - source_mean, target - target_mean));
    let (source_scale, target_scale) = centered
        .clone()
        .fold((0.0_f64, 0.0_f64), |(prior_source, prior_target), (source, target)| (prior_source.max(source.x.abs()).max(source.y.abs()), prior_target.max(target.x.abs()).max(target.y.abs())));
    let ([xx, xy, yy], [horizontal, vertical]) =
        centered.map(|(source, target)| (source / source_scale, target / target_scale)).fold(([0.0; 3], [Vec2::ZERO; 2]), |([xx, xy, yy], [horizontal, vertical]), (source, target)| {
            ([source.x.mul_add(source.x, xx), source.x.mul_add(source.y, xy), source.y.mul_add(source.y, yy)], [horizontal + target * source.x, vertical + target * source.y])
        });
    let gram = Affine::new([xx, xy, xy, yy, 0.0, 0.0]);
    let covariance = Affine::new([horizontal.x, horizontal.y, vertical.x, vertical.y, 0.0, 0.0]);
    (gram.determinant() > f64::EPSILON * (xx + yy).powi(2) && covariance.determinant().abs() > f64::EPSILON * (horizontal.hypot2() + vertical.hypot2())).then(|| {
        let linear = (covariance * gram.inverse()).then_scale(target_scale / source_scale);
        let origin = (first_target + target_mean) - linear * (first_source + source_mean);
        linear.then_translate(origin)
    })
}

pub fn align_regions([source, target]: [Rect; 2]) -> Result<Affine, PdfError> {
    let transform = Affine::map_unit_square(area(target)?) * Affine::map_unit_square(area(source)?).inverse();
    Ok(rasm_drawing::Placement::try_new(transform)?.into_inner())
}

// --- [WRITING]

pub fn overlay(sources: [&Document; 2], registrations: impl IntoIterator<Item = Registration>, appearance: Overlay) -> Result<Document, PdfError> {
    let mut registrations = registrations.into_iter();
    let first = registrations.next().ok_or(PdfError::NoPagePairs)?;
    let sheets = iter::chain([first], registrations).map(|registration| {
        let pages = registration.pages(sources)?;
        let window = area(registration.window(pages.map(|(_, _, bounds)| bounds))?)?;
        Ok((registration, pages.map(|(page, ..)| frame(page).1), window))
    });
    match appearance {
        Overlay::Tinted(colors) => tinted(sources, sheets, colors),
        Overlay::Layers(groups) => layered(sources, sheets, groups),
    }
}

fn layered(sources: [&Document; 2], sheets: impl Iterator<Item = Result<(Registration, [Size; 2], Rect), PdfError>>, groups: [Group; 2]) -> Result<Document, PdfError> {
    let layouts = sheets
        .map(|sheet| {
            let (registration, _, window) = sheet?;
            let placements = [0, 1].map(|part| Placement {
                source: (sources[part], registration.pages[part]),
                transform: registration.transforms[part].then_translate(-window.origin().to_vec2()),
                clip: registration.area.map(|_| window.size().to_rect()),
                ..
            });
            Ok(Sheet { size: window.size(), placements: placements.into(), intent: Intent::Omit, .. })
        })
        .collect::<Result<Vec<_>, PdfError>>()?;
    let (mut output, page_ids) = imposed(&NEVec::try_from_vec(layouts).ok_or(PdfError::NoPagePairs)?)?;
    output.version = output.version.as_str().max("1.5").to_owned();
    let groups = Vec::from(groups.map(|group| (group, 1)));
    layers::bind(&mut output, &page_ids, &vec![groups; page_ids.len()], None)?;
    Document::from_structure(output)
}

fn tinted(sources: [&Document; 2], sheets: impl Iterator<Item = Result<(Registration, [Size; 2], Rect), PdfError>>, colors: [OpaqueColor<Srgb>; 2]) -> Result<Document, PdfError> {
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

fn tint_sheet(output: &mut krilla::Document, (registration, sizes, window): (Registration, [Size; 2], Rect), inks: [(&PdfDocument, rgb::Color); 2]) -> Result<(), PdfError> {
    let frames = [0, 1].try_map(|part| {
        let size = extent(sizes[part])?;
        let transform = registration.transforms[part].then_translate(-window.origin().to_vec2());
        let coefficients = transform.as_coeffs().map(f64::cast::<f32>);
        rasm_drawing::Placement::try_new(Affine::new(coefficients.map(f64::from)))?;
        let [xx, yx, xy, yy, tx, ty] = coefficients;
        Ok::<_, PdfError>((size, frame_path(sizes[part], size)?, Transform::from_row(xx, yx, xy, yy, tx, ty)))
    })?;
    let mut page = output.start_page_with(PageSettings::new(extent(window.size())?));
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

fn frame_path(size: Size, native: geom::Size) -> Result<Path, PdfError> {
    let rect = geom::Rect::from_xywh(0.0, 0.0, native.width(), native.height()).ok_or_else(|| PdfError::Area(size.to_rect()))?;
    let mut path = PathBuilder::new();
    path.push_rect(rect);
    path.finish().ok_or_else(|| PdfError::Area(size.to_rect()))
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
