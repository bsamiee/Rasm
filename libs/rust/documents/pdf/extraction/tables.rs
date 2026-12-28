use core::cell::LazyCell;
use core::ops::Range;
use core::ptr;

use itertools::{Either, Itertools as _};
use kurbo::{Affine, Point, Rect};
use pdf_oxide::document::ReadingOrder;
use pdf_oxide::geometry;
use pdf_oxide::structure::{CellScope, Table, TableCell, TableDetectionConfig, TaggedCellInfo};
use rstar::primitives::GeomWithData;
use rstar::{AABB, RTree};

use super::page_results;
use super::text::{Reader, Text, corners, intersects, join_ranges};
use crate::{Document, PageError, PdfError, frame};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Page {
    pub mut(self) text: Text,
    pub mut(self) tables: Vec<Table>,
    locations: Vec<Location>,
    headers: Vec<usize>,
}

#[derive(Debug, Clone)]
struct Location {
    table: usize,
    row: usize,
    slot: usize,
    column: usize,
    bounds: Option<Rect>,
    ranges: Vec<Range<usize>>,
}

#[derive(Debug, Clone, Copy)]
pub struct Cell<'page> {
    pub mut(self) page: &'page Page,
    pub mut(self) table: &'page Table,
    pub mut(self) source: &'page TableCell,
    pub mut(self) tag: Option<&'page TaggedCellInfo>,
    pub mut(self) row: usize,
    pub mut(self) column: usize,
    pub mut(self) bounds: Option<Rect>,
    pub mut(self) ranges: &'page [Range<usize>],
}

impl Page {
    fn cell(&self, index: usize) -> Cell<'_> {
        let Location { table, row, slot, column, bounds, ranges } = &self.locations[index];
        let table = &self.tables[*table];
        let tag = table.tagged.as_ref().and_then(|tagged| tagged.cells.get(*row)?.get(*slot));
        Cell { page: self, table, source: &table.rows[*row].cells[*slot], tag, row: *row, column: *column, bounds: *bounds, ranges }
    }

    pub fn cells(&self) -> impl Iterator<Item = Cell<'_>> { (0..self.locations.len()).map(|index| self.cell(index)) }

    pub fn selection(&self, area: Rect) -> impl Iterator<Item = Cell<'_>> {
        let area = area.abs().intersect(self.text.size.to_rect());
        let window = corners(area);
        self.cells().filter(move |cell| {
            cell.bounds.is_some_and(|bounds| !area.intersect(bounds).is_zero_area())
                && (cell.source.bbox.is_some() || cell.regions().any(|quad| intersects(quad, window)))
        })
    }
}

