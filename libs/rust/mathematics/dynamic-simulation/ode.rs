use core::num::NonZero;

use diffsol::{
    AdjointOdeSolverMethod, CheckpointingPath, Context as _, DefaultDenseMatrix, DefaultSolver, DenseMatrix, DiffsolError, NonLinearOp as _, OdeEquations, OdeEquationsAdjoint, OdeEquationsImplicit,
    OdeEquationsImplicitAdjoint, OdeEquationsImplicitSens, OdeSolverMethod, OdeSolverProblem, OdeSolverState, OdeSolverStopReason, SensitivitiesOdeSolverMethod, Vector as _, VectorRef,
    VectorViewMut as _,
};
use diffsol_la::matrix::MatrixRef;
use itertools::Itertools as _;
use nalgebra::{DMatrix, DMatrixView};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use uom::si::f64::Time;
use uom::si::time::second;

use crate::{DynamicsError, Grid, Stop, Trajectory};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Method {
    #[default]
    Bdf,
    TrBdf2,
    Esdirk34,
    Tsit45,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOLVERS]

pub fn trajectory<Eqn>(problem: &OdeSolverProblem<Eqn>, method: Method, grid: &Grid) -> Result<Trajectory, DynamicsError>
where
    Eqn: OdeEquationsImplicit<T = f64>,
    Eqn::V: DefaultDenseMatrix<T = f64, C = Eqn::C>,
    Eqn::M: DefaultSolver,
    for<'vector> &'vector Eqn::V: VectorRef<Eqn::V>,
    for<'matrix> &'matrix Eqn::M: MatrixRef<Eqn::M>,
{
    fn dense<'problem, Eqn, Solver>(mut solver: Solver, grid: &Grid) -> Result<Trajectory, DynamicsError>
    where
        Eqn: OdeEquationsImplicit<T = f64> + 'problem,
        Eqn::V: DefaultDenseMatrix,
        Solver: OdeSolverMethod<'problem, Eqn>,
    {
        let (values, reason) = solver.solve_dense(&t_eval(grid.as_ref()))?;
        recorded(grid, reason, values, [], |_, _| ()).map(|(trajectory, _)| trajectory)
    }
    match method {
        Method::Bdf => dense::<Eqn, _>(problem.bdf::<<Eqn::M as DefaultSolver>::LS>()?, grid),
        Method::TrBdf2 => dense::<Eqn, _>(problem.tr_bdf2::<<Eqn::M as DefaultSolver>::LS>()?, grid),
        Method::Esdirk34 => dense::<Eqn, _>(problem.esdirk34::<<Eqn::M as DefaultSolver>::LS>()?, grid),
        Method::Tsit45 => dense::<Eqn, _>(problem.tsit45()?, grid),
    }
}

pub fn sensitivities<Eqn>(problem: &OdeSolverProblem<Eqn>, method: Method, grid: &Grid) -> Result<(Trajectory, Vec<DMatrix<f64>>), DynamicsError>
where
    Eqn: OdeEquationsImplicitSens<T = f64>,
    Eqn::V: DefaultDenseMatrix<T = f64, C = Eqn::C>,
    Eqn::M: DefaultSolver,
    for<'vector> &'vector Eqn::V: VectorRef<Eqn::V>,
    for<'matrix> &'matrix Eqn::M: MatrixRef<Eqn::M>,
{
    fn dense<'problem, Eqn, Solver>(mut solver: Solver, grid: &Grid) -> Result<(Trajectory, Vec<DMatrix<f64>>), DynamicsError>
    where
        Eqn: OdeEquationsImplicitSens<T = f64> + 'problem,
        Eqn::V: DefaultDenseMatrix,
        Eqn::M: DefaultSolver,
        Solver: SensitivitiesOdeSolverMethod<'problem, Eqn>,
    {
        let (values, sensitivities, reason) = solver.solve_dense_sensitivities(&t_eval(grid.as_ref()))?;
        recorded(grid, reason, values, sensitivities, |_, _| ())
    }
    match method {
        Method::Bdf => dense::<Eqn, _>(problem.bdf_sens::<<Eqn::M as DefaultSolver>::LS>()?, grid),
        Method::TrBdf2 => dense::<Eqn, _>(problem.tr_bdf2_sens::<<Eqn::M as DefaultSolver>::LS>()?, grid),
        Method::Esdirk34 => dense::<Eqn, _>(problem.esdirk34_sens::<<Eqn::M as DefaultSolver>::LS>()?, grid),
        Method::Tsit45 => dense::<Eqn, _>(problem.tsit45_sens()?, grid),
    }
}

