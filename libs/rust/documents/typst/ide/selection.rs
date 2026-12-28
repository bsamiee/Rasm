use core::iter;
use core::num::NonZero;
use core::ops::Range;
use std::sync::Arc;

use rustc_hash::FxHashMap;
use ttf_parser::GlyphId;
use typst::World;
use typst::layout::{Point, Rect, Transform};
use typst::text::color::{GlyphFrameItem, glyph_frame, should_outline};
use typst::text::{Glyph, TextItem};
use typst::visualize::Curve;
use typst_layout::PagedDocument;
use typst_syntax::{FileId, Span, SpanKind, SyntaxKind};

use crate::Document;
use crate::fonts::{Run, runs_with};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Selection<'document> {
    pub page: NonZero<usize>,
    pub span: Span,
    pub bytes: Range<usize>,
    pub exact: bool,
    pub quad: [Point; 4],
    clip: Option<Arc<Clip<'document>>>,
}

#[derive(Debug)]
struct Clip<'document> {
    parent: Option<Arc<Self>>,
    curve: &'document Curve,
    transform: Transform,
}

impl<'document> Selection<'document> {
    pub fn clips(&self) -> impl Iterator<Item = (Transform, &'document Curve)> + '_ {
        iter::successors(self.clip.as_deref(), |clip| clip.parent.as_deref()).map(|clip| (clip.transform, clip.curve))
    }
}

// --- [SELECTION] -----------------------------------------------------------------------

impl Document<PagedDocument> {
    pub fn selection(&self, file: FileId, bytes: Range<usize>) -> impl Iterator<Item = Selection<'_>> {
        let source = self.world.source(file).ok();
        let mut spans = FxHashMap::default();
        let runs = (!bytes.is_empty()).then(|| runs_with(&self.output, |parent: &Option<Arc<Clip<'_>>>, group, transform| {
            group.clip.as_ref().map_or_else(|| parent.clone(), |curve| Some(Arc::new(Clip { parent: parent.clone(), curve, transform })))
        }));
        let overlaps = move |range: &Range<usize>| range.start.max(bytes.start) < range.end.min(bytes.end);

        runs.into_iter().flatten().flat_map(|(run, clip)| {
            run.text.glyphs.chunk_by(|left, right| left.span == right.span && left.range == right.range).scan(Point::zero(), move |pen, glyphs| {
                let start = *pen;
                *pen = glyphs.iter().map(|glyph| advance(run.text, glyph)).fold(start, core::ops::Add::add);
                Some((run, clip.clone(), glyphs, start, *pen))
            })
        }).filter_map(move |(run, clip, glyphs, start, end)| {
            let glyph = glyphs.first()?;
            let (span, offset) = glyph.span;
            (span.id() == Some(file)).then_some(())?;
            let (node, literal) = spans.entry(span).or_insert_with(|| match span.get() {
                SpanKind::Detached => None,
                SpanKind::Number { .. } => source.as_ref()?.find(span).map(|node| {
                    let range = node.range();
                    let literal = matches!(node.kind(), SyntaxKind::Text | SyntaxKind::MathText)
                        || (node.kind() == SyntaxKind::Space && range.len() == 1);
                    (range, literal)
                }),
                SpanKind::Range { range, .. } => Some((range, false)),
            }).as_ref()?;
            overlaps(node).then_some(())?;
            let matched = (*literal && node.len() <= usize::from(u16::MAX)).then(|| {
                let rendered = run.text.text.get(glyph.range())?;
                let start = node.start + usize::from(offset);
                let range = start..start + rendered.len();
                (range.end <= node.end && !rendered.is_empty() && source.as_ref()?.text().get(range.clone()) == Some(rendered)).then_some(range)
            }).flatten();
            let range = matched.as_ref().unwrap_or(node);
            overlaps(range).then_some(())?;
            Some(Selection { page: run.page, span, bytes: range.clone(), exact: matched.is_some(), quad: quad(run, glyphs, start, end)?, clip })
        })
    }
}

// --- [GEOMETRY] ------------------------------------------------------------------------

fn advance(text: &TextItem, glyph: &Glyph) -> Point { Point::new(glyph.x_advance.at(text.size), -glyph.y_advance.at(text.size)) }

fn quad(run: Run<'_>, glyphs: &[Glyph], start: Point, end: Point) -> Option<[Point; 4]> {
    let text = run.text;
    let metrics = text.font.metrics();
    let cell = Rect::new(start.min(end) - Point::with_y(metrics.ascender.at(text.size)), start.max(end) - Point::with_y(metrics.descender.at(text.size)));
    let (bounds, _) = glyphs.iter().fold((cell, start), |(bounds, pen), glyph| {
        let origin = pen + Point::new(glyph.x_offset.at(text.size), -glyph.y_offset.at(text.size));
        let bounds = ink(text, glyph.id).map_or(bounds, |ink| Rect::new(bounds.min.min(origin + ink.min), bounds.max.max(origin + ink.max)));
        (bounds, pen + advance(text, glyph))
    });
    let Rect { min, max } = bounds;
    let Transform { sx, sy, kx, ky, .. } = run.transform;
    (min.x < max.x && min.y < max.y && sx * sy != kx * ky)
        .then(|| [min, Point::new(max.x, min.y), max, Point::new(min.x, max.y)].map(|point| point.transform(run.transform)))
}

fn ink(text: &TextItem, glyph: u16) -> Option<Rect> {
    let id = GlyphId(glyph);
    should_outline(&text.font, id).then_some(id).map_or_else(
        || glyph_frame(&text.font, glyph).map(|frame| {
            let scale = text.size / frame.upem;
            let (origin, bounds) = match frame.item {
                GlyphFrameItem::Tofu(origin, shape) => (origin, shape.bbox(true)),
                GlyphFrameItem::Image(origin, _, size) => (origin, Rect::from_pos_size(Point::zero(), size)),
            };
            Rect::new((origin + bounds.min) * scale, (origin + bounds.max) * scale)
        }),
        |id| text.font.ttf().glyph_bounding_box(id).map(|bounds| {
            let scale = |units| text.font.to_em(units).at(text.size);
            Rect::new(Point::new(scale(bounds.x_min), -scale(bounds.y_max)), Point::new(scale(bounds.x_max), -scale(bounds.y_min)))
        }),
    )
}