impl Cell<'_> {
    pub fn regions(self) -> impl Iterator<Item = [Point; 4]> {
        self.ranges.iter().flat_map(move |bytes| self.page.text.regions(bytes.clone()))
    }

    pub fn headers(self) -> impl Iterator<Item = Self> {
        let headers = self.page.headers.iter().map(move |&index| self.page.cell(index))
            .filter(move |header| ptr::eq(header.table, self.table) && !ptr::eq(header.source, self.source));
        match self.tag {
            Some(tag) if !tag.headers.is_empty() => Either::Left(tag.headers.iter().filter_map(move |id| {
                headers.clone().find(|header| header.tag.and_then(|tag| tag.id.as_ref()) == Some(id))
            })),
            _ => Either::Right(headers.filter(move |header| {
                let covers = |start: usize, span: u32, other: usize, extent: u32| start < other + extent as usize && other < start + span as usize;
                let row = || covers(header.row, header.source.rowspan, self.row, self.source.rowspan);
                let column = || covers(header.column, header.source.colspan, self.column, self.source.colspan);
                match header.tag.and_then(|tag| tag.scope) {
                    Some(CellScope::Row) => row(),
                    Some(CellScope::Column) => column(),
                    Some(CellScope::Both) => row() || column(),
                    None => header.table.rows[header.row].is_header && column(),
                }
            })),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn pages<I>(document: &Document, indices: I, order: ReadingOrder, config: TableDetectionConfig) -> Result<impl Iterator<Item = Result<Page, PageError>>, PdfError>
where I: IntoIterator<Item = usize> {
    let reader = Reader::default();
    page_results(document, indices, move |engine, index, page| {
        let tables = engine.extract_tables_with_config(index, config.clone())?;
        let text = reader.read(engine, index, page, order)?;
        let mut scopes = tables.iter().any(|table| table.tagged.is_some())
            .then(|| reader.context(engine, index)).flatten()
            .into_iter().flat_map(|context| context.mcid_rows.iter().rev())
            .map(|((scope, mcid), _)| (*mcid, scope)).into_group_map();
        let (raw, size) = frame(page);
        let media = page.media_box();
        let sheet = raw.transform_rect_bbox(Rect::new(media.x0, media.y0, media.x1, media.y1));
        let scale = raw.determinant().abs().sqrt();
        let rotated = Affine::translate((sheet.x0, sheet.y1)) * Affine::scale_non_uniform(scale, -scale) * Affine::translate((-media.x0, -media.y0));
        let project = |bounds: geometry::Rect, applied| {
            let transform = match applied {
                true => rotated,
                false => raw,
            };
            let rect = Rect::from_origin_size((f64::from(bounds.x), f64::from(bounds.y)), (f64::from(bounds.width), f64::from(bounds.height)));
            transform.transform_rect_bbox(rect)
        };
        let glyphs = LazyCell::new(|| RTree::bulk_load(text.centers().map(|(point, bytes)| GeomWithData::new([point.x, point.y], bytes)).collect()));
        let cells = tables.iter().enumerate().flat_map(|(table, source)| placements(source).map(move |cell| (table, cell)));
        let locations = cells.map(|(table, (row, slot, column, cell, applied))| {
            let area = cell.bbox.map(|rect| project(rect, applied)).filter(|area| area.is_finite() && !area.is_zero_area());
            let ranges = match &tables[table].tagged {
                Some(_) => cell.mcids.iter().filter_map(|id| {
                    let scope = scopes.get_mut(id)?.pop()?;
                    Some(text.marked(scope.clone(), *id))
                }).flatten().cloned().collect(),
                None => area.filter(|_| !cell.text.is_empty()).into_iter().flat_map(|rect| {
                    glyphs.locate_in_envelope(AABB::from_corners([rect.x0, rect.y0], [rect.x1, rect.y1]))
                }).map(|glyph| glyph.data.clone()).sorted_unstable_by_key(|range| range.start).coalesce(join_ranges).collect::<Vec<_>>(),
            };
            let bounds = area.or_else(|| ranges.iter().flat_map(|bytes| text.regions(bytes.clone())).map(bounds).reduce(|left, right| left.union(right)))
                .map(|area| area.intersect(size.to_rect())).filter(|area| !area.is_zero_area());
            Location { table, row, slot, column, bounds, ranges }
        }).collect::<Vec<_>>();
        let headers = locations.iter().positions(|location| {
            let row = &tables[location.table].rows[location.row];
            row.is_header || row.cells[location.slot].is_header
        }).collect();
        Ok(Page { text, tables, locations, headers })
    })
}

fn placements(table: &Table) -> impl Iterator<Item = (usize, usize, usize, &TableCell, bool)> {
    let turned = table.rows.iter().flat_map(|row| &row.cells).flat_map(|cell| &cell.spans).counts_by(|span| span.page_rotation_applied != 0);
    let rotated = turned.get(&true) > turned.get(&false);
    let cells = table.rows.iter().enumerate().flat_map(|(row, data)| data.cells.iter().enumerate().map(move |(slot, cell)| (row, slot, cell)));
    cells.scan((Vec::<usize>::new(), 0), move |(occupied, next), (row, slot, cell)| {
        let start = match slot {
            0 => 0,
            _ => *next,
        };
        let column = start + occupied[start..].iter().take_while(|&&end| end > row).count();
        *next = column + cell.colspan as usize;
        occupied.resize(occupied.len().max(*next), 0);
        occupied[column..*next].fill(row + cell.rowspan as usize);
        Some((row, slot, column, cell, cell.spans.first().map_or(rotated, |span| span.page_rotation_applied != 0)))
    })
}

fn bounds([first, second, third, fourth]: [Point; 4]) -> Rect { Rect::from_points(first, third).union(Rect::from_points(second, fourth)) }
