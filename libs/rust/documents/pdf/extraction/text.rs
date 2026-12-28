use core::cell::OnceCell;
use core::ops::Range;
use core::ptr;
use std::borrow::Cow;
use std::collections::HashMap;

use hayro_syntax::page::Page;
use itertools::{Either, Itertools as _};
use kurbo::{Affine, Point, Rect, Size, Vec2};
use pdf_oxide::PdfDocument;
use pdf_oxide::config::ExtractionProfile;
use pdf_oxide::document::ReadingOrder;
use pdf_oxide::extractors::warnings::{Warning, WarningCategory};
use pdf_oxide::geometry;
use pdf_oxide::layout::TextSpan;
use pdf_oxide::pipeline::reading_order::{ReadingOrderContext, ReadingOrderStrategy as _, StructureTreeStrategy};
use pdf_oxide::structure::{McidScope, traverse_structure_tree_all_pages};
use unicase::UniCase;
use unicode_normalization::UnicodeNormalization as _;
use unicode_normalization::char::is_combining_mark;
use unicode_segmentation::{GraphemeCursor, UnicodeSegmentation as _};

use super::page_results;
use crate::document::frame;
use crate::{Document, PageError, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Matching {
    pub ignore_case: bool,
    pub ignore_diacritics: bool,
}

impl Matching {
    pub(crate) fn key(self, text: &str) -> Cow<'_, str> {
        match text {
            ascii if ascii.is_ascii()
                && !ascii.contains("  ")
                && ascii.chars().all(|character| (!character.is_whitespace() || character == ' ') && (!self.ignore_case || !character.is_ascii_uppercase())) =>
                Cow::Borrowed(ascii),
            text => Cow::Owned(normalized(text, self, |_, _| {})),
        }
    }
}

#[derive(Debug, Clone)]
pub struct Text {
    pub mut(self) index: usize,
    pub mut(self) size: Size,
    content: String,
    positions: Vec<Position>,
    marked: HashMap<(McidScope, u32), Vec<Range<usize>>>,
}

#[derive(Debug)]
pub struct Search<'text> {
    pub mut(self) page: &'text Text,
    matching: Matching,
    content: String,
    offsets: Vec<(usize, Range<usize>)>,
}

#[derive(Debug, Clone)]
struct Position {
    bytes: Range<usize>,
    corners: [Point; 3],
}

impl Position {
    fn quad(&self) -> [Point; 4] {
        let [origin, along, across] = self.corners;
        [origin, along, along + (across - origin), across]
    }
}

impl Text {
    fn from_spans(index: u32, page: &Page<'_>, spans: &[TextSpan]) -> Self {
        let (transform, size) = frame(page);
        let paper = size.to_rect();
        let viewport = corners(paper);
        let visible = |position: &Position| {
            let quad = position.quad();
            quad.into_iter().all(|point| paper.contains(point)) || intersects(quad, viewport)
        };
        let mut content = String::new();
        let mut positions = Vec::new();
        let mut marked = HashMap::<_, Vec<_>>::new();
        let mut previous = None;
        spans.iter().filter(|span| !span.clipped && !span.text.is_empty()).for_each(|span| {
            let (glyphs, clipped): (Vec<_>, Vec<_>) = positioned(span, transform).partition(visible);
            let mut append = |range: Range<usize>| {
                previous.replace(span).into_iter().for_each(|prior| {
                    let between = match ptr::eq(prior, span) {
                        true => " ",
                        false => separator(prior, span),
                    };
                    content.push_str(between);
                });
                let start = content.len();
                content.push_str(&span.text[range.clone()]);
                span.mcid.into_iter().for_each(|mcid| {
                    let scope = span.mcid_scope.clone().unwrap_or(McidScope::Page(index));
                    marked.entry((scope, mcid)).or_default().push(start..content.len());
                });
                let first = glyphs.partition_point(|position| position.bytes.end <= range.start);
                positions.extend(glyphs[first..].iter().take_while(|position| position.bytes.start < range.end).map(|position| {
                    let shifted = |offset| start + (offset - range.start);
                    Position { bytes: shifted(position.bytes.start)..shifted(position.bytes.end), corners: position.corners }
                }));
            };
            match (glyphs.as_slice(), clipped.as_slice()) {
                ([], _) => {}
                (_, []) => append(0..span.text.len()),
                (glyphs, _) => glyphs.iter().map(|position| covering_graphemes(&span.text, position.bytes.clone()))
                    .coalesce(join_ranges).for_each(append),
            }
        });
        Self { index: index as usize, size, content, positions, marked }
    }