pub fn gradient<Eqn>(
    problem: &OdeSolverProblem<Eqn>,
    method: Method,
    grid: &Grid,
    max_steps_between_checkpoints: Option<usize>,
    cotangents: impl FnOnce(&Trajectory) -> Vec<DMatrix<f64>>,
) -> Result<(Trajectory, DMatrix<f64>), DynamicsError>
where
    Eqn: OdeEquationsImplicitAdjoint<T = f64> + OdeEquationsAdjoint,
    Eqn::V: DefaultDenseMatrix<T = f64, C = Eqn::C>,
    Eqn::M: DefaultSolver,
    for<'vector> &'vector Eqn::V: VectorRef<Eqn::V>,
    for<'matrix> &'matrix Eqn::M: MatrixRef<Eqn::M>,
{
    fn adjoint<'problem, Eqn, Solver, Adjoint>(
        mut forward: Solver,
        backward: impl FnOnce(CheckpointingPath<Eqn, Solver::State>, Solver, Option<usize>) -> Result<Adjoint, DiffsolError>,
        (grid, checkpoints, cotangents): (&Grid, Option<usize>, impl FnOnce(&Trajectory) -> Vec<DMatrix<f64>>),
    ) -> Result<(Trajectory, DMatrix<f64>), DynamicsError>
    where
        Eqn: OdeEquationsImplicitAdjoint<T = f64> + OdeEquationsAdjoint + 'problem,
        Eqn::V: DefaultDenseMatrix<T = f64, C = Eqn::C>,
        Eqn::M: DefaultSolver,
        Solver: OdeSolverMethod<'problem, Eqn>,
        Adjoint: AdjointOdeSolverMethod<'problem, Eqn, Solver>,
    {
        let mut evaluated = t_eval(grid.as_ref());
        let (path, values, reason) = forward.solve_dense_with_checkpointing(&evaluated, checkpoints)?;
        let (trajectory, _) = recorded(grid, reason, values, [], |values, column| {
            let state = forward.state();
            let mut view = values.column_mut(column);
            match (forward.problem().integrate_out, forward.problem().eqn.out()) {
                (true, _) => view.copy_from(state.g),
                (false, Some(out)) => view.copy_from(&out.call(state.y, state.t)),
                (false, None) => view.copy_from(state.y),
            }
        })?;

        let held = cotangents(&trajectory);
        let context = forward.problem().context();
        let outputs = trajectory.values.nrows() / context.nbatch();
        let integrated = forward.problem().integrate_out.then_some(outputs);
        integrated.map_or(!held.is_empty(), |integrated| held.is_empty() || held.len() == integrated).ok_or(DynamicsError::Cotangents { found: held.len(), integrated })?;
        held.iter()
            .positions(|cotangent| cotangent.shape() != trajectory.values.shape() || cotangent.iter().any(|entry| !entry.is_finite()))
            .try_into_nonempty_iter()
            .map(NonEmptyIterator::collect::<NEVec<_>>)
            .map_or(Ok(()), |lanes| Err(DynamicsError::CotangentValues { lanes, shape: trajectory.values.shape() }))?;
        let lanes = held
            .into_iter()
            .map(|cotangent| {
                let (columns, batches) = (cotangent.ncols(), context.nbatch());
                let packed = |index| {
                    let column = index / outputs;
                    cotangent[(column / columns * outputs + index % outputs, column % columns)]
                };
                let data = match batches {
                    1 => cotangent.data.into(),
                    _ => Vec::from_fn(cotangent.len(), packed),
                };
                <Eqn::V as DefaultDenseMatrix>::M::from_vec(outputs, columns, data, context.clone())
            })
            .collect::<Vec<_>>();

        let count = NonZero::new(lanes.len());
        match count {
            Some(_) => {
                let last = trajectory.times.len() - 1;
                evaluated.truncate(last + 1);
                evaluated[last] = trajectory.times[last].get::<second>();
            }
            None => evaluated.clear(),
        }
        let (state, _) = backward(path, forward, count.map(NonZero::get))?.solve_adjoint_backwards_pass(&evaluated, &lanes.iter().collect::<Vec<_>>())?;
        let sg = OdeSolverState::as_ref(&state).sg;
        let gradient = DMatrix::from_vec(sg.len(), sg.context().nbatch(), sg.clone_as_vec());
        gradient.iter().all(|entry| entry.is_finite()).ok_or(DynamicsError::Diverged { time: None })?;
        Ok((trajectory, gradient))
    }
    let objective = (grid, max_steps_between_checkpoints, cotangents);
    match method {
        Method::Bdf => adjoint::<Eqn, _, _>(
            problem.bdf::<<Eqn::M as DefaultSolver>::LS>()?,
            |path, forward, lanes| problem.bdf_solver_adjoint::<<Eqn::M as DefaultSolver>::LS, _>(path, Some(forward), lanes),
            objective,
        ),
        Method::TrBdf2 => adjoint::<Eqn, _, _>(
            problem.tr_bdf2::<<Eqn::M as DefaultSolver>::LS>()?,
            |path, forward, lanes| problem.tr_bdf2_solver_adjoint::<<Eqn::M as DefaultSolver>::LS, _>(path, Some(forward), lanes),
            objective,
        ),
        Method::Esdirk34 => adjoint::<Eqn, _, _>(
            problem.esdirk34::<<Eqn::M as DefaultSolver>::LS>()?,
            |path, forward, lanes| problem.esdirk34_solver_adjoint::<<Eqn::M as DefaultSolver>::LS, _>(path, Some(forward), lanes),
            objective,
        ),
        Method::Tsit45 => adjoint::<Eqn, _, _>(problem.tsit45()?, |path, forward, lanes| problem.tsit45_solver_adjoint(path, Some(forward), lanes), objective),
    }
}

