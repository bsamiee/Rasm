use core::borrow::Borrow;
use core::iter;
use core::ops::Range;
use std::collections::{BTreeMap, BTreeSet};

use hayro_syntax::object::dict::keys::{FONT, XOBJECT};
use image::DynamicImage;
use indexmap::IndexSet;
use itertools::Itertools as _;
use kurbo::{Affine, Point, Rect};
use lopdf::{Dictionary, Object, ObjectId, Stream, dictionary};
use pdf_oxide::document::ReadingOrder;
use pdf_oxide::ocr::{OcrOutput, OcrSpan};
use pdf_writer::types::{SystemInfo, TextRenderingMode, UnicodeCmap};
use pdf_writer::{Content, Name, Str, TextStr};
use rstar::RTree;
use rstar::primitives::Rectangle;
use unicode_bidi::ParagraphBidiInfo;
use unicode_segmentation::UnicodeSegmentation as _;

use super::{bounds, collected, text};
use crate::document::frame;
use crate::editing::content::{Graphics, Stacking};
use crate::objects::page_id;
use crate::placement::{form, invoke};
use crate::proofs::Rasterized;
use crate::{Document, PageError, PdfError};

// --- [VALUES] --------------------------------------------------------------------------

const CODES: usize = 1 << u8::BITS;
const EM: f32 = 1000.0;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RECOGNIZED_TEXT]

#[derive(Debug, Clone)]
pub struct Recognition {
    pub output: OcrOutput,
    pub pixels_to_page: Affine,
}

impl Recognition {
    pub fn spans(&self) -> impl Iterator<Item = (&OcrSpan, [Point; 4])> {
        self.output.spans.iter().map(|span| {
            let corners = span.polygon.map(|[x, y]| self.pixels_to_page * Point::new(f64::from(x), f64::from(y)));
            (span, corners)
        })
    }
}

struct Run<'text> {
    glyphs: Vec<&'text str>,
    logical: Option<&'text str>,
    matrix: [f32; 6],
    scale: f32,
    size: f32,
}

impl<'text> Run<'text> {
    fn new(glyphs: Vec<&'text str>, logical: Option<&'text str>, [top_left, top_right, bottom_right, bottom_left]: [Point; 4]) -> Option<Self> {
        let baseline = ((top_right - top_left) + (bottom_right - bottom_left)) * 0.5;
        let ascent = ((top_left - bottom_left) + (top_right - bottom_right)) * 0.5;
        let origin = bottom_left.midpoint(bottom_right) - baseline * 0.5;
        let width = baseline.hypot();
        let height = ascent.hypot();
        let [size, scale] = [height, 100.0 * width / (height * glyphs.len() as f64)].map(f64::cast::<f32>);
        let matrix = [baseline.x / width, baseline.y / width, ascent.x / height, ascent.y / height, origin.x, origin.y].map(f64::cast::<f32>);
        (baseline.cross(ascent) != 0.0 && scale > 0.0 && size > 0.0 && iter::chain(matrix, [size, scale]).all(f32::is_finite)).then_some(Self { glyphs, logical, matrix, scale, size })
    }
}

// --- [FONT_RESOURCES]

struct Fonts<'text> {
    symbols: IndexSet<&'text str>,
    resources: Vec<(Vec<u8>, ObjectId)>,
}

