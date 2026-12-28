use core::cmp::Ordering;
use core::num::NonZero;
use core::ops::Range;
use std::sync::Arc;

use i_overlay::core::fill_rule::FillRule;
use i_overlay::core::overlay_rule::OverlayRule;
use i_overlay::float::single::SingleFloatOverlay as _;
use i_overlay::i_shape::base::data::Shapes;
use itertools::Itertools as _;
use kurbo::Shape as _;
use rstar::primitives::{GeomWithData, Rectangle};
use rstar::{AABB, RTree};
use rustc_hash::FxHashMap;
use typst::introspection::PagedPosition;
use typst::layout::{Abs, Dir, Point, Rect, Transform};
use typst::text::{Glyph, is_default_ignorable};
use typst::visualize::Curve;
use typst_layout::PagedDocument;
use typst_syntax::{FileId, Span, SpanKind, SyntaxKind};
use unicode_bidi::{BidiClass, bidi_class};

use super::observed;
use crate::Sources;
use crate::fonts::{Run, glyph_bounds, runs_with};
use crate::layout::frame::geometry::{Clip, Coverage, coordinates, corners, kurbo_point};
use crate::layout::frame::{intersect, union};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct TextIndex<'document> {
    clusters: Vec<Cluster<'document>>,
    pages: FxHashMap<NonZero<usize>, RTree<GeomWithData<Rectangle<[f64; 2]>, usize>>>,
    sources: FxHashMap<FileId, RTree<GeomWithData<[i64; 2], usize>>>,
    segments: Vec<TextSegment>,
}

#[derive(Debug)]
pub struct Cluster<'document> {
    pub page: NonZero<usize>,
    pub text: &'document str,
    pub direction: Dir,
    pub source: Option<SourceRange>,
    pub quad: [Point; 4],
    pub mut(self) bounds: Rect,
    clip: Option<Arc<Clip<'document>>>,
    visible: Option<Shapes<[f64; 2]>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SourceRange {
    pub span: Span,
    pub bytes: Range<usize>,
    pub exact: bool,
}

#[derive(Debug)]
pub struct TextMatch<'index, 'document> {
    pub text: &'index str,
    indices: &'index [(Range<usize>, usize)],
    clusters: &'index [Cluster<'document>],
}

#[derive(Debug)]
struct TextSegment {
    text: String,
    clusters: Vec<(Range<usize>, usize)>,
}

struct Passage<'document> {
    run: Run<'document>,
    direction: Dir,
    pieces: Range<usize>,
}

struct Attribution<'world> {
    files: &'world Sources,
    spans: FxHashMap<Span, Option<(Range<usize>, Option<&'world str>)>>,
}

// --- [QUERIES] -------------------------------------------------------------------------

impl<'document> TextIndex<'document> {
    pub(crate) fn new(document: &'document PagedDocument, files: &Sources) -> Self {
        let mut clusters = Vec::new();
        let mut pieces = Vec::new();
        let mut attribution = Attribution { files, spans: FxHashMap::default() };
        let passages = runs_with(document, Clip::descend)
            .map(|(run, clip)| {
                let direction = direction(run);
                let metrics = run.text.font.metrics();
                let [ascender, descender] = [metrics.ascender, metrics.descender].map(|height| Point::with_y(height.at(run.text.size)));
                let groups = run.text.glyphs.chunk_by(|left, right| left.span == right.span && left.range == right.range);
                let start = pieces.len();
                pieces.extend(groups.scan(Point::zero(), |pen, glyphs| {
                    let first = &glyphs[0];
                    let origin = *pen;
                    let ink = glyphs
                        .iter()
                        .filter_map(|glyph| {
                            let (next, ink) = glyph_bounds(run.text, glyph, *pen);
                            *pen = next;
                            ink
                        })
                        .reduce(union);
                    let cell = Rect::new(origin.min(*pen) - ascender, origin.max(*pen) - descender);
                    let rect = ink.map_or(cell, |ink| union(cell, ink));
                    let text = run.text.text.get(first.range());
                    let index = text.zip(Coverage::project(run.transform, clip.as_deref(), rect)).map(|(text, coverage)| {
                        let index = clusters.len();
                        clusters.push(Cluster {
                            page: run.page,
                            text,
                            direction,
                            source: attribution.resolve(first, text),
                            quad: coverage.quad,
                            bounds: coverage.bounds(),
                            clip: clip.clone(),
                            visible: coverage.visible,
                        });
                        index
                    });
                    let searchable = text.map(|text| text.trim_matches(is_default_ignorable)).filter(|text| index.is_some() || text.trim().is_empty());
                    Some((searchable, index))
                }));
                let range = start..pieces.len();
                _ = (direction == Dir::RTL).then(|| pieces[range.clone()].reverse());
                Passage { run, direction, pieces: range }
            })
            .collect_vec();
        let segments = passages
            .chunk_by(|left, right| continues(left.run, right.run))
            .flat_map(|sequence| {
                sequence
                    .chunk_by(|left, right| {
                        left.direction == Dir::RTL
                            && right.direction == Dir::RTL
                            && left
                                .run
                                .text
                                .glyphs
                                .last()
                                .zip(right.run.text.glyphs.first())
                                .is_some_and(|(left, right)| left.span.0 == right.span.0 && left.span.0.id().is_some() && left.span.1 > right.span.1)
                    })
                    .flat_map(|group| group.iter().rev().flat_map(|passage| pieces[passage.pieces.clone()].iter().copied()))
                    .chunk_by(|(text, _)| text.is_some())
                    .into_iter()
                    .filter(|(visible, _)| *visible)
                    .map(|(_, group)| group.filter_map(|(text, index)| Some((text?, index))).collect::<TextSegment>())
                    .filter(|segment| !segment.clusters.is_empty())
                    .collect_vec()
            })
            .collect();

        let pages = clusters
            .iter()
            .enumerate()
            .map(|(index, cluster)| (cluster.page, GeomWithData::new(Rectangle::from_corners(coordinates(cluster.bounds.min), coordinates(cluster.bounds.max)), index)))
            .into_group_map()
            .into_iter()
            .map(|(page, entries)| (page, RTree::bulk_load(entries)))
            .collect();
        let sources = clusters
            .iter()
            .enumerate()
            .filter_map(|(index, cluster)| {
                let source = cluster.source.as_ref()?;
                let (start, end) = (i64::try_from(source.bytes.start).ok()?, i64::try_from(source.bytes.end).ok()?);
                let file = source.span.id()?;
                (start < end).then(|| (file, GeomWithData::new([start, end], index)))
            })
            .into_group_map()
            .into_iter()
            .map(|(file, entries)| (file, RTree::bulk_load(entries)))
            .collect();
        Self { clusters, pages, sources, segments }
    }

