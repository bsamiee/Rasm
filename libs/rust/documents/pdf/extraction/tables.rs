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

use super::read_pages;
use super::text::{Reader, Text, coalesced, corners, intersects};
use crate::{Document, PageError, PdfError, frame};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Page {
    pub mut(self) text: Text,
    pub mut(self) tables: Vec<Table>,
    locations: Vec<Location>,
    headers: Vec<usize>,
}

impl Page {
    pub fn cells(&self) -> impl Iterator<Item = Cell<'_>> { (0..self.locations.len()).map(|index| self.cell(index)) }

    fn cell(&self, index: usize) -> Cell<'_> {
        let Location { table, row, slot, column, bounds, ranges } = &self.locations[index];
        let table = &self.tables[*table];
        let tag = table.tagged.as_ref().and_then(|tagged| tagged.cells.get(*row)?.get(*slot));
        Cell { page: self, table, source: &table.rows[*row].cells[*slot], tag, row: *row, column: *column, bounds: *bounds, ranges }
    }

    pub fn selection(&self, area: Rect) -> impl Iterator<Item = Cell<'_>> {
        let area = area.abs().intersect(self.text.size.to_rect());
        let window = corners(area);
        self.cells().filter(move |cell| {
            cell.bounds.is_some_and(|bounds| !area.intersect(bounds).is_zero_area()) && (cell.table.tagged.is_none() || cell.ranges.is_empty() || cell.regions().any(|quad| intersects(quad, window)))
        })
    }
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

impl Cell<'_> {
    pub fn regions(self) -> impl Iterator<Item = [Point; 4]> { self.ranges.iter().flat_map(move |bytes| self.page.text.regions(bytes.clone())) }

    pub fn headers(self) -> impl Iterator<Item = Self> {
        let headers = self.page.headers.iter().map(move |&index| self.page.cell(index)).filter(move |header| ptr::eq(header.table, self.table) && !ptr::eq(header.source, self.source));
        let named = headers.clone().filter_map(|header| Some((header.tag?.id.as_deref()?, header)));
        match self.tag.filter(|info| !info.headers.is_empty()) {
            Some(info) => Either::Left(info.headers.iter().filter_map(move |id| named.clone().find_map(|(name, header)| (name == id).then_some(header)))),
            None => Either::Right(headers.filter(move |header| header.covers(self))),
        }
    }

    fn covers(self, cell: Self) -> bool {
        let overlaps = |start: usize, span: u32, other: usize, extent: u32| start < other + extent as usize && other < start + span as usize;
        let row = || overlaps(self.row, self.source.rowspan, cell.row, cell.source.rowspan);
        let column = || overlaps(self.column, self.source.colspan, cell.column, cell.source.colspan);
        match self.tag.and_then(|info| info.scope) {
            Some(CellScope::Row) => row(),
            Some(CellScope::Column) => column(),
            Some(CellScope::Both) => row() || column(),
            None => self.table.rows[self.row].is_header && column(),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn pages<I>(document: &Document, indices: I, order: ReadingOrder, config: TableDetectionConfig) -> Result<impl Iterator<Item = Result<Page, PageError>>, PdfError>
where I: IntoIterator<Item = usize> {
    let reader = Reader::default();
    Ok(read_pages(document, indices, document.reader()?, move |engine, index, page| {
        let tables = engine.extract_tables_with_config(index, config.clone())?;
        let text = reader.read(engine, index, page, order)?;
        let mut scopes = tables
            .iter()
            .any(|table| table.tagged.is_some())
            .then(|| reader.context(engine, index))
            .transpose()?
            .flatten()
            .into_iter()
            .flat_map(|context| context.mcid_rows.iter().rev())
            .map(|((scope, mcid), _)| (*mcid, scope))
            .into_group_map();

        let (raw, size) = frame(page);
        let media = page.media_box();
        let sheet = raw.transform_rect_bbox(Rect::new(media.x0, media.y0, media.x1, media.y1));
        let scale = raw.determinant().abs().sqrt();
        let rotated = Affine::translate((sheet.x0, sheet.y1)) * Affine::scale_non_uniform(scale, -scale) * Affine::translate((-media.x0, -media.y0));
        let project = |bounds: geometry::Rect, applied: bool| {
            let transform = [raw, rotated][usize::from(applied)];
            let rect = Rect::from_origin_size((f64::from(bounds.x), f64::from(bounds.y)), (f64::from(bounds.width), f64::from(bounds.height)));
            transform.transform_rect_bbox(rect)
        };

        let glyphs = LazyCell::new(|| RTree::bulk_load(text.centers().map(|(point, bytes)| GeomWithData::new([point.x, point.y], bytes)).collect()));
        let mut marked = |id: &u32| {
            let scope = scopes.get_mut(id)?.pop()?;
            Some(text.marked(scope.clone(), *id))
        };
        let geometric = |area: Rect| glyphs.locate_in_envelope(AABB::from_corners([area.x0, area.y0], [area.x1, area.y1]));
        let glyph_ranges = |area: Option<Rect>| {
            let ranges = area.into_iter().flat_map(geometric).map(|glyph| glyph.data.clone()).sorted_unstable_by_key(|range| range.start);
            coalesced(ranges).collect::<Vec<_>>()
        };

        let cells = tables.iter().enumerate().flat_map(|(table, source)| placements(source).map(move |cell| (table, cell)));
        let locations = cells
            .map(|(table, (row, slot, column, cell, applied))| {
                let area = cell.bbox.map(|rect| project(rect, applied)).filter(|area| area.is_finite() && !area.is_zero_area());
                let ranges = match &tables[table].tagged {
                    Some(_) => cell.mcids.iter().filter_map(&mut marked).flatten().cloned().collect::<Vec<_>>(),
                    None if cell.text.is_empty() => Vec::new(),
                    None => glyph_ranges(area),
                };
                let tagged_bounds = || text.bounds(ranges.iter().cloned());
                let bounds = match &tables[table].tagged {
                    Some(_) => tagged_bounds().or(area),
                    None => area.or_else(tagged_bounds),
                }
                .map(|area| area.intersect(size.to_rect()))
                .filter(|area| !area.is_zero_area());
                Location { table, row, slot, column, bounds, ranges }
            })
            .collect::<Vec<_>>();

        let headers = locations
            .iter()
            .positions(|location| {
                let row = &tables[location.table].rows[location.row];
                row.is_header || row.cells[location.slot].is_header
            })
            .collect();
        Ok(Page { text, tables, locations, headers })
    }))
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
