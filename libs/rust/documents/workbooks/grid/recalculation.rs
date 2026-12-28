use core::borrow::Borrow;
use core::iter;
use core::mem::{self, DropGuard};
use core::task::{Poll, ready};

use formualizer_common::{CellAddress, RangeAddress, RangeArea, SheetAddressError, SheetId};
use formualizer_eval::engine::authority::geom::Rect;
use formualizer_eval::engine::{EvaluationStop, EvaluationTarget, RecalcJobError, RecalcJobOptions, StepReport, TargetEvalDelta};
use futures::{StreamExt, stream};
use futures_core::stream::{FusedStream, Stream};
use itertools::Either;

use super::Grid;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Frame<'step> {
    pub mut(self) grid: &'step Grid,
    pub mut(self) visible: &'step RangeAddress,
    pub mut(self) report: StepReport,
    sheet: SheetId,
    bounds: Rect,
    repaint_all: bool,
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

// --- [RECALCULATION] -------------------------------------------------------------------

impl Grid {
    pub fn recalculate<V, T>(
        &mut self,
        mut options: RecalcJobOptions,
        mut requests: impl Stream<Item = (V, EvaluationStop)> + Unpin,
        mut project: impl FnMut(Frame<'_>) -> T,
    ) -> Result<impl FusedStream<Item = Result<T, FrameError>>, FrameError>
    where
        V: Borrow<RangeAddress>,
    {
        let mut targets = mem::take(&mut options.initial_priority);
        targets.iter().try_for_each(|target| match target {
            EvaluationTarget::Cell { row, col, .. } => CellAddress::new(String::new(), *row, *col).map(drop),
            EvaluationTarget::Range(range) => bounds(range).map(|_| ()),
            _ => Ok(()),
        })?;
        let collect_deltas = options.collect_deltas;
        self.engine.begin_recalc(options)?;
        let mut job = Some(DropGuard::new(self, |grid| drop(grid.engine.cancel_recalc())));
        let mut previous = None;
        let mut step = move |grid: &mut Self, (viewport, stop): (V, EvaluationStop)| -> Result<T, FrameError> {
            let visible = viewport.borrow();
            let sheet = grid.engine.sheet_id(&visible.sheet).ok_or_else(|| FrameError::Sheet(visible.sheet.clone()))?;
            let bounds = bounds(visible)?;
            let location = (sheet, bounds);
            let moved = previous.replace(location) != Some(location);
            moved
                .then(|| {
                    targets.push(EvaluationTarget::Range(visible.clone()));
                    let priority = grid.engine.prioritize_recalc(&targets);
                    drop(targets.pop());
                    priority
                })
                .transpose()?;
            let report = grid.engine.step_recalc(stop)?;
            let repaint_all = moved || !collect_deltas || report.changed.overflow_sheets.contains(&sheet);
            Ok(project(Frame { grid, visible, report, sheet, bounds, repaint_all }))
        };
        Ok(StreamExt::fuse(stream::poll_fn(move |context| match job.as_mut() {
            None => Poll::Ready(None),
            Some(active) => {
                let response = ready!(requests.poll_next_unpin(context)).map(|request| step(active, request));
                drop(job.take_if(|grid| !matches!(response, Some(Ok(_))) || !grid.engine.has_active_recalc_job()));
                Poll::Ready(response)
            }
        })))
    }
}

fn bounds(range: &RangeAddress) -> Result<Rect, SheetAddressError> {
    RangeArea::new(String::new(), Some(range.start_row), Some(range.start_col), Some(range.end_row), Some(range.end_col))?;
    Ok(Rect::new(range.start_row - 1, range.start_col - 1, range.end_row - 1, range.end_col - 1))
}

// --- [VISIBLE CELLS] -------------------------------------------------------------------

impl Frame<'_> {
    #[must_use]
    pub fn pending(&self) -> TargetEvalDelta {
        let Rect { r0, c0, r1, c1 } = self.bounds;
        self.grid.engine.pending_cells_in_rect(self.sheet, r0, c0, r1, c1)
    }

    pub fn repaint(&self) -> impl Iterator<Item = RangeAddress> {
        if self.repaint_all { Either::Left(iter::once(self.visible.clone())) } else { Either::Right(self.report.changed.delta.records.iter().filter(|record| record.sheet_id() == self.sheet).filter_map(|record| {
            let (r0, c0, r1, c1) = record.bounds();
            self.bounds.intersect(&Rect::new(r0, c0, r1, c1)).map(|region| RangeAddress {
                sheet: self.visible.sheet.clone(),
                start_row: region.r0 + 1,
                start_col: region.c0 + 1,
                end_row: region.r1 + 1,
                end_col: region.c1 + 1,
            })
        })) }
    }
}
