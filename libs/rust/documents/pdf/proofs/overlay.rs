use core::{array, iter};

use color::{OpaqueColor, Srgb};
use hayro_syntax::page::Page;
use krilla::SerializeSettings;
use krilla::blend::BlendMode;
use krilla::color::rgb;
use krilla::configure::{ConfigurationBuilder, PdfVersion};
use krilla::geom::{self, PathBuilder, Transform};
use krilla::mask::{Mask, MaskType};
use krilla::page::PageSettings;
use krilla::paint::{Fill, FillRule, Paint};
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
    pub(super) fn pages<'document>(self, sources: [&'document Document; 2]) -> Result<[(&'document Page<'document>, Affine, Rect); 2], PdfError> {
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
            Some((Affine::new([real, imaginary, -imaginary, real, 0., 0.]) * Affine::translate(-source.to_vec2())).then_translate(target.to_vec2()))
        }
        [first, ..] => fitted(points, first),
    }?;
    rasm_drawing::Placement::try_new(transform).ok().map(rasm_drawing::Placement::into_inner)
}

fn fitted(points: &[[Point; 2]], [first_source, first_target]: [Point; 2]) -> Option<Affine> {
    let relative = points.iter().map(|&[source, target]| (source - first_source, target - first_target));
    let count = points.len() as f64;
    let source_mean = relative.clone().map(|(source, _)| source / count).sum::<Vec2>();
    let target_mean = relative.clone().map(|(_, target)| target / count).sum::<Vec2>();
    let centered = relative.map(|(source, target)| (source - source_mean, target - target_mean));
    let (source_scale, target_scale) = centered.clone().fold((0_f64, 0_f64), |(a, b), (source, target)| (
        a.max(source.x.abs()).max(source.y.abs()), b.max(target.x.abs()).max(target.y.abs())
    ));
    let ([xx, xy, yy], [u, v]) = centered
        .map(|(source, target)| (source / source_scale, target / target_scale))
        .fold(([0.; 3], [Vec2::ZERO; 2]), |([xx, xy, yy], [u, v]), (source, target)| (
            [source.x.mul_add(source.x, xx), source.x.mul_add(source.y, xy), source.y.mul_add(source.y, yy)],
            [u + target * source.x, v + target * source.y],
        ));
    let gram = Affine::new([xx, xy, xy, yy, 0., 0.]);
    let covariance = Affine::new([u.x, u.y, v.x, v.y, 0., 0.]);
    (gram.determinant() > f64::EPSILON * (xx + yy).powi(2) && covariance.determinant().abs() > f64::EPSILON * (u.hypot2() + v.hypot2())).then(|| {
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
    let sheet = |registration: Registration| {
        let pages = registration.pages(sources)?;
        let window = area(registration.window(pages.map(|(_, _, bounds)| bounds))?)?;
        Ok((registration, pages.map(|(page, _, _)| frame(page).1), window))
    };
    match appearance {
        Overlay::Tinted(colors) => tinted(sources, iter::once(first).chain(registrations).map(sheet), colors),
        Overlay::Layers(groups) => {
            let layout = |registration| {
                let (registration, _, window) = sheet(registration)?;
                let placements = array::from_fn::<_, 2, _>(|part| Placement {
                    source: (sources[part], registration.pages[part]),
                    transform: registration.transforms[part].then_translate(-window.origin().to_vec2()),
                    clip: registration.area.map(|_| window.size().to_rect()),
                    ..
                });
                Ok::<_, PdfError>(Sheet { size: window.size(), placements: Vec::from(placements), intent: Intent::Omit, .. })
            };
            let layouts = NEVec::from((layout(first)?, registrations.map(layout).collect::<Result<_, _>>()?));
            let (mut output, sheets) = imposed(&layouts)?;
            output.version = output.version.as_str().max("1.5").to_owned();
            layers::bind(&mut output, &sheets, &vec![groups.into_iter().map(|group| (group, 1)).collect::<Vec<_>>(); sheets.len()], None)?;
            Document::from_structure(output)
        }
    }
}

fn tinted(
    sources: [&Document; 2],
    sheets: impl Iterator<Item = Result<(Registration, [Size; 2], Rect), PdfError>>,
    colors: [OpaqueColor<Srgb>; 2],
) -> Result<Document, PdfError> {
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
    sheets.enumerate().map(|(sheet_index, sheet)| {
        let result = sheet.and_then(|(registration, sizes, window)| {
            let paper = extent(window.size())?;
            let layers = [0, 1].try_map(|part| {
                let size = extent(sizes[part])?;
                let transform = registration.transforms[part].then_translate(-window.origin().to_vec2());
                let coeffs = transform.as_coeffs().map(f64::cast::<f32>);
                rasm_drawing::Placement::try_new(Affine::new(coeffs.map(f64::from)))?;
                let [a, b, c, d, x, y] = coeffs;
                let path = geom::Rect::from_xywh(0., 0., size.width(), size.height()).and_then(|rect| {
                    let mut builder = PathBuilder::new();
                    builder.push_rect(rect);
                    builder.finish()
                }).ok_or_else(|| PdfError::Area(sizes[part].to_rect()))?;
                Ok::<_, PdfError>((size, path, Transform::from_row(a, b, c, d, x, y)))
            })?;
            let mut sheet = output.start_page_with(PageSettings::new(paper));
            let mut surface = sheet.surface();
            surface.push_blend_mode(BlendMode::Multiply);
            layers.into_iter().zip(registration.pages).zip(embedded.iter().zip(colors)).for_each(|(((size, path, transform), index), (document, color))| {
                let fill = |paint: Paint| Some(Fill { paint, ..Fill::default() });
                let mask = {
                    let mut builder = surface.stream_builder();
                    let mut mask = builder.surface();
                    mask.set_fill(fill(rgb::Color::white().into()));
                    mask.draw_path(&path);
                    mask.push_clip_path(&path, &FillRule::NonZero);
                    mask.draw_pdf_page(document, size, index);
                    mask.push_blend_mode(BlendMode::Difference);
                    mask.draw_path(&path);
                    mask.pop();
                    mask.pop();
                    mask.finish();
                    Mask::new(builder.finish(), MaskType::Luminosity)
                };
                surface.push_transform(&transform);
                surface.push_mask(mask);
                surface.set_fill(fill(color.into()));
                surface.draw_path(&path);
                surface.pop();
                surface.pop();
            });
            surface.pop();
            Ok(())
        });
        match result {
            Err(PdfError::Refused(errors)) => Validated::Fail(errors),
            result => Validated::from(result.map_err(|error| (Subject::Page(sheet_index), error))),
        }
    }).collect::<Validated<(), _>>().ok()?;
    Document::new(output.finish()?, None)
}