fn t_eval(instants: &[Time]) -> Vec<f64> { instants.iter().map(Time::get::<second>).collect() }

// --- [PARAMETER_SWEEPS]

#[must_use]
pub fn sweep<Eqn, Output>(
    build: impl Fn() -> Result<OdeSolverProblem<Eqn>, DynamicsError> + Sync,
    solve: impl Fn(&OdeSolverProblem<Eqn>) -> Result<Output, DynamicsError> + Sync,
    design: DMatrixView<'_, f64>,
) -> Vec<Result<Output, DynamicsError>>
where
    Eqn: OdeEquations<T = f64>,
    Output: Send,
{
    (0..design.ncols())
        .into_par_iter()
        .map_init(
            || None,
            |slot, column| {
                let (problem, parameters) = slot.get_or_try_insert_with(|| {
                    let problem = build()?;
                    let parameters = Eqn::V::zeros(problem.eqn.nparams(), problem.context().clone());
                    Ok::<_, DynamicsError>((problem, parameters))
                })?;

                let scenario = design.column(column);
                let (expected, found) = (parameters.total_len(), scenario.nrows());
                (found == expected).ok_or(DynamicsError::Parameters { expected, found })?;
                scenario
                    .iter()
                    .positions(|parameter| !parameter.is_finite())
                    .try_into_nonempty_iter()
                    .map(NonEmptyIterator::collect::<NEVec<_>>)
                    .map_or(Ok(()), |rows| Err(DynamicsError::Design { column, rows }))?;

                parameters.for_each_batch_host([], |lane, [], index| {
                    let start = index * lane.len();
                    lane.copy_from_slice(&scenario.as_slice()[start..start + lane.len()]);
                });
                problem.eqn.set_params(parameters);
                solve(problem)
            },
        )
        .collect()
}

// --- [OUTPUTS]

fn recorded<M>(
    grid: &Grid,
    reason: OdeSolverStopReason<f64>,
    mut values: M,
    sensitivities: impl IntoIterator<Item = M>,
    terminal_output: impl FnOnce(&mut M, usize),
) -> Result<(Trajectory, Vec<DMatrix<f64>>), DynamicsError>
where
    M: DenseMatrix<T = f64>,
{
    let (times, stop) = match reason {
        OdeSolverStopReason::RootFound(root, function) => {
            let root = Time::new::<second>(root);
            let instants: &[Time] = grid.as_ref();
            let requested = &instants[..instants.partition_point(|&instant| instant <= root)];
            let added = Some(root).filter(|&root| requested.last().copied() != Some(root)).inspect(|_| terminal_output(&mut values, requested.len()));
            (requested.iter().copied().chain(added).collect(), Some(Stop::Root { function }))
        }
        OdeSolverStopReason::InternalTimestep | OdeSolverStopReason::TstopReached => (grid.as_ref().clone(), None),
    };
    let rows = values.nrows() * values.context().nbatch();
    let mut column = M::V::zeros(values.nrows(), values.context().clone());
    let mut selected = |matrix: M, invalid: &mut usize| {
        let mut data = Vec::with_capacity(rows * times.len());
        (0..times.len()).for_each(|index| {
            column.copy_from_view(&matrix.column(index));
            let start = data.len();
            column.for_each_batch_host([], |lane, [], _| data.extend_from_slice(lane));
            *invalid = match *invalid {
                first if index < first && !data[start..].iter().copied().all(f64::is_finite) => index,
                first => first,
            };
        });
        DMatrix::from_vec(rows, times.len(), data)
    };
    let mut invalid = times.len();
    let values = selected(values, &mut invalid);
    let sensitivities = sensitivities.into_iter().map(|matrix| selected(matrix, &mut invalid)).collect();
    times.get(invalid).map_or(Ok(()), |&time| Err(DynamicsError::Diverged { time: Some(time) }))?;
    Ok((Trajectory { times, values, stop }, sensitivities))
}
