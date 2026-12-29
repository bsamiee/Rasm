use core::iter;

use formualizer_common::{RangeAddress, RangeArea, SheetAddressError, SheetId};
use formualizer_eval::engine::authority::geom::Rect;
use formualizer_eval::engine::{RecalcJobError, StepReport, TargetEvalDelta};

use super::Grid;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Frame<'step> {
    pub mut(super) grid: &'step Grid,
    pub mut(super) visible: &'step RangeAddress,
    pub mut(super) report: StepReport,
    pub(super) sheet: SheetId,
    pub(super) bounds: Rect,
    pub(super) repaint_all: bool,
}

impl Frame<'_> {
    #[must_use]
    pub fn pending(&self) -> TargetEvalDelta {
        let Rect { r0, c0, r1, c1 } = self.bounds;
        self.grid.engine.pending_cells_in_rect(self.sheet, r0, c0, r1, c1)
    }

    pub fn repaint(&self) -> impl Iterator<Item = RangeAddress> {
        let visible = self.repaint_all.then(|| self.visible.clone());
        let changes = (!self.repaint_all).then_some(&self.report.changed.delta.records);
        iter::chain(
            visible,
            changes.into_iter().flatten().filter(|record| record.sheet_id() == self.sheet).filter_map(|record| {
                let (r0, c0, r1, c1) = record.bounds();
                self.bounds.intersect(&Rect::new(r0, c0, r1, c1)).map(|region| RangeAddress {
                    sheet: self.visible.sheet.clone(),
                    start_row: region.r0 + 1,
                    start_col: region.c0 + 1,
                    end_row: region.r1 + 1,
                    end_col: region.c1 + 1,
                })
            }),
        )
    }
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum FrameError {
    #[error(transparent)]
    Job(#[from] RecalcJobError),
    #[error(transparent)]
    Address(#[from] SheetAddressError),
    #[error("unknown worksheet {0}")]
    Sheet(String),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn bounds(range: &RangeAddress) -> Result<Rect, SheetAddressError> {
    RangeArea::new(String::new(), Some(range.start_row), Some(range.start_col), Some(range.end_row), Some(range.end_col))?;
    Ok(Rect::new(range.start_row - 1, range.start_col - 1, range.end_row - 1, range.end_col - 1))
}
