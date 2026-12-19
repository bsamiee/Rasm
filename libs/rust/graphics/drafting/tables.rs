use core::cell::LazyCell;
use core::iter;
use core::num::NonZero;
use core::range::Range;
use std::collections::HashMap;

use enum_map::EnumMap;
use itertools::{Either, Itertools as _};
use kurbo::{Affine, Axis, BezPath, Line, PathSeg, Point, Rect, Shape as _, Vec2};
use nonempty_collections::NEVec;
use rasm_drawing::strokes::Pen;
use rasm_drawing::text::{Anchor, Baseline};
use rasm_drawing::{Placement, cleanup};
use typed_floats::InvalidNumber;
use typed_floats::tf64::PositiveFinite;
use validated::Validated;

use crate::annotations::drawn;
use crate::errors::{Geometry, Subject, validated, within};
use crate::graphics::{joined, stroked, transformed};
use crate::legends::{self, Swatch};
use crate::paths::edges;
use crate::text::{Typesetter, fraction};
use crate::{Content, DraftingError, Graphics};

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
    fn spread(sizes: &mut [f64], span: Range<usize>, open: impl Fn(usize) -> bool, need: f64) {
        let affected = &mut sizes[span];
        let excess = need - affected.iter().sum::<f64>();
        let count = span.into_iter().filter(|&index| open(index)).map(|_| 1.0).sum::<f64>();
        let share = excess.max(0.0) / count;
        iter::zip(span, affected).filter(|&(index, _)| open(index)).for_each(|(_, size)| *size += share);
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
                let limit = match row {
                    row if row < header => header,
                    _ => depth,
                };
                let bottom = row.saturating_add(NonZero::<usize>::from(cell.rows).get()).min(limit);
                *last = Some((row, end));
                Some(match (columns.get(column), free.get_mut(column..end).filter(|spanned| spanned.iter().max() <= Some(&row))) {
                    (Some(&lead), Some(spanned)) => {
                        spanned.fill(bottom);
                        Validated::Good((Range::from(row..bottom), Range::from(column..end), cell, lead))
                    }
                    (None, None | Some(_)) | (Some(_), None) => within(&Subject::Cell { row, column }, Validated::fail(DraftingError::Geometry(Geometry::Overlap))),
                })
            })
            .collect::<Validated<Vec<_>, _>>()
            .ok()?
    };
    let open = |index: usize| columns[index].width.is_none();
    let mut set = |cell: &Cell, lead: Column, max_advance: Option<PositiveFinite>| {
        let anchor = cell.anchor.unwrap_or(lead.anchor);
        let graphics = match &cell.content {
            Content::Label(label) => label.draw(typesetter, style, Point::ORIGIN, Vec2::new(1.0, 0.0), anchor, Baseline::Top, iter::chain(max_advance, label.max_advance).min(), label.frame),
            content @ (Content::Symbol(_) | Content::Control(_)) => drawn(typesetter, style, placement, content, Point::ORIGIN, anchor, Baseline::Top),
        }?;
        let bounds = graphics.bounds(Affine::IDENTITY);
        Ok((graphics, match cell.content {
            Content::Label(_) => bounds,
            Content::Symbol(_) | Content::Control(_) => bounds.inflate(gap, gap),
        }))
    };
    let measured = placed.iter().map(|&(_, span, cell, lead)| span.into_iter().any(open).then(|| set(cell, lead, None))).collect::<Vec<_>>();
    let mut widths = columns.iter().map(|column| column.width.as_ref().map_or(gap * 2.0, PositiveFinite::get)).collect::<Vec<_>>();
    iter::zip(&placed, &measured)
        .filter_map(|(&(_, span, ..), sized)| sized.as_ref()?.as_ref().ok().map(|(_, bounds)| (span, bounds.width())))
        .sorted_by_key(|&(span, _)| span.end - span.start)
        .for_each(|(span, need)| spread(&mut widths, span, open, need));
    let sets = iter::zip(&placed, measured)
        .map(|(&(rows, span, cell, lead), sized)| {
            within(
                &Subject::Cell { row: rows.start, column: span.start },
                validated(sized.unwrap_or_else(|| {
                    PositiveFinite::new(gap.mul_add(-2.0, widths[span].iter().sum::<f64>()))
                        .map_err(|(InvalidNumber::NaN | InvalidNumber::Infinite | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Zero)| {
                            DraftingError::Geometry(Geometry::Gap).into()
                        })
                        .and_then(|advance| set(cell, lead, Some(advance)))
                })),
            )
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;
    let mut heights = vec![gap * 2.0; depth];
    iter::zip(&placed, &sets)
        .map(|(&(rows, ..), (_, bounds))| (rows, bounds.height()))
        .sorted_by_key(|&(rows, _)| rows.end - rows.start)
        .for_each(|(rows, need)| spread(&mut heights, rows, |_| true, need));
    let across = edges(widths).collect::<Vec<_>>();
    let width = across[columns.len().get()];
    let tops = edges(heights.iter().copied()).collect::<Vec<_>>();
    let room = height.map_or(f64::INFINITY, |bound| bound.get() - tops[header]);
    let cell_at = |row| placed.partition_point(|&(rows, ..)| rows.start < row);
    let headers = cell_at(header);
    let mut spanned = placed[headers..]
        .iter()
        .scan(0, |covered, &(rows, ..)| {
            let start = (rows.start + 1).max(*covered);
            *covered = rows.end.max(*covered);
            Some(start..rows.end)
        })
        .flatten()
        .peekable();
    let boundaries = (header..depth).map(|row| row + 1).filter(|boundary| spanned.next_if_eq(boundary).is_none()).collect::<Vec<_>>();
    let page_end = |start: usize| {
        let after = &boundaries[boundaries.partition_point(|&boundary| boundary <= start)..];
        after.get(after.partition_point(|&boundary| tops[boundary] - tops[start] <= room).saturating_sub(1)).copied().unwrap_or(depth)
    };
    let segments = iter::successors(Some(Range::from(header..page_end(header))), |page| (page.end < depth).then(|| Range::from(page.end..page_end(page.end))));
    let mut sets = sets.into_iter();
    let headings = sets.by_ref().take(headers).collect::<Vec<_>>();
    let mut segment = |offset: f64, body: Range<usize>| -> Result<Graphics, NEVec<DraftingError>> {
        let down = edges((0..header).chain(body).map(|row| heights[row])).collect::<Vec<_>>();
        let basis = Affine::translate((origin.x + offset, origin.y));
        let [start, end] = [body.start, body.end].map(cell_at);
        let grid = || {
            placed[..headers]
                .iter()
                .copied()
                .chain(placed[start..end].iter().map(move |&(rows, span, cell, lead)| (Range::from(header + (rows.start - body.start)..header + (rows.end - body.start)), span, cell, lead)))
        };
        let row_breaks = LazyCell::new(|| interrupted_rules(grid().map(|(rows, span, ..)| (rows, span))));
        let column_breaks = LazyCell::new(|| interrupted_rules(grid().map(|(rows, span, ..)| (span, rows))));
        let contents = iter::zip(grid(), headings.iter().cloned().chain(sets.by_ref().take(end - start)))
            .map(|((rows, span, cell, lead), (graphics, extent))| {
                let ([left, right], [top, bottom]) = ([span.start, span.end].map(|index| across[index]), [rows.start, rows.end].map(|index| down[index]));
                let [horizontal, vertical] = [cell.anchor.unwrap_or(lead.anchor), cell.vertical.unwrap_or(lead.vertical)].map(fraction);
                let shift = Vec2::new((right - left - extent.width()).mul_add(horizontal, left - extent.x0), (bottom - top - extent.height()).mul_add(vertical, top - extent.y0));
                let rect = basis.transform_rect_bbox(Rect::new(left, top, right, bottom));
                validated(joined(
                    [],
                    cell.fill.iter().map(|sample| legends::swatched(typesetter, style, placement, sample, rect)).chain(iter::once(transformed(graphics, basis * Affine::translate(shift)))),
                ))
            })
            .collect::<Validated<Graphics, _>>();
        let border = Rect::new(0.0, 0.0, width, down[down.len() - 1]);
        let strokes = rules
            .iter()
            .filter_map(|(rule, pen)| {
                let pen = pen.as_ref()?;
                let mut pieces = match rule {
                    Rule::Border => Either::Left(border.path_segments(accuracy)),
                    Rule::Columns => Either::Right(visible_rules(Axis::Vertical, &across, &down, &column_breaks, rule, header, rules[Rule::Header].is_some())),
                    Rule::Header | Rule::Rows => Either::Right(visible_rules(Axis::Horizontal, &down, &across, &row_breaks, rule, header, rules[Rule::Header].is_some())),
                }
                .peekable();
                pieces.peek()?;
                Some(stroked(basis * cleanup::chain(pieces, style.tolerance).into_iter().flatten().collect::<BezPath>(), pen, None))
            })
            .collect::<Validated<Vec<_>, _>>();
        let mask = style.mask(basis.transform_rect_bbox(border));
        strokes.map3(contents, Validated::from(mask), |rulings, cells, region| [Graphics { elements: rulings, masks: vec![region] }, cells].into_iter().collect()).ok()
    };
    let offsets = edges(iter::repeat(width + gap));
    iter::zip(offsets, segments).map(|(offset, body)| validated(segment(offset, body))).collect::<Validated<Graphics, _>>().ok()
}

fn visible_rules<'grid>(
    axis: Axis,
    positions: &'grid [f64],
    spans: &'grid [f64],
    gaps: &'grid HashMap<usize, Vec<Range<usize>>>,
    rule: Rule,
    header: usize,
    separate_header: bool,
) -> impl Iterator<Item = PathSeg> {
    let last = spans.len() - 1;
    positions
        .iter()
        .copied()
        .enumerate()
        .skip(1)
        .dropping_back(1)
        .filter(move |&(boundary, _)| match rule {
            Rule::Header => boundary == header,
            Rule::Rows => boundary != header || !separate_header,
            Rule::Columns | Rule::Border => true,
        })
        .flat_map(move |(boundary, coordinate)| {
            gaps.get(&boundary)
                .into_iter()
                .flatten()
                .copied()
                .sorted_unstable_by_key(|range| range.start)
                .chain([Range { start: last, end: last }])
                .scan(0, |cursor, blocked| Some(core::mem::replace(cursor, blocked.end)..blocked.start))
                .flatten()
                .map(move |index| PathSeg::Line(Line::new(axis.pack_point(spans[index], coordinate), axis.pack_point(spans[index + 1], coordinate))))
        })
}

fn interrupted_rules(cells: impl Iterator<Item = (Range<usize>, Range<usize>)>) -> HashMap<usize, Vec<Range<usize>>> {
    cells.flat_map(|(crossing, along)| crossing.into_iter().skip(1).cartesian_product([along])).into_group_map()
}
