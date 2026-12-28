use core::iter;
use core::ops::RangeInclusive;

use calamine::Dimensions;
use itertools::Itertools as _;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Page {
    pub area: Dimensions,
    pub repeated_rows: u32,
    pub printable_height_points: f64,
    pub scale_percent: u16,
}

#[derive(Debug, thiserror::Error)]
pub enum PaginationError {
    #[error("print area {0:?} cannot be represented")]
    Area(Dimensions),
    #[error("print area needs {expected} row heights, got {actual}")]
    Heights { expected: usize, actual: usize },
    #[error("the print area has {rows} rows and cannot repeat {repeated}")]
    Titles { rows: usize, repeated: u32 },
    #[error("printable height {0} must be positive and finite")]
    PrintableHeight(f64),
    #[error("print scale must be positive")]
    Scale,
    #[error("the repeated rows exceed the printable height")]
    TitlesTooTall,
    #[error("worksheet row {row} has an unrepresentable height of {points} points")]
    RowHeight { row: u32, points: f64 },
    #[error("worksheet row {0} is taller than the space available on a page")]
    RowTooTall(u32),
    #[error("row group {0:?} must lie in the printed rows below the titles")]
    Group(RangeInclusive<u32>),
}

#[derive(Debug)]
pub struct Pagination {
    page: Page,
    breaks: Vec<u32>,
}

impl Pagination {
    pub fn new(page: Page, heights: &[f64], groups: impl IntoIterator<Item = RangeInclusive<u32>>) -> Result<Self, PaginationError> {
        let Page { area: area @ Dimensions { start: (top, left), end: (bottom, right) }, repeated_rows, printable_height_points, scale_percent } = page;
        (top <= bottom && left <= right).then_some(()).ok_or(PaginationError::Area(area))?;
        let count = usize::try_from(u64::from(bottom - top) + 1).map_err(|_| PaginationError::Area(area))?;
        (heights.len() == count).then_some(()).ok_or(PaginationError::Heights { expected: count, actual: heights.len() })?;
        (repeated_rows as usize <= count).then_some(()).ok_or(PaginationError::Titles { rows: count, repeated: repeated_rows })?;
        (printable_height_points.is_finite() && printable_height_points > 0.0).then_some(()).ok_or(PaginationError::PrintableHeight(printable_height_points))?;
        (scale_percent > 0).then_some(()).ok_or(PaginationError::Scale)?;
        iter::zip(top..=bottom, heights).try_for_each(|(row, &points)| (points.is_finite() && points >= 0.0).then_some(()).ok_or(PaginationError::RowHeight { row, points }))?;

        let scale = f64::from(scale_percent) / 100.0;
        let sum = |points: &[f64]| points.iter().map(|height| height * scale).fold((0.0, 0.0), add).0;
        let titles = sum(&heights[..repeated_rows as usize]);
        fits(titles, printable_height_points).then_some(()).ok_or(PaginationError::TitlesTooTall)?;
        let fits_page = |height| fits(height, printable_height_points);

        let body = top.checked_add(repeated_rows);
        let mut groups = groups
            .into_iter()
            .map(|group| if body.is_some_and(|first| first <= *group.start() && !group.is_empty() && *group.end() <= bottom) { Ok(group) } else { Err(PaginationError::Group(group)) })
            .collect::<Result<Vec<_>, _>>()?;
        groups.sort_unstable_by_key(|group| *group.start());
        let mut groups = groups
            .into_iter()
            .coalesce(|first, next| match next.start().cmp(first.end()) {
                core::cmp::Ordering::Greater => Err((first, next)),
                core::cmp::Ordering::Equal | core::cmp::Ordering::Less => Ok(*first.start()..=*first.end().max(next.end())),
            })
            .peekable();

        let index = |row| (row - top) as usize;
        let breaks = body
            .into_iter()
            .flat_map(|first| first..=bottom)
            .scan(None, |covered, row| {
                let group = groups.next_if(|group| *group.start() == row).map(|group| {
                    let end = *group.end();
                    (end, sum(&heights[index(row)..=index(end)]))
                });
                Some(match group {
                    Some((end, height)) if fits_page(titles + height) => {
                        *covered = Some(end);
                        Some((row, height))
                    }
                    _ => (!covered.is_some_and(|end| row <= end)).then(|| (row, heights[index(row)] * scale)),
                })
            })
            .flatten()
            .scan((titles, 0.0), |occupied, (row, height)| {
                let next = add(*occupied, height);
                Some(match (fits_page(next.0), fits_page(titles + height)) {
                    (_, false) => Some(Err(PaginationError::RowTooTall(row))),
                    (false, true) => {
                        *occupied = add((titles, 0.0), height);
                        Some(Ok(row))
                    }
                    (true, true) => {
                        *occupied = next;
                        None
                    }
                })
            })
            .flatten()
            .collect::<Result<Vec<_>, _>>()?;
        Ok(Self { page, breaks })
    }

    #[must_use]
    pub const fn page(&self) -> Page { self.page }

    #[must_use]
    pub const fn breaks(&self) -> &[u32] { self.breaks.as_slice() }

    #[must_use]
    pub fn title_rows(&self) -> Option<RangeInclusive<u32>> {
        let top = self.page.area.start.0;
        self.page.repeated_rows.checked_sub(1).map(|last| top..=top + last)
    }

    pub fn pages(&self) -> impl Iterator<Item = RangeInclusive<u32>> + '_ {
        let Dimensions { start: (top, _), end: (bottom, _) } = self.page.area;
        iter::zip(iter::once(top).chain(self.breaks.iter().copied()), self.breaks.iter().map(|next| next - 1).chain(iter::once(bottom))).map(|(first, last)| first..=last)
    }

    #[cfg(feature = "ods")]
    pub fn set_ods_print_ranges(&self, sheet: &mut spreadsheet_ods::Sheet) {
        let Dimensions { start: (_, left), end: (_, right) } = self.page.area;
        sheet.clear_print_ranges();
        self.pages().map(|rows| spreadsheet_ods::CellRange::local(*rows.start(), left, *rows.end(), right)).for_each(|area| sheet.add_print_range(area));
        match self.title_rows() {
            Some(rows) => {
                let empty = {
                    let contents = &*sheet;
                    iter::successors(Some(*rows.start()), |&row| row.checked_add(contents.row_repeat(row).max(1)))
                        .take_while(|row| rows.contains(row))
                        .filter(|&row| contents.range((row, 0)..=(row, u32::MAX)).next().is_none())
                        .collect::<Vec<_>>()
                };
                sheet.set_header_rows(*rows.start(), *rows.end());
                empty.into_iter().for_each(|row| sheet.set_value(row, left, spreadsheet_ods::Value::Empty));
            }
            None => sheet.clear_header_rows(),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fn add((sum, error): (f64, f64), value: f64) -> (f64, f64) {
    let corrected = value - error;
    let next = sum + corrected;
    (next, (next - sum) - corrected)
}

const fn fits(points: f64, budget: f64) -> bool { points.is_finite() && points <= budget.next_up() }