    #[must_use]
    pub fn marked(&self, scope: McidScope, mcid: u32) -> &[Range<usize>] { self.marked.get(&(scope, mcid)).map_or(&[], Vec::as_slice) }

    pub(super) fn centers(&self) -> impl Iterator<Item = (Point, Range<usize>)> {
        self.positions.iter().map(|position| {
            let [_, along, across] = position.corners;
            (along.midpoint(across), covering_graphemes(&self.content, position.bytes.clone()))
        })
    }

    pub fn words(&self) -> impl Iterator<Item = Range<usize>> { self.content.unicode_word_indices().map(|(start, word)| start..start + word.len()) }

    #[must_use]
    pub fn search(&self, matching: Matching) -> Search<'_> {
        let mut offsets = Vec::new();
        let content = normalized(&self.content, matching, |end, source| offsets.push((end, source)));
        Search { page: self, matching, content, offsets }
    }

    pub fn regions(&self, bytes: Range<usize>) -> impl Iterator<Item = [Point; 4]> {
        let first = self.positions.partition_point(|position| position.bytes.end <= bytes.start);
        self.positions[first..]
            .iter()
            .take_while(move |position| bytes.start < bytes.end && position.bytes.start < bytes.end)
            .map(Position::quad)
    }

    #[must_use]
    pub fn hit(&self, point: Point, tolerance: f64) -> Option<Range<usize>> {
        self.size.to_rect().contains(point).then_some(())?;
        self.positions
            .iter()
            .map(|position| {
                let [origin, along, across] = position.corners;
                let offset = point - origin;
                let distance_to_axis = |end: Point| {
                    let side = end - origin;
                    let extent = side.hypot2();
                    let dot = offset.dot(side);
                    (dot - dot.clamp(0.0, extent)).powi(2) / extent
                };
                (position, distance_to_axis(along) + distance_to_axis(across))
            })
            .min_by(|(_, left), (_, right)| left.total_cmp(right))
            .filter(|(_, distance)| distance.sqrt() <= tolerance)
            .map(|(position, _)| covering_graphemes(&self.content, position.bytes.clone()))
    }

    pub fn selection(&self, area: Rect) -> impl Iterator<Item = Range<usize>> {
        let area = area.abs().intersect(self.size.to_rect());
        let corners = corners(area);
        self.positions
            .iter()
            .filter(move |position| !area.is_zero_area() && intersects(position.quad(), corners))
            .map(|position| covering_graphemes(&self.content, position.bytes.clone()))
            .coalesce(join_ranges)
    }
}

pub(super) fn join_ranges(left: Range<usize>, right: Range<usize>) -> Result<Range<usize>, (Range<usize>, Range<usize>)> {
    (left.end >= right.start).then(|| left.start..left.end.max(right.end)).ok_or((left, right))
}

fn covering_graphemes(text: &str, bytes: Range<usize>) -> Range<usize> {
    let boundary = |offset, trailing| {
        let mut cursor = GraphemeCursor::new(offset, text.len(), true);
        match (cursor.is_boundary(text, 0), trailing) {
            (Ok(false), false) => cursor.prev_boundary(text, 0).ok().flatten(),
            (Ok(false), true) => cursor.next_boundary(text, 0).ok().flatten(),
            _ => None,
        }.unwrap_or(offset)
    };
    boundary(bytes.start, false)..boundary(bytes.end, true)
}

impl AsRef<str> for Text {
    fn as_ref(&self) -> &str { &self.content }
}

