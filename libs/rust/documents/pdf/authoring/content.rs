use core::iter;
use std::collections::hash_map::Entry;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use fast_image_resize::Resizer;
use fontdb::{Database, Family, Source};
use hayro_syntax::LoadPdfError;
use krilla::Data;
use krilla::color::separation::{self, SeparationColorant, SeparationSpace};
use krilla::color::{self, cmyk, rgb};
use krilla::geom::{self, PathBuilder, Transform};
use krilla::image::Image;
use krilla::num::NormalizedF32;
use krilla::paint::{Fill, FillRule, LineCap, LineJoin, Paint, Stroke, StrokeDash};
use krilla::pdf::{Pdf, PdfDocument};
use krilla::surface::Surface;
use krilla::text::{Font, GlyphId, KrillaGlyph, Tag};
use krilla_svg::{SurfaceExt as _, SvgSettings};
use kurbo::{Affine, Cap, Join, PathEl, Rect, Shape as _, Size};
use linebender_resource_handle::Blob;
use linesweeper::BinaryOp;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use parlance::GenericFamily;
use rasm_drafting::DraftingError;
use rasm_drafting::text::Typesetter;
use rasm_drawing::regions::{Region, boolean};
use rasm_drawing::strokes::Pen;
use rasm_drawing::text::GlyphRun;
use rasm_drawing::{Color, Content, Element, Placement, Side, hatches, strokes};
use smallvec::SmallVec;
use strict_num::NormalizedF64;
use usvg::Tree;
use validated::Validated;

use super::rasters::{self, Raster};
use super::{Options, extent};
use crate::document::per_point;
use crate::{PdfError, Subject};

// --- [TYPES] ---------------------------------------------------------------------------

struct Asset<T>(HashMap<usize, (Arc<[u8]>, T)>);

impl<T> Asset<T> {
    fn get(&mut self, bytes: &Arc<[u8]>, decode: impl FnOnce(&Arc<[u8]>) -> Result<T, PdfError>) -> Result<&mut T, PdfError> {
        Ok(&mut match self.0.entry(Arc::as_ptr(bytes).cast::<u8>().addr()) {
            Entry::Occupied(held) => held.into_mut(),
            Entry::Vacant(vacant) => vacant.insert((bytes.clone(), decode(bytes)?)),
        }
        .1)
    }
}

pub(super) struct Drawing<'options> {
    options: &'options Options,

    trees: Asset<Tree>,
    rasters: Asset<(Raster, HashMap<(u32, u32), Image>)>,
    documents: Asset<(PdfDocument, usize)>,
    faces: HashMap<(u64, u32, SmallVec<[(Tag, u32); 4]>), Option<Font>>,

    typesetter: Option<Typesetter>,
    positioned: Vec<KrillaGlyph>,
    resizer: Resizer,
}