    pub fn source(&self, file: FileId, bytes: Range<usize>) -> impl ExactSizeIterator<Item = &Cluster<'document>> {
        let start = i64::try_from(bytes.start).unwrap_or(i64::MAX);
        let end = i64::try_from(bytes.end).unwrap_or(i64::MAX);
        self.sources
            .get(&file)
            .filter(|_| start < end)
            .into_iter()
            .flat_map(|index| index.locate_in_envelope(AABB::from_bounds([0, start + 1], [end - 1, i64::MAX])))
            .map(|entry| entry.data)
            .sorted_unstable()
            .map(|index| &self.clusters[index])
    }

    #[must_use]
    pub fn at(&self, position: PagedPosition) -> Option<&Cluster<'document>> {
        self.pages
            .get(&position.page)?
            .locate_all_at_point(coordinates(position.point))
            .map(|entry| entry.data)
            .filter(|&index| self.clusters[index].contains(position.point))
            .max()
            .map(|index| &self.clusters[index])
    }

    pub fn intersect(&self, page: NonZero<usize>, area: Rect) -> impl ExactSizeIterator<Item = &Cluster<'document>> {
        let area = Rect::new(area.min.min(area.max), area.min.max(area.max));
        self.pages
            .get(&page)
            .filter(|_| area.min.x < area.max.x && area.min.y < area.max.y)
            .into_iter()
            .flat_map(|index| index.locate_in_envelope_intersecting(AABB::from_corners(coordinates(area.min), coordinates(area.max))))
            .map(|entry| entry.data)
            .filter(|&index| {
                let cluster = &self.clusters[index];
                intersect(cluster.bounds, area).is_some_and(|overlap| {
                    overlap == cluster.bounds || {
                        let polygon = corners(overlap).map(coordinates);
                        match &cluster.visible {
                            Some(visible) => !polygon.overlay_as::<i64>(visible, OverlayRule::Intersect, FillRule::NonZero).is_empty(),
                            None => !polygon.overlay_as::<i64>(&cluster.quad.map(coordinates), OverlayRule::Intersect, FillRule::NonZero).is_empty(),
                        }
                    }
                })
            })
            .sorted_unstable()
            .map(|index| &self.clusters[index])
    }

    pub fn search<'index>(&'index self, literal: &str) -> impl Iterator<Item = TextMatch<'index, 'document>> {
        (!literal.is_empty()).then_some(self.segments.as_slice()).into_iter().flatten().flat_map(move |segment| {
            segment.text.match_indices(literal).filter_map(move |(start, text)| {
                let end = start + text.len();
                let first = segment.clusters.partition_point(|(range, _)| range.end <= start);
                let last = first + segment.clusters[first..].partition_point(|(range, _)| range.start < end);
                (first < last).then(|| TextMatch { text, indices: &segment.clusters[first..last], clusters: &self.clusters })
            })
        })
    }
}