impl<'text> Fonts<'text> {
    fn new(edits: &mut lopdf::Document, glyphs: impl Iterator<Item = &'text str>) -> Result<Self, lopdf::Error> {
        let symbols = glyphs.collect::<IndexSet<_>>();
        let resources = match symbols.first() {
            None => Vec::new(),
            Some(_) => {
                let mut procedure = Content::new();
                procedure.start_shape_glyph(EM, 0.0, 0.0, EM, EM);
                let procedure = edits.try_add_object(Stream::new(Dictionary::new(), procedure.finish().into_vec()))?;
                let bbox = || [0.0, 0.0, EM, EM].map(Object::from).to_vec();
                let descriptor = edits.try_add_object(dictionary! {
                    "Type" => "FontDescriptor",
                    "FontName" => "OCR",
                    "Flags" => i64::from(pdf_writer::types::FontFlags::SYMBOLIC.bits()),
                    "FontBBox" => bbox(),
                    "ItalicAngle" => 0,
                    "Ascent" => EM,
                    "Descent" => 0,
                    "CapHeight" => EM,
                    "StemV" => 0,
                })?;
                symbols
                    .iter()
                    .chunks(CODES)
                    .into_iter()
                    .enumerate()
                    .map(|(index, subset)| {
                        let mut cmap = UnicodeCmap::<u8>::new(Name(b"Adobe-Identity-UCS"), SystemInfo { registry: Str(b"Adobe"), ordering: Str(b"UCS"), supplement: 0 });
                        let names = (u8::MIN..=u8::MAX)
                            .zip(subset)
                            .map(|(code, glyph)| {
                                cmap.pair_with_multiple(code, glyph.chars());
                                format!("g{code}").into_bytes()
                            })
                            .collect::<Vec<_>>();
                        let length = names.len();
                        let char_procs = names.iter().map(|name| (name.clone(), Object::Reference(procedure))).collect::<Dictionary>();
                        let differences = iter::once(Object::Integer(0)).chain(names.into_iter().map(Object::Name)).collect::<Vec<_>>();
                        let unicode = edits.try_add_object(Stream::new(Dictionary::new(), cmap.finish().into_vec()))?;
                        edits
                            .try_add_object(dictionary! {
                                "Type" => "Font",
                                "Subtype" => "Type3",
                                "Name" => "OCR",
                                "FontBBox" => bbox(),
                                "FontMatrix" => [EM.recip(), 0.0, 0.0, EM.recip(), 0.0, 0.0].map(Object::from).to_vec(),
                                "FontDescriptor" => descriptor,
                                "Encoding" => dictionary! { "Type" => "Encoding", "Differences" => differences },
                                "CharProcs" => char_procs,
                                "FirstChar" => 0,
                                "LastChar" => i64::try_from(length)? - 1,
                                "Widths" => vec![Object::from(EM); length],
                                "Resources" => Dictionary::new(),
                                "ToUnicode" => unicode,
                            })
                            .map(|font| (format!("F{index}").into_bytes(), font))
                    })
                    .collect::<Result<_, _>>()?
            }
        };
        Ok(Self { symbols, resources })
    }

