use core::iter;
use core::num::NonZero;
use core::range::Range;
use std::borrow::Cow;
use std::collections::HashSet;

use enum_map::EnumMap;
use itertools::Itertools as _;
use kurbo::{Affine, BezPath, Line, PathSeg, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::NEVec;
use rasm_drawing::{Anchor, Baseline, Pen, Placement, Region, cleanup};
use typed_floats::InvalidNumber;
use typed_floats::tf64::PositiveFinite;
use validated::Validated;

use crate::legends::{self, Swatch};
use crate::text::{Label, Typesetter};
use crate::{Content, DraftingError, Geometry, Graphics, Subject, bounds, drawn, edges, fraction, joined, stroked, transformed, validated, within};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, enum_map::Enum)]
pub enum Rule {
    Border,
    Header,
    Rows,
    Columns,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Column {
    pub width: Option<PositiveFinite> = None,
    pub anchor: Anchor = Anchor::Start,
    pub vertical: Anchor = Anchor::Start,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Cell {
    pub content: Content,
    pub columns: NonZero<u16> = NonZero::<u16>::MIN,
    pub rows: NonZero<u16> = NonZero::<u16>::MIN,
    pub anchor: Option<Anchor> = None,
    pub vertical: Option<Anchor> = None,
    pub fill: Vec<Swatch> = Vec::new(),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Table {
    pub at: Point,
    pub columns: NEVec<Column>,
    pub rows: NEVec<Vec<Cell>>,
    pub header: usize = 0,
    pub rules: EnumMap<Rule, Option<Pen>>,
    pub height: Option<PositiveFinite> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn draw(typesetter: &mut Typesetter, style: &crate::Style, placement: Placement, table: &Table) -> Result<Graphics, NEVec<DraftingError>> {
    fn spread(sizes: Vec<f64>, span: Range<usize>, open: impl Fn(usize) -> bool, need: f64) -> Vec<f64> {
        let excess = need - sizes[span].iter().sum::<f64>();
        let share = excess.max(0.0) / span.into_iter().filter(|&index| open(index)).map(|_| 1.0).sum::<f64>();
        sizes
            .into_iter()
            .enumerate()
            .map(|(index, size)| match size {
                size if span.contains(&index) && open(index) => size + share,
                size => size,
            })
            .collect()
    }

    fn merged<I>(cells: I) -> HashSet<(usize, usize)>
    where I: IntoIterator<Item = (Range<usize>, Range<usize>)> {
        cells.into_iter().flat_map(|(crossing, along)| crossing.into_iter().skip(1).flat_map(move |boundary| along.into_iter().map(move |index| (boundary, index)))).collect()
    }

    let Table { at, columns, rows: lines, header, rules, height } = table;
    let gap = style.gap.get();
    let accuracy = style.tolerance.get();
    let origin = *placement * *at;
    let depth = lines.len().get();
    let header = (*header).min(depth);
    let placed = {
        let count = columns.len().get();
        lines
            .iter()
            .enumerate()
            .flat_map(|(row, line)| line.iter().map(move |cell| (row, cell)))
            .scan((vec![0_usize; count], None::<(usize, usize)>), |(free, last), (row, cell)| {
                let cursor = last.filter(|&(previous, _)| previous == row).map_or_default(|(_, end)| end);
                let column = (cursor..count).find(|&index| free[index] <= row).unwrap_or(count);
                let end = column.saturating_add(NonZero::<usize>::from(cell.columns).get());
                let bottom = row.saturating_add(NonZero::<usize>::from(cell.rows).get()).min(if row < header { header } else { depth });
                *last = Some((row, end));
                Some(match (columns.get(column), free.get_mut(column..end).filter(|spanned| spanned.iter().max() <= Some(&row))) {
                    (Some(&lead), Some(spanned)) => {
                        spanned.fill(bottom);
                        Validated::Good((Range::from(row..bottom), Range::from(column..end), cell, lead))
                    }
                    (None, None | Some(_)) | (Some(_), None) => within(&Subject::Cell { row, column }, Err(DraftingError::Geometry(Geometry::Overlap).into())),
                })
            })
            .collect::<Validated<Vec<_>, _>>()
            .ok()?
    };
    let open = |index: usize| columns[index].width.is_none();
    let mut set = |cell: &Cell, lead: &Column, max_advance: Option<PositiveFinite>| {
        let content = match &cell.content {
            Content::Label(label) => Cow::Owned(Content::Label(Label { max_advance: max_advance.or(label.max_advance), ..label.clone() })),
            other @ (Content::Symbol(_) | Content::Control(_)) => Cow::Borrowed(other),
        };
        drawn(typesetter, style, placement, &content, Point::ORIGIN, cell.anchor.unwrap_or(lead.anchor), Baseline::Top)
    };
    let boxed = |cell: &Cell, graphics: &Graphics| match cell.content {
        Content::Label(_) => bounds(graphics, Affine::IDENTITY),
        Content::Symbol(_) | Content::Control(_) => bounds(graphics, Affine::IDENTITY).inflate(gap, gap),
    };
    let measured = placed.iter().map(|&(_, span, cell, lead)| span.into_iter().any(open).then(|| set(cell, &lead, None))).collect::<Vec<_>>();
    let widths = iter::zip(&placed, &measured)
        .filter_map(|(&(_, span, cell, _), sized)| sized.as_ref()?.as_ref().ok().map(|graphics| (span, boxed(cell, graphics).width())))
        .sorted_by_key(|&(span, _)| span.end - span.start)
        .fold(columns.iter().map(|column| column.width.as_ref().map_or(gap * 2.0, PositiveFinite::get)).collect::<Vec<_>>(), |sizes, (span, need)| spread(sizes, span, open, need));
    let sets = iter::zip(&placed, measured)
        .map(|(&(rows, span, cell, lead), sized)| {
            within(
                &Subject::Cell { row: rows.start, column: span.start },
                sized.unwrap_or_else(|| {
                    PositiveFinite::new(gap.mul_add(-2.0, widths[span].iter().sum::<f64>()))
                        .map_err(|(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| {
                            DraftingError::Geometry(Geometry::Gap).into()
                        })
                        .and_then(|advance| set(cell, &lead, Some(advance)))
                }),
            )
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;
    let heights = iter::zip(&placed, &sets)
        .map(|(&(rows, _, cell, _), graphics)| (rows, boxed(cell, graphics).height()))
        .sorted_by_key(|&(rows, _)| rows.end - rows.start)
        .fold(vec![gap * 2.0; depth], |sizes, (rows, need)| spread(sizes, rows, |_| true, need));
    let across = edges(widths.iter().copied()).collect::<Vec<_>>();
    let width = across[columns.len().get()];
    let segments = {
        let tops = edges(heights.iter().copied()).collect::<Vec<_>>();
        let total = |from: usize, to: usize| tops[to] - tops[from];
        let room = height.map_or(f64::INFINITY, |bound| bound.get() - total(0, header));
        let spanned = placed.iter().flat_map(|&(rows, ..)| rows.into_iter().skip(1)).collect::<HashSet<_>>();
        let boundaries = (header..=depth).skip(1).filter(|boundary| *boundary == depth || !spanned.contains(boundary)).collect::<Vec<_>>();
        let end = |start: usize| {
            let after = &boundaries[boundaries.partition_point(|&boundary| boundary <= start)..];
            after.iter().copied().take_while(|&boundary| total(start, boundary) <= room).last().or_else(|| after.first().copied()).unwrap_or(depth)
        };
        iter::successors(Some(Range::from(header..end(header))), |page| (page.end < depth).then(|| Range::from(page.end..end(page.end)))).collect::<Vec<_>>()
    };
    let mut segment = |offset: f64, body: Range<usize>| -> Result<Graphics, NEVec<DraftingError>> {
        let down = edges((0..header).chain(body).map(|row| heights[row])).collect::<Vec<_>>();
        let basis = Affine::translate((origin.x + offset, origin.y));
        let local = |row: usize| match row {
            row if row < header => Some(row),
            row if body.contains(&row) => Some(header + (row - body.start)),
            _ => None,
        };
        let grid = iter::zip(&placed, &sets)
            .filter_map(|(&(rows, span, cell, lead), graphics)| local(rows.start).map(|start| (Range::from(start..start.saturating_add(rows.end - rows.start)), span, cell, lead, graphics)))
            .collect::<Vec<_>>();
        let row_breaks = &merged(grid.iter().map(|&(rows, span, ..)| (rows, span)));
        let column_breaks = &merged(grid.iter().map(|&(rows, span, ..)| (span, rows)));
        let contents = grid
            .iter()
            .map(|&(rows, span, cell, lead, graphics)| {
                let ([left, right], [top, bottom]) = ([span.start, span.end].map(|index| across[index]), [rows.start, rows.end].map(|index| down[index]));
                let extent = boxed(cell, graphics);
                let [horizontal, vertical] = [cell.anchor.unwrap_or(lead.anchor), cell.vertical.unwrap_or(lead.vertical)].map(fraction);
                let shift = Vec2::new((right - left - extent.width()).mul_add(horizontal, left - extent.x0), (bottom - top - extent.height()).mul_add(vertical, top - extent.y0));
                let rect = basis.transform_rect_bbox(Rect::new(left, top, right, bottom));
                validated(joined(
                    [],
                    cell.fill.iter().map(|sample| legends::swatched(typesetter, style, placement, sample, rect)).chain(iter::once(transformed(graphics.clone(), basis * Affine::translate(shift)))),
                ))
            })
            .collect::<Validated<Graphics, _>>();
        let ruled = |boundary: usize, y: f64| {
            across.array_windows().enumerate().filter(move |&(column, _)| !row_breaks.contains(&(boundary, column))).map(move |(_, &[left, right])| PathSeg::Line(Line::new((left, y), (right, y))))
        };
        let reach = down[down.len() - 1];
        let [verticals, horizontals] = [&across, &down].map(|positions| positions.iter().copied().enumerate().skip(1).dropping_back(1));
        let header_rules = horizontals.clone().filter(|&(boundary, _)| boundary == header).flat_map(|(boundary, y)| ruled(boundary, y));
        let row_rules = horizontals.filter(|&(boundary, _)| boundary != header || rules[Rule::Header].is_none()).flat_map(|(boundary, y)| ruled(boundary, y));
        let column_rules = verticals.flat_map(|(boundary, x)| {
            down.array_windows().enumerate().filter(move |&(row, _)| !column_breaks.contains(&(boundary, row))).map(move |(_, &[top, bottom])| PathSeg::Line(Line::new((x, top), (x, bottom))))
        });
        let pieces = |rule: Rule| -> Vec<PathSeg> {
            match rule {
                Rule::Border => Rect::new(0.0, 0.0, width, reach).path_segments(accuracy).collect(),
                Rule::Header => header_rules.clone().collect(),
                Rule::Rows => row_rules.clone().collect(),
                Rule::Columns => column_rules.clone().collect(),
            }
        };
        let strokes = rules
            .iter()
            .filter_map(|(rule, pen)| pen.as_ref().map(|drawn| (pieces(rule), drawn)))
            .filter(|(pieces, _)| !pieces.is_empty())
            .map(|(pieces, pen)| stroked(basis * cleanup::chain(pieces, style.tolerance).into_iter().flatten().collect::<BezPath>(), pen, None))
            .collect::<Validated<Vec<_>, _>>();
        let mask = Region::new(basis.transform_rect_bbox(Rect::new(0.0, 0.0, width, reach)), FillRule::NonZero, style.tolerance).map_err(DraftingError::from);
        strokes.map3(contents, Validated::from(mask), |rulings, cells, region| [Graphics { elements: rulings, masks: vec![region] }, cells].into_iter().collect()).ok()
    };
    let offsets = edges(iter::repeat_n(width + gap, segments.len()));
    iter::zip(offsets, segments).map(|(offset, body)| validated(segment(offset, body))).collect::<Validated<Graphics, _>>().ok()
}