impl<'document> Cluster<'document> {
    pub fn clips(&self) -> impl Iterator<Item = (Transform, &'document Curve)> + '_ { self.clip.as_deref().into_iter().flat_map(Clip::ancestors).map(|clip| (clip.transform, clip.curve)) }

    fn contains(&self, point: Point) -> bool {
        let needle = kurbo_point(point);
        let [first, second, third, fourth] = self.quad.map(kurbo_point);
        let sides = [(first, second), (second, third), (third, fourth), (fourth, first)].map(|(from, to)| (to - from).cross(needle - from));
        (sides.iter().all(|&side| side >= 0.0) || sides.iter().all(|&side| side <= 0.0)) && self.clip.as_deref().into_iter().flat_map(Clip::ancestors).all(|clip| clip.path.contains(needle))
    }
}

impl<'index, 'document> TextMatch<'index, 'document> {
    pub fn clusters(&self) -> impl ExactSizeIterator<Item = &'index Cluster<'document>> { self.indices.iter().map(|&(_, index)| &self.clusters[index]) }
}

// --- [PROJECTION] ----------------------------------------------------------------------

impl<'text> FromIterator<(&'text str, Option<usize>)> for TextSegment {
    fn from_iter<T>(iter: T) -> Self
    where T: IntoIterator<Item = (&'text str, Option<usize>)> {
        let mut text = String::new();
        let clusters = iter
            .into_iter()
            .filter_map(|(part, index)| {
                let start = text.len();
                text.push_str(part);
                (!part.is_empty()).then_some((start..text.len(), index?))
            })
            .collect();
        Self { text, clusters }
    }
}

impl Attribution<'_> {
    fn resolve(&mut self, glyph: &Glyph, rendered: &str) -> Option<SourceRange> {
        let (span, offset) = glyph.span;
        let id = span.id()?;
        let (node, literal) = self
            .spans
            .entry(span)
            .or_insert_with(|| match span.get() {
                SpanKind::Detached => None,
                SpanKind::Range { range, .. } => Some((range, None)),
                SpanKind::Number { .. } => {
                    let source = observed(self.files.dependency(id)?.source)?;
                    let node = source.find(span)?;
                    let range = node.range();
                    let literal = matches!(node.kind(), SyntaxKind::Text | SyntaxKind::MathText) || (node.kind() == SyntaxKind::Space && range.len() == 1);
                    Some((range, literal.then(|| source.text())))
                }
            })
            .as_ref()?;
        let exact = literal.and_then(|text| {
            node.len().checked_cast::<u16>()?;
            (!rendered.is_empty()).then_some(())?;
            let start = node.start + usize::from(offset);
            let range = start..start + rendered.len();
            (range.end <= node.end && text.get(range.clone()) == Some(rendered)).then_some(range)
        });
        let (bytes, exact) = exact.map_or_else(|| (node.clone(), false), |range| (range, true));
        Some(SourceRange { span, bytes, exact })
    }
}

// --- [READING ORDER] -------------------------------------------------------------------

fn direction(run: Run<'_>) -> Dir {
    match run.text.glyphs.first().zip(run.text.glyphs.last()).map(|(first, last)| first.range.start.cmp(&last.range.start)) {
        Some(Ordering::Less) => Dir::LTR,
        Some(Ordering::Greater) => Dir::RTL,
        _ => run
            .text
            .text
            .chars()
            .find_map(|character| match bidi_class(character) {
                BidiClass::L | BidiClass::EN | BidiClass::AN => Some(Dir::LTR),
                BidiClass::R | BidiClass::AL => Some(Dir::RTL),
                _ => None,
            })
            .unwrap_or_else(|| run.text.lang.dir()),
    }
}

fn continues(previous: Run<'_>, next: Run<'_>) -> bool {
    let first = previous.transform;
    let next_transform = next.transform;
    (previous.page == next.page && (first.sx, first.sy, first.kx, first.ky) == (next_transform.sx, next_transform.sy, next_transform.kx, next_transform.ky))
        .then(|| first.invert())
        .flatten()
        .is_some_and(|inverse| {
            let origin = Point::zero().transform_inf(next_transform).transform_inf(inverse);
            let end = origin.x + next.text.width();
            let width = previous.text.width();
            let size = previous.text.size.min(next.text.size);
            let adjacent = width.approx_eq(origin.x) || end.approx_eq(Abs::zero());
            let baseline = origin.y.abs() <= size / 2.0;
            let next_line = origin.y > size / 2.0 && origin.y <= previous.text.size + next.text.size;
            let wraps = previous.text.text.ends_with(char::is_whitespace) || previous.text.text.ends_with('\u{ad}');
            (adjacent && baseline) || (wraps && next_line && origin.x < width && end > Abs::zero())
        })
}
