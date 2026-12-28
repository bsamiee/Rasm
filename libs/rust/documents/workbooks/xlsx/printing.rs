use core::iter;
use core::ops::RangeInclusive;

use calamine::Dimensions;
use rust_xlsxwriter::{ColNum, Worksheet, XlsxError};

use crate::printing::{Page, Pagination, PaginationError};

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum PrintError {
    #[error(transparent)]
    Layout(#[from] PaginationError),
    #[error(transparent)]
    Write(#[from] XlsxError),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn worksheet(page: Page, heights: &[f64], groups: impl IntoIterator<Item = RangeInclusive<u32>>) -> Result<(Worksheet, Pagination), PrintError> {
    let Dimensions { start: (top, left), end: (bottom, right) } = page.area;
    let column = |col| ColNum::try_from(col).map_err(|_| XlsxError::RowColumnLimitError);
    let mut sheet = Worksheet::new();
    sheet.set_print_area(top, column(left)?, bottom, column(right)?)?;
    (10..=400).contains(&page.scale_percent).then_some(()).ok_or_else(|| XlsxError::ParameterError(format!("print scale {}% is outside Excel's 10–400% range", page.scale_percent)))?;

    let points_per_pixel = 0.75;
    let heights = heights
        .iter()
        .enumerate()
        .map(|(offset, &points)| {
            let stored = (points / points_per_pixel).round() * points_per_pixel;
            ((0.0..=409.0).contains(&points) && (stored > 0.0 || points <= 0.0))
                .then_some(stored)
                .ok_or(PaginationError::RowHeight { row: top.saturating_add(offset.saturating_cast::<u32>()), points })
        })
        .collect::<Result<Vec<_>, _>>()?;
    let pagination = Pagination::new(page, &heights, groups)?;
    sheet.set_page_breaks(pagination.breaks())?.set_print_scale(page.scale_percent);
    pagination.title_rows().map(|rows| sheet.set_repeat_rows(*rows.start(), *rows.end()).map(drop)).transpose()?;
    iter::zip(top..=bottom, heights).try_for_each(|(row, height)| sheet.set_row_height(row, height).map(drop))?;
    Ok((sheet, pagination))
}