impl<'options> Drawing<'options> {
    pub(super) fn new(options: &'options Options) -> Self {
        Self {
            options,
            trees: Asset(HashMap::new()),
            rasters: Asset(HashMap::new()),
            documents: Asset(HashMap::new()),
            faces: HashMap::new(),
            typesetter: None,
            positioned: Vec::new(),
            resizer: Resizer::new(),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[stacksafe::stacksafe]
pub(super) fn draw(
    surface: &mut Surface<'_>,
    elements: &[Element],
    (sheet, boundary): (Rect, Option<&Region>),
    drawing: &mut Drawing<'_>,
    subjects: &dyn Fn(usize) -> Subject,
) -> Validated<bool, (Subject, PdfError)> {
    let tolerance = drawing.options.tolerance;
    let outlined = |region: &Region| path(region.path_elements(tolerance.get()));
    let mut paint_all = |canvas: &mut Surface<'_>| {
        elements.iter().enumerate().fold(Validated::Good(false), |prior, (index, element)| {
            let subject = || subjects(index);
            let located = |outcome: Result<bool, PdfError>| Validated::from(outcome.map_err(|error| (subject(), error)));
            let marked = match element {
                Element::Stroke { path: centerline, pen, linetype: None } => Validated::Good(stroked(canvas, centerline.iter(), pen, None)),
                Element::Stroke { path: centerline, pen, linetype: Some(linetype) } => {
                    let brushes = strokes::phases(centerline, linetype, tolerance).map(|(piece, offset, dashes)| {
                        let period = dashes.iter().sum::<f64>();
                        let dash = StrokeDash { array: dashes.iter().map(|length| length.cast::<f32>()).collect(), offset: offset.rem_euclid(period).cast::<f32>() };
                        stroked(canvas, piece.iter().copied(), pen, Some(dash))
                    });
                    Validated::Good(brushes.fold(false, |painted, brush| painted | brush))
                }
                Element::Fill { region, color, opacity } => Validated::Good(outlined(region).is_some_and(|outline| {
                    canvas.set_stroke(None);
                    canvas.set_fill(Some(fill(color, *opacity, FillRule::EvenOdd)));
                    canvas.draw_path(&outline);
                    true
                })),
                Element::Hatch { region, pattern, placement, pen } => match hatches::expand(region, pattern, *placement, tolerance) {
                    Ok(lines) => clipped(canvas, outlined(region), |group| Validated::Good(stroked(group, lines.iter(), pen, None))),
                    Err(errors) => Validated::Fail(subject().located()(errors)),
                },
                Element::Text { text, .. } if text.content.is_empty() => Validated::Good(false),
                Element::Text { text, color, opacity } => {
                    let owner = match &mut drawing.typesetter {
                        Some(owner) => Ok(owner),
                        slot @ None => typesetter(drawing.options.fonts.as_deref()).map(|owner| slot.insert(owner)),
                    };
                    match owner.and_then(|owner| owner.typeset(text)) {
                        Ok(block) => block.runs.iter().fold(Validated::Good(false), |seen, run| seen.map2(located(glyphs(canvas, run, color, *opacity, drawing)), |painted, next| painted || next)),
                        Err(errors) => Validated::Fail(errors.into_nonempty_iter().map(|source| (subject(), PdfError::Typesetting { text: text.content.clone(), source })).collect()),
                    }
                }
                Element::Glyphs { run, color, opacity } => located(glyphs(canvas, run, color, *opacity, drawing)),
                Element::Placed { content, placement, opacity } => located(placed(canvas, content, *placement, *opacity, drawing).map(|()| true)),
                Element::Clip { region, keep, elements: grouped } => {
                    let mask = match keep {
                        Side::Inside => Ok(outlined(region)),
                        Side::Outside if sheet.contains_rect(region.bounding_box()) => Ok(path(iter::chain(sheet.path_elements(tolerance.get()), region.path_elements(tolerance.get())))),
                        Side::Outside => Region::new(sheet, linesweeper::FillRule::NonZero, tolerance)
                            .and_then(|bounds| boolean(&bounds, [region], BinaryOp::Difference, tolerance))
                            .map(|difference| outlined(&difference)),
                    };
                    match mask {
                        Ok(mask) => clipped(canvas, mask, |inside| draw(inside, grouped, (sheet, None), drawing, &|_| subject())),
                        Err(error) => located(Err(error.into())),
                    }
                }
            };
            prior.map2(marked, |prior, marked| prior || marked)
        })
    };
    match boundary {
        None => paint_all(surface),
        Some(region) => clipped(surface, outlined(region), paint_all),
    }
}

// --- [PATHS]

fn path(elements: impl IntoIterator<Item = PathEl>) -> Option<geom::Path> {
    let mut builder = PathBuilder::new();
    let coordinates = |point: kurbo::Point| (point.x.cast::<f32>(), point.y.cast::<f32>());
    elements.into_iter().for_each(|element| match element {
        PathEl::MoveTo(point) => {
            let (x, y) = coordinates(point);
            builder.move_to(x, y);
        }
        PathEl::LineTo(point) => {
            let (x, y) = coordinates(point);
            builder.line_to(x, y);
        }
        PathEl::QuadTo(control, point) => {
            let ((x0, y0), (x, y)) = (coordinates(control), coordinates(point));
            builder.quad_to(x0, y0, x, y);
        }
        PathEl::CurveTo(first, second, point) => {
            let ((x0, y0), (x1, y1), (x, y)) = (coordinates(first), coordinates(second), coordinates(point));
            builder.cubic_to(x0, y0, x1, y1, x, y);
        }
        PathEl::ClosePath => builder.close(),
    });
    builder.finish()
}

fn stroked(surface: &mut Surface<'_>, elements: impl IntoIterator<Item = PathEl>, pen: &Pen, dash: Option<StrokeDash>) -> bool {
    path(elements).is_some_and(|outline| {
        surface.set_fill(None);
        surface.set_stroke(Some(Stroke {
            paint: paint(&pen.color),
            width: pen.width.get().cast::<f32>(),
            miter_limit: pen.miter_limit.into_inner().cast::<f32>(),
            line_cap: match pen.cap {
                Cap::Butt => LineCap::Butt,
                Cap::Round => LineCap::Round,
                Cap::Square => LineCap::Square,
            },
            line_join: match pen.join {
                Join::Miter => LineJoin::Miter,
                Join::Round => LineJoin::Round,
                Join::Bevel => LineJoin::Bevel,
            },
            opacity: normalized(pen.opacity),
            dash,
        }));
        surface.draw_path(&outline);
        true
    })
}

fn clipped(surface: &mut Surface<'_>, mask: Option<geom::Path>, paint: impl FnOnce(&mut Surface<'_>) -> Validated<bool, (Subject, PdfError)>) -> Validated<bool, (Subject, PdfError)> {
    mask.map_or(Validated::Good(false), |outline| {
        surface.push_clip_path(&outline, &FillRule::EvenOdd);
        let drawn = paint(surface);
        surface.pop();
        drawn
    })
}

// --- [TEXT]

fn typesetter(database: Option<&Database>) -> Result<Typesetter, NEVec<DraftingError>> {
    let empty = Database::new();
    let database = database.unwrap_or(&empty);
    let mut binary = HashSet::new();
    let fonts = database
        .faces()
        .enumerate()
        .filter_map(|(position, face)| match &face.source {
            Source::Binary(bytes) => binary.insert(Arc::as_ptr(bytes).cast::<()>()).then(|| Ok(Blob::new(bytes.clone()))),
            _ => Some(database.with_face_data(face.id, |bytes, _| Blob::from(bytes.to_vec())).ok_or(DraftingError::Font { position })),
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;
    let family_names = database.faces().flat_map(|face| face.families.iter().map(|(name, _)| name.as_str())).collect::<HashSet<_>>();
    let generics = [
        (Family::Serif, GenericFamily::Serif),
        (Family::SansSerif, GenericFamily::SansSerif),
        (Family::Cursive, GenericFamily::Cursive),
        (Family::Fantasy, GenericFamily::Fantasy),
        (Family::Monospace, GenericFamily::Monospace),
    ]
    .into_iter()
    .filter_map(|(family, generic)| {
        let name = database.family_name(&family);
        family_names.contains(name).then(|| (generic, Arc::from(name)))
    });
    Typesetter::new(fonts, generics, [])
}

fn glyphs(surface: &mut Surface<'_>, run: &GlyphRun, color: &Color, opacity: NormalizedF64, drawing: &mut Drawing<'_>) -> Result<bool, PdfError> {
    run.glyphs.first().map_or(Ok(false), |_| {
        let index = run.font.index;
        let coordinates = run.variations.iter().map(|variation| (Tag::new(&variation.tag.to_bytes()), variation.value.to_bits())).collect();
        let font = drawing
            .faces
            .entry((run.font.data.id(), index, coordinates))
            .or_insert_with(|| {
                let variations = run.variations.iter().map(|variation| (Tag::new(&variation.tag.to_bytes()), variation.value)).collect::<SmallVec<[_; 4]>>();
                Font::new_variable(Data::from(run.font.data.clone().into_raw_parts().0), index, &variations)
            })
            .clone()
            .ok_or_else(|| PdfError::Font { family: run.family.clone(), index })?;

        let size = run.size.get();
        let normalize = |measure: f64| (measure / size).cast::<f32>();
        drawing.positioned.clear();
        drawing.positioned.extend(run.glyphs.iter().map(|glyph| {
            KrillaGlyph::new(GlyphId::new(glyph.id), normalize(glyph.advance.x), normalize(glyph.offset.x), normalize(-glyph.offset.y), normalize(-glyph.advance.y), glyph.cluster.into(), None)
        }));

        surface.set_stroke(None);
        surface.set_fill(Some(fill(color, opacity, FillRule::NonZero)));
        surface.push_transform(&transform(*run.placement));
        surface.draw_glyphs(geom::Point::from_xy(0.0, 0.0), &drawing.positioned, font, &run.text, size.cast::<f32>(), false);
        surface.pop();
        Ok(true)
    })
}

// --- [PLACEMENT]

fn placed(surface: &mut Surface<'_>, content: &Content, placement: Placement, opacity: NormalizedF64, drawing: &mut Drawing<'_>) -> Result<(), PdfError> {
    fn enclosed<F>(surface: &mut Surface<'_>, placement: Placement, opacity: NormalizedF64, draw: F)
    where F: FnOnce(&mut Surface<'_>) {
        surface.push_opacity(normalized(opacity));
        surface.push_transform(&transform(*placement));
        draw(surface);
        surface.pop();
        surface.pop();
    }

    let unit = extent(Size::new(1.0, 1.0))?;
    match content {
        Content::Svg(bytes) => {
            let tree = drawing.trees.get(bytes, |bytes| {
                let options = usvg::Options::default();
                let fontdb = drawing.options.fonts.clone().unwrap_or(options.fontdb);
                Tree::from_data(bytes, &usvg::Options { fontdb, ..options }).map_err(PdfError::from)
            })?;
            let settings = drawing.options.resolution.map_or_else(SvgSettings::default, |density| SvgSettings { filter_scale: per_point(density).cast::<f32>(), ..SvgSettings::default() });
            enclosed(surface, placement, opacity, |marked| {
                _ = marked.draw_svg(tree, unit, settings);
            });
        }
        Content::Raster(bytes) => {
            let (raster, images) = drawing.rasters.get(bytes, |bytes| rasters::raster(bytes).map(|raster| (raster, HashMap::new())))?;
            let ctm = surface.cur_transform();
            let [xx, xy, yx, yy, _, _] = (Affine::new([ctm.sx(), ctm.ky(), ctm.kx(), ctm.sy(), ctm.tx(), ctm.ty()].map(f64::from)) * *placement).as_coeffs();
            let target = rasters::target(raster, Size::new(xx.hypot(xy), yx.hypot(yy)), drawing.options.resolution);
            let image = match images.entry(target) {
                Entry::Occupied(held) => held.into_mut(),
                Entry::Vacant(vacant) => vacant.insert(rasters::image(raster, target, &mut drawing.resizer)?),
            }
            .clone();
            enclosed(surface, placement, opacity, |marked| marked.draw_image(image, unit));
        }
        Content::Pdf { bytes, page } => {
            let (source, count) = drawing.documents.get(bytes, |bytes| {
                let source = Pdf::new(Arc::new(bytes.clone())).map_err(|_| PdfError::Load(LoadPdfError::Invalid))?;
                let count = source.pages().len();
                Ok((PdfDocument::new(Arc::new(source)), count))
            })?;
            (*page < *count).ok_or(PdfError::Page { index: *page, count: *count })?;
            enclosed(surface, placement, opacity, |marked| marked.draw_pdf_page(source, unit, *page));
        }
    }
    Ok(())
}

fn transform(affine: Affine) -> Transform {
    let [xx, xy, yx, yy, tx, ty] = affine.as_coeffs().map(f64::cast::<f32>);
    Transform::from_row(xx, xy, yx, yy, tx, ty)
}

// --- [PAINT]

fn fill(color: &Color, opacity: NormalizedF64, rule: FillRule) -> Fill { Fill { paint: paint(color), opacity: normalized(opacity), rule } }

fn paint(color: &Color) -> Paint {
    let cmyk_color = |value: &rasm_drawing::Cmyk| cmyk::Color::new(value.cyan, value.magenta, value.yellow, value.black);
    match color {
        Color::Srgb(value) => {
            let [red, green, blue, _] = value.to_rgba8().to_u8_array();
            rgb::Color::new(red, green, blue).into()
        }
        Color::Cmyk(value) => cmyk_color(value).into(),
        Color::Spot { name, tint, alternate } =>
            color::Color::from(separation::Color::new(*tint, SeparationSpace::new(SeparationColorant::Custom(name.to_string()), cmyk_color(alternate).into()))).into(),
    }
}

fn normalized(opacity: NormalizedF64) -> NormalizedF32 { NormalizedF32::new(opacity.get().cast::<f32>()).unwrap_or(NormalizedF32::ONE) }
