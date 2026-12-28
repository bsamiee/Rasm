use core::assert_matches;
use core::panic::Location;
use core::pin::pin;
use core::task::{Context, Poll, Waker};
use core::time::Duration;

use formualizer_common::{CellAddress, LiteralValue, RangeAddress, SheetAddressError};
use formualizer_eval::engine::{CancelToken, EvalConfig, EvaluationStop, RecalcJobError, RecalcJobOptions, StepPhase};
use formualizer_parse::parser::parse;
use futures::executor::block_on;
use futures::{Stream, StreamExt, TryStreamExt, stream};
use rasm_workbooks::grid::Grid;
use rasm_workbooks::grid::recalculation::FrameError;
use rstest::rstest;

use crate::errors::Failure;

// --- [MODEL] ---------------------------------------------------------------------------

fn dashboard() -> Result<Grid, Failure> {
    let mut grid = Grid::new(EvalConfig { family_execution: false, ..EvalConfig::default() });
    let engine = grid.engine_mut();
    engine.set_cell_value("Dashboard", 1, 1, LiteralValue::Number(4.0))?;
    assert_eq!(engine.bulk_set_formulas("Dashboard", vec![(19, 4, parse("=A1*2")?), (19, 7, parse("=A1*9")?)])?, 2);
    Ok(grid)
}

fn cell(column: u32) -> RangeAddress { CellAddress { sheet: "Dashboard".into(), row: 19, column }.into() }

fn collect<T>(frames: impl Stream<Item = Result<T, FrameError>>) -> Result<Vec<T>, FrameError> { block_on(TryStreamExt::try_collect(frames)) }

// --- [VIEWPORT] ------------------------------------------------------------------------

#[test]
fn scrolling_prioritizes_the_new_view_without_restarting_the_schedule_on_each_tick() -> Result<(), Failure> {
    let mut grid = dashboard()?;
    let engine = grid.engine_mut();
    engine.set_cell_value("Archive", 1, 1, LiteralValue::Number(10.0))?;
    let archive = (2..=513).map(|row| parse(format!("=A1+{row}")).map(|formula| (row, 1, formula))).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(engine.bulk_set_formulas("Archive", archive)?, 512);
    let [first, second] = [4, 7].map(cell);
    let tick = EvaluationStop::after(Duration::ZERO);
    let requests = stream::iter([(&first, tick.clone()), (&second, tick.clone()), (&second, tick), (&second, EvaluationStop::none()), (&first, EvaluationStop::none())]);
    let frames = grid.recalculate(RecalcJobOptions::default(), requests, |frame| {
        let value = frame.grid.engine().get_cell_value(&frame.visible.sheet, frame.visible.start_row, frame.visible.start_col);
        let pending = frame.pending().records.into_iter().map(|record| record.bounds()).collect::<Vec<_>>();
        (value, pending, frame.repaint().collect::<Vec<_>>(), frame.report)
    })?;
    let observed = collect(frames)?;
    let [initial, scrolled, (value, pending, paint, installed), (_, _, remaining, finished)] = observed.as_array().ok_or(Location::caller())?;
    assert_eq!(initial.1, [(18, 3, 18, 3)]);
    assert_eq!(initial.2, [first]);
    assert_eq!(scrolled.1, [(18, 6, 18, 6)]);
    assert_eq!(scrolled.2, core::slice::from_ref(&second));
    assert_eq!(value, &Some(LiteralValue::Number(36.0)));
    assert_eq!(pending.as_slice(), []);
    assert_eq!(paint.as_slice(), [second]);
    assert_eq!((installed.phase, installed.step_computed_vertices), (StepPhase::Evaluating, 1));
    assert_eq!((finished.phase, finished.result.as_ref().map(|result| result.computed_vertices)), (StepPhase::Finished, Some(514)));
    assert_eq!(remaining.as_slice(), []);
    assert_eq!(grid.engine().get_cell_value("Archive", 513, 1), Some(LiteralValue::Number(523.0)));
    Ok(())
}