impl Search<'_> {
    #[must_use]
    pub fn matches(&self, query: &str) -> Vec<Range<usize>> {
        match self.matching.key(query.trim()).as_ref() {
            "" => Vec::new(),
            query => self.content.match_indices(query).filter_map(|(start, matched)| self.original_range(start..start + matched.len())).dedup().collect(),
        }
    }

    #[must_use]
    pub fn original_range(&self, normalized: Range<usize>) -> Option<Range<usize>> {
        (!self.content.get(normalized.clone())?.is_empty()).then(|| {
            let first = self.offsets.partition_point(|(end, _)| *end <= normalized.start);
            let last = self.offsets.partition_point(|(end, _)| *end < normalized.end);
            self.offsets[first].1.start..self.offsets[last].1.end
        })
    }
}

impl AsRef<str> for Search<'_> {
    fn as_ref(&self) -> &str { &self.content }
}

#[derive(Default)]
pub(super) struct Reader(OnceCell<HashMap<usize, ReadingOrderContext>>);

impl Reader {
    pub(super) fn context(&self, engine: &PdfDocument, index: usize) -> Option<&ReadingOrderContext> {
        self.0.get_or_init(|| structure_order(engine)).get(&index)
    }

    pub(super) fn read(&self, engine: &PdfDocument, index: usize, page: &Page<'_>, order: ReadingOrder) -> Result<Text, PdfError> {
        let (order, context) = match order {
            ReadingOrder::Structure => {
                let context = self.context(engine, index);
                (context.map_or(ReadingOrder::ColumnAware, |_| ReadingOrder::ContentStream), context)
            }
            order => (order, None),
        };
        let spans = engine.extract_spans_with_reading_order(index, order)?;
        let spans = match context {
            Some(context) => StructureTreeStrategy::new().apply(spans, context)?.into_iter().map(|ordered| ordered.span).collect(),
            None => spans,
        };
        Ok(Text::from_spans(u32::try_from(index).map_err(lopdf::Error::from)?, page, &spans))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn pages<I>(document: &Document, indices: I, order: ReadingOrder) -> Result<impl Iterator<Item = Result<Text, PageError>>, PdfError>
where I: IntoIterator<Item = usize> {
    let reader = Reader::default();
    page_results(document, indices, move |engine, index, page| reader.read(engine, index, page, order))
}

fn structure_order(engine: &PdfDocument) -> HashMap<usize, ReadingOrderContext> {
    let tree = engine.structure_tree().unwrap_or_else(|error| {
        engine.push_structured_warning(Warning { category: WarningCategory::SpecViolation, page: None, message: error.to_string(), spec_section: Some("14.7.2") });
        None
    });
    tree.into_iter().flat_map(|tree| traverse_structure_tree_all_pages(&tree)).filter_map(|(page, content)| {
        let rows = content.iter().filter(|item| item.in_table && item.object.is_none()).filter_map(|item| {
            Some(((item.mcid_scope.clone()?, item.mcid?), item.row_id?))
        }).collect();
        let order = content.into_iter().filter_map(|item| Some((item.mcid_scope.unwrap_or(McidScope::Page(page)), item.mcid?))).collect::<Vec<_>>();
        (!order.is_empty()).then(|| (page as usize, ReadingOrderContext::new().with_page(page).with_mcid_order(order).with_mcid_rows(rows)))
    }).collect()
}

fn separator(prior: &TextSpan, next: &TextSpan) -> &'static str {
    let direction = Vec2::from_angle(f64::from(prior.rotation_degrees).to_radians());
    let displacement = Vec2::new(f64::from(next.bbox.x) - f64::from(prior.bbox.x), f64::from(next.bbox.y) - f64::from(prior.bbox.y));
    let height = prior.bbox.height.abs().max(next.bbox.height.abs());
    let width = (f64::from(prior.bbox.width), f64::from(next.bbox.width));
    let distance = displacement.dot(direction);
    let gap = (distance - width.0).max(-distance - width.1);
    let margin = ExtractionProfile::CONSERVATIVE.tj_offset_threshold.abs() * prior.font_size.abs().min(next.font_size.abs()) / 1_000.0;
    match () {
        () if prior.text.ends_with('\n') || next.text.starts_with('\n') => "",
        () if prior.wmode != next.wmode || f64::from(height) < 2.0 * displacement.cross(direction).abs() => "\n",
        () if prior.text.ends_with(char::is_whitespace) || next.text.starts_with(char::is_whitespace) => "",
        () if next.split_boundary_before || gap > f64::from(margin) => " ",
        () => "",
    }
}

fn positioned(span: &TextSpan, frame: Affine) -> impl Iterator<Item = Position> {
    let origin = Point::new(f64::from(span.bbox.x), f64::from(span.bbox.y));
    let reflection = span.mirrored.then(|| Affine::reflect(origin, Vec2::new(1.0, 0.0))).unwrap_or(Affine::IDENTITY);
    let placement = frame * Affine::rotate_about(f64::from(span.rotation_degrees).to_radians(), origin) * reflection;
    let locate = move |bytes: Range<usize>, bounds: geometry::Rect| {
        let Rect { x0, y0, x1, y1 } = Rect::from_origin_size((f64::from(bounds.x), f64::from(bounds.y)), (f64::from(bounds.width), f64::from(bounds.height)));
        let corners = [(x0, y0), (x1, y0), (x0, y1)].map(|point| placement * Point::from(point));
        (x0 < x1 && y0 < y1 && corners.into_iter().all(Point::is_finite)).then_some(Position { bytes, corners })
    };
    match span {
        span if span.replacement_text || span.wmode != 0 || ((span.rtl_draw_logical || span.visual_order || span.bidi_settled) && span.char_x_offsets.len() != span.text.chars().count()) => {
            Either::Left(locate(0..span.text.len(), span.bbox).into_iter())
        }
        span => Either::Right(span.to_chars().into_iter().scan(0, move |offset, glyph| {
            let before = *offset;
            *offset += glyph.char.len_utf8();
            Some(locate(before..*offset, glyph.bbox))
        }).flatten()),
    }
}

pub(super) fn corners(rect: Rect) -> [Point; 4] {
    let Rect { x0, y0, x1, y1 } = rect;
    [(x0, y0), (x1, y0), (x1, y1), (x0, y1)].map(Point::from)
}

pub(super) fn intersects(first: [Point; 4], second: [Point; 4]) -> bool {
    [first, second]
        .into_iter()
        .flat_map(|[origin, along, _, across]| [along - origin, across - origin])
        .all(|edge| {
            let axis = edge.turn_90();
            let projection = |points: [Point; 4]| points.into_iter().map(|point| point.to_vec2().dot(axis)).minmax().into_option();
            projection(first).zip(projection(second)).is_some_and(|((left, right), (start, end))| left < end && start < right)
        })
}

fn normalized(text: &str, matching: Matching, mut indexed: impl FnMut(usize, Range<usize>)) -> String {
    let mut result = String::with_capacity(text.len());
    let groups = text.grapheme_indices(true).chunk_by(|(_, cluster)| cluster.chars().all(char::is_whitespace));
    let units = groups.into_iter().flat_map(|(whitespace, units)| match (whitespace, units) {
        (true, mut units) => Either::Left(units.next().map(|(start, first)| {
            let (last, segment) = units.last().unwrap_or((start, first));
            (" ", start..last + segment.len())
        }).into_iter()),
        (false, units) => Either::Right(units.map(|(start, cluster)| (cluster, start..start + cluster.len()))),
    });
    units.for_each(|(cluster, range)| {
        let before = result.len();
        append_normalized(&mut result, cluster, matching);
        (result.len() != before).then(|| indexed(result.len(), range));
    });
    result
}

fn append_normalized(result: &mut String, cluster: &str, matching: Matching) {
    match (cluster.as_bytes(), matching.ignore_case) {
        ([ascii], true) => result.push(char::from(ascii.to_ascii_lowercase())),
        ([ascii], false) => result.push(char::from(*ascii)),
        (_, fold) => {
            let folded = fold.then(|| UniCase::unicode(cluster.nfkd().collect::<String>()).to_folded_case());
            match (folded.as_deref().unwrap_or(cluster), matching) {
                (text, Matching { ignore_diacritics: true, .. }) => result.extend(text.nfkd().filter(|&character| !is_combining_mark(character))),
                (text, Matching { ignore_diacritics: false, .. }) => result.extend(text.nfkc()),
            }
        }
    }
}