    fn layer(&self, paper: Rect, runs: &[Run<'_>]) -> Result<Stream, lopdf::Error> {
        let mut stream = Content::new();
        stream.begin_text().set_text_rendering_mode(TextRenderingMode::Invisible);
        let mut used = BTreeSet::new();
        runs.iter().for_each(|Run { glyphs, logical, matrix, scale, size }| {
            logical.iter().for_each(|text| {
                stream.begin_marked_content_with_properties(Name(b"Span")).properties().actual_text(TextStr(text));
            });
            stream.set_text_matrix(*matrix).set_horizontal_scaling(*scale);
            glyphs.iter().filter_map(|glyph| self.symbols.get_index_of(glyph)).chunk_by(|index| index / CODES).into_iter().for_each(|(font, codes)| {
                used.insert(font);
                let bytes = codes.map(|code| (code % CODES).saturating_cast::<u8>()).collect::<Vec<_>>();
                stream.set_font(Name(&self.resources[font].0), *size).show(Str(&bytes));
            });
            logical.iter().for_each(|_| {
                stream.end_marked_content();
            });
        });
        stream.end_text();
        let fonts = used
            .into_iter()
            .map(|index| {
                let (name, object) = &self.resources[index];
                (name.clone(), Object::Reference(*object))
            })
            .collect::<Dictionary>();
        form(paper, dictionary! { FONT => fonts }, stream.finish().into_vec())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TEXT_LAYER]

pub fn recognize<E>(raster: Rasterized, read: impl FnOnce(&DynamicImage) -> Result<OcrOutput, E>) -> Result<Recognition, E> {
    let Rasterized { image, pixels_to_page } = raster;
    let output = (!image.is_empty()).then(|| read(&DynamicImage::ImageRgba8(image))).transpose()?.unwrap_or(OcrOutput { spans: Vec::new(), total_confidence: 0.0 });
    Ok(Recognition { output, pixels_to_page })
}

pub fn searchable<R>(document: &Document, pages: impl IntoIterator<Item = (usize, R)>) -> Result<(Document, BTreeMap<usize, usize>), PdfError>
where R: Borrow<Recognition> {
    let pages = pages.into_iter().into_group_map();
    let prepared = collected(text::pages(document, pages.keys().copied().sorted_unstable(), ReadingOrder::ContentStream)?.map(|native| {
        let native = native?;
        let index = native.index;
        let page = document.page(index).map_err(|source| PageError { index, source })?;
        let id = page_id(page).map_err(|source| PageError { index, source: source.into() })?;
        let (display, size) = frame(page);
        let user = display.inverse();
        let mut indexed = RTree::bulk_load(
            native
                .as_ref()
                .split_word_bound_indices()
                .filter(|&(_, part)| !part.trim().is_empty())
                .filter_map(|(start, part)| native.bounds(iter::once(start..start + part.len())))
                .filter(|rect| !rect.is_zero_area() && rect.is_finite())
                .map(rectangle)
                .collect(),
        );
        let runs =
            pages[&index].iter().flat_map(|recognition| recognition.borrow().spans()).flat_map(|(span, corners)| missing(&span.text, corners, &mut indexed, size.to_rect(), user)).collect::<Vec<_>>();
        Ok((index, id, user.transform_rect_bbox(size.to_rect()), runs))
    }))?;

    document.revise(|prior, edits| {
        let fonts = Fonts::new(edits, prepared.iter().flat_map(|(_, _, _, runs)| runs.iter().flat_map(|run| run.glyphs.iter().copied())))?;
        prepared
            .into_iter()
            .filter(|(_, _, _, runs)| !runs.is_empty())
            .map(|(index, id, paper, runs)| {
                let form = edits.try_add_object(fonts.layer(paper, &runs)?)?;
                let mut graphics = Graphics::new(prior, id)?;
                let name = graphics.register(XOBJECT, form)?;
                graphics.extend(Stacking::Background, invoke(name, iter::empty()));
                let page = graphics.finish(edits)?;
                edits.set_object(id, page);
                Ok((index, runs.len()))
            })
            .collect()
    })
}

// --- [PLACEMENT]

fn missing<'text>(text: &'text str, corners: [Point; 4], indexed: &mut RTree<Rectangle<[f64; 2]>>, paper: Rect, user: Affine) -> Vec<Run<'text>> {
    let glyphs = text.grapheme_indices(true).collect::<Vec<_>>();
    let bidi = ParagraphBidiInfo::new(text, None);
    let slots = (!bidi.is_pure_ltr).then(|| {
        let levels = bidi.reordered_levels(0..text.len());
        let glyph_levels = glyphs.iter().map(|&(offset, _)| levels[offset]).collect::<Vec<_>>();
        let mut slots = vec![0; glyphs.len()];
        ParagraphBidiInfo::reorder_visual(&glyph_levels).into_iter().enumerate().for_each(|(visual, logical)| slots[logical] = visual);
        slots
    });
    let slot = |index| slots.as_ref().map_or(index, |positions| positions[index]);
    let part = |range: Range<usize>| {
        let (first, last) = range.map(slot).minmax().into_option()?;
        let [left, right] = [first, last + 1].map(|position| position as f64 / glyphs.len() as f64);
        let [tl, tr, br, bl] = corners;
        Some([tl.lerp(tr, left), tl.lerp(tr, right), bl.lerp(br, right), bl.lerp(br, left)])
    };
    let glyph_at = |byte| glyphs.partition_point(|&(offset, _)| offset < byte);
    let positions = text.split_word_bound_indices().map(|(byte, word)| {
        let range = glyph_at(byte)..glyph_at(byte + word.len());
        let drawable = part(range.clone()).map(bounds).is_some_and(|region| {
            let Point { x, y } = region.center();
            region.is_finite() && !region.intersect(paper).is_zero_area() && (word.trim().is_empty() || indexed.locate_at_point([x, y]).is_none())
        });
        (drawable, range)
    });
    let placed = positions
        .chunk_by(|&(drawable, _)| drawable)
        .into_iter()
        .filter(|(drawable, _)| *drawable)
        .filter_map(|(_, mut consecutive)| {
            let (_, first) = consecutive.next()?;
            let last = consecutive.last().map_or(first.end, |(_, range)| range.end);
            let kept = &glyphs[first.start..last];
            let start = first.start + kept.iter().position(|&(_, glyph)| !glyph.trim().is_empty())?;
            let end = first.start + kept.iter().rposition(|&(_, glyph)| !glyph.trim().is_empty())? + 1;
            let quad = part(start..end)?;
            let logical = slots.as_ref().is_some_and(|slots| !slots[start..end].is_sorted());
            let logical_text = || text.get(glyphs[start].0..glyphs.get(end).map_or(text.len(), |&(offset, _)| offset));
            let ordered = slots.as_ref().filter(|_| logical).map_or_else(
                || glyphs[start..end].iter().map(|&(_, glyph)| glyph).collect(),
                |order| (start..end).sorted_unstable_by_key(|&index| order[index]).map(|index| glyphs[index].1).collect(),
            );
            let run = Run::new(ordered, logical.then(logical_text).flatten(), quad.map(|point| user * point))?;
            Some((run, rectangle(bounds(quad))))
        })
        .collect::<Vec<_>>();
    placed
        .into_iter()
        .map(|(run, region)| {
            indexed.insert(region);
            run
        })
        .collect()
}

fn rectangle(rect: Rect) -> Rectangle<[f64; 2]> { Rectangle::from_corners([rect.x0, rect.y0], [rect.x1, rect.y1]) }