#[rstest]
#[case::clip_run(true, usize::MAX, 4)]
#[case::overflow(true, 0, 5)]
#[case::without_deltas(false, usize::MAX, 5)]
fn repaint_clips_native_runs_and_recovers_the_visible_area_when_deltas_are_unavailable(#[case] track_deltas: bool, #[case] limit: usize, #[case] last_column: u32) -> Result<(), Failure> {
    let mut grid = dashboard()?;
    assert_eq!(grid.engine_mut().bulk_set_formulas("Dashboard", vec![(18, 4, parse("=A1*3")?), (20, 4, parse("=A1*4")?)])?, 2);
    let visible = RangeAddress { start_row: 18, end_col: 5, ..cell(4) };
    let mut options = RecalcJobOptions::default();
    options.collect_deltas = track_deltas;
    options.max_delta_records = limit;
    let requests = stream::iter([(&visible, EvaluationStop::after(Duration::ZERO)), (&visible, EvaluationStop::none())]);
    let frames = grid.recalculate(options, requests, |frame| frame.repaint().collect::<Vec<_>>())?;
    assert_eq!(collect(frames)?, [vec![visible.clone()], vec![RangeAddress { end_col: last_column, ..visible }]]);
    Ok(())
}

// --- [LIFETIME] ------------------------------------------------------------------------

#[test]
fn dropping_a_suspended_consumer_keeps_installed_work_and_releases_the_grid_for_an_edit() -> Result<(), Failure> {
    let mut grid = dashboard()?;
    {
        let ticks = stream::iter([(); 3]);
        let requests = pin!(StreamExt::chain(StreamExt::then(ticks, async |()| (cell(7), EvaluationStop::after(Duration::ZERO))), stream::pending()));
        let mut frames = pin!(grid.recalculate(RecalcJobOptions::default(), requests, |frame| frame.report.phase)?);
        assert_eq!(collect(StreamExt::take(frames.as_mut(), 3))?, [StepPhase::Scheduling, StepPhase::Scheduling, StepPhase::Evaluating]);
        assert_matches!(Stream::poll_next(frames.as_mut(), &mut Context::from_waker(Waker::noop())), Poll::Pending)
    };
    assert_eq!(grid.engine().get_cell_value("Dashboard", 19, 7), Some(LiteralValue::Number(36.0)));
    grid.engine_mut().set_cell_value("Dashboard", 1, 1, LiteralValue::Number(6.0))?;
    grid.engine_mut().evaluate_all()?;
    assert_eq!(grid.engine().get_cell_value("Dashboard", 19, 7), Some(LiteralValue::Number(54.0)));
    Ok(())
}

#[test]
fn cancellation_ends_demand_and_failed_admission_keeps_the_foreign_job() -> Result<(), Failure> {
    let mut grid = dashboard()?;
    let token = CancelToken::new();
    let requests = || stream::iter([(cell(7), EvaluationStop::cancel(token.clone())), (cell(4), EvaluationStop::none())]);
    grid.engine_mut().begin_recalc(RecalcJobOptions::default()).map_err(FrameError::from)?;
    assert_matches!(grid.recalculate(RecalcJobOptions::default(), requests(), |frame| frame.report).err(), Some(FrameError::Job(RecalcJobError::AlreadyPending { explicit: true })));
    assert_eq!(grid.engine_mut().cancel_recalc().map(|report| report.phase), Some(StepPhase::Cancelled));
    token.cancel();
    let frames = grid.recalculate(RecalcJobOptions::default(), requests(), |frame| (frame.report.phase, frame.report.step_computed_vertices))?;
    assert_eq!(collect(frames)?, [(StepPhase::Cancelled, 0)]);
    assert_eq!(grid.engine_mut().evaluate_cell("Dashboard", 19, 4)?, Some(LiteralValue::Number(8.0)));
    Ok(())
}

#[test]
fn invalid_viewport_ends_the_job_before_the_engine_converts_one_based_ranges() -> Result<(), Failure> {
    let mut grid = dashboard()?;
    let requests = stream::iter([(RangeAddress { start_row: 0, ..cell(4) }, EvaluationStop::none()), (cell(7), EvaluationStop::none())]);
    let frames = grid.recalculate(RecalcJobOptions::default(), requests, |frame| frame.report.phase)?;
    assert_matches!(block_on(StreamExt::collect::<Vec<_>>(frames)), deref!([Err(FrameError::Address(SheetAddressError::ZeroIndex))]));
    assert_eq!(grid.engine_mut().evaluate_cell("Dashboard", 19, 7)?, Some(LiteralValue::Number(36.0)));
    Ok(())
}
