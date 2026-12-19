use core::iter;
use core::range::RangeInclusive;

use clarabel::algebra::{BlockConcatenate as _, CscMatrix, MatrixMathMut as _};
use clarabel::solver::DefaultSettings;
use clarabel::solver::SupportedConeT::{NonnegativeConeT, ZeroConeT};
use good_lp::{Constraint, Expression, SolutionStatus, Variable, highs};
use itertools::{Itertools as _, iproduct};
use nalgebra::{DMatrix, DVector, DVectorView};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_optimization::conic::{Block, Update, solve};
use rasm_optimization::linear::{Coverage, Integrality, Resource, allocation};
use rasm_optimization::pareto::rank;
use strum::{IntoStaticStr, VariantArray};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Coupling {
    Sparse,
    DensePanel,
}

impl Coupling {
    fn coefficients(self, variables: usize) -> DMatrix<f64> {
        DMatrix::from_fn(COUPLED_ROWS, variables, |row, column| match self {
            Self::Sparse if column % COUPLED_ROWS != row => 0.0,
            Self::Sparse | Self::DensePanel => 0.5 + ((row * 3 + column * 7) % 8) as f64 / 8.0,
        })
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Start {
    Cold,
    #[strum(serialize = "warm-start")]
    Warm,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const VARIABLES: [usize; 2] = [100, 10_000];
const SITES: usize = 10;
const COUPLED_ROWS: usize = 4;
const FRONTS: usize = 20;
const TOLERANCE: f64 = 1.0e-6;

// --- [MODELS] --------------------------------------------------------------------------

struct Assignment {
    capacities: DVector<f64>,
    constraints: Vec<(Vec<(usize, f64)>, f64)>,
    objective: f64,
    coverage: Coverage,
    costs: DMatrix<f64>,
    demands: DMatrix<f64>,
    optimum: DMatrix<f64>,
}

impl Assignment {
    fn coupled_limits(&self, shares: &DMatrix<Variable>) -> Vec<Constraint> {
        self.constraints
            .iter()
            .map(|(terms, budget)| {
                let mut expression = Expression::with_capacity(terms.len());
                terms.iter().for_each(|&(column, weight)| expression.add_mul(weight, shares[column]));
                expression.leq(*budget)
            })
            .collect()
    }
}

struct Planted {
    objective: f64,
    point: DVector<f64>,
    budgets: DVector<f64>,
}

struct Quadratic {
    curvature: CscMatrix<f64>,
    linear: Vec<f64>,
    blocks: [Block; 2],
    updates: Vec<Update>,
    weights: DMatrix<f64>,
    planted: Vec<Planted>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn fronts(points: usize) -> impl Fn(usize) -> (usize, usize) {
    move |point| {
        let slot = point * 37 % points;
        (slot % FRONTS, slot / FRONTS)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Coupling::VARIANTS, VARIABLES),
        |(&coupling, variables)| Id::new("lp", coupling.into(), Size::new(variables.strict_cast::<u64>(), "variables")),
        |(&coupling, variables)| {
            let items = variables / SITES;
            let optimum = DMatrix::from_fn(items, SITES, |item, site| f64::from(site == (item * 7 + 3) % SITES));
            let demands = DMatrix::from_fn(items, SITES, |item, site| 1.0 + ((item + site) % 4) as f64 / 4.0);
            let weights = coupling.coefficients(variables);
            let costs = DMatrix::from_fn(items, SITES, |item, site| {
                let shadow = demands[(item, site)].mul_add(0.5, weights.column(site * items + item).sum() * 0.25);
                5.0 - optimum[(item, site)] - shadow
            });
            let budgets = &weights * DVectorView::from_slice(optimum.as_slice(), variables);
            let constraints = iter::zip(weights.row_iter(), budgets.iter()).map(|(row, &budget)| (row.iter().copied().enumerate().filter(|&(_, weight)| weight != 0.0).collect(), budget)).collect();
            Assignment {
                capacities: DVector::from_fn(SITES, |site, _| demands.column(site).dot(&optimum.column(site))),
                constraints,
                objective: costs.component_mul(&optimum).sum(),
                coverage: must(Coverage::try_new(RangeInclusive { start: 1.0, last: 1.0 })),
                costs,
                demands,
                optimum,
            }
        },
        |assignment| {
            allocation(
                assignment.costs.as_view(),
                &[Resource { demands: assignment.demands.as_view(), capacities: assignment.capacities.as_view() }],
                assignment.coverage,
                Integrality::Continuous,
                highs,
                |_, shares| (Expression::default(), assignment.coupled_limits(shares)),
                |model| Ok(model.set_threads(1)),
            )
        },
        |assignment, solution| {
            let solution = solution.as_ref().map_err(Refused::joining("LP solves"))?;
            Refused::unless(matches!(solution.status, SolutionStatus::Optimal) && solution.duals.is_some(), "LP reaches an optimum with duals")?;
            Refused::unless(solution.shares.shape() == assignment.optimum.shape(), "LP shares cover every item and site")?;
            iter::zip(solution.shares.iter(), assignment.optimum.iter()).try_for_each(|(&actual, &expected)| Refused::near(actual, expected, TOLERANCE, "LP recovers the planted optimum"))?;
            Refused::near(solution.objective, assignment.objective, TOLERANCE, "LP reaches the planted objective")?;
            Ok(digest(iter::once(solution.objective).chain(solution.shares.iter().copied()).map(f64::to_le_bytes)))
        },
    )
    .chain(Case::new(
        iproduct!(Start::VARIANTS, VARIABLES),
        |(&start, variables)| Id::new("qp", start.into(), Size::new(variables.strict_cast::<u64>(), "variables")),
        |(&start, variables)| {
            let panel = variables.min(100);
            let (rows, entries) = (0..panel).flat_map(|column| (0..=column).map(move |row| (row, f64::from(row == column) + (panel as f64).recip()))).unzip();
            let starts = (0..=panel).map(|column| column * (column + 1) / 2).collect();
            let block = CscMatrix::new(panel, panel, starts, rows, entries);
            let curvature = must(CscMatrix::blockdiag(&vec![&block; variables / panel]).or_refuse("quadratic panels assemble"));
            let weights = Coupling::Sparse.coefficients(variables);
            let constraints = weights.nrows();
            let coefficients = &weights;
            let equality = CscMatrix::from((0..constraints).map(|row| (0..variables).map(move |column| &coefficients[(row, column)])));
            let mut negative_identity = CscMatrix::identity(variables);
            negative_identity.negate();
            let nonnegative = must(Block::new(NonnegativeConeT(variables), negative_identity, vec![0.0; variables]));
            let solves: usize = match start {
                Start::Cold => 1,
                Start::Warm => 2,
            };
            let scenario = |solve| {
                let shift = solve * 3;
                let scale = (variables as f64).sqrt().recip();
                let point = DVector::from_fn(variables, |index, _| scale * (1.0 + ((index + shift) % 8) as f64 / 8.0));
                let means = point.as_slice().chunks_exact(panel).flat_map(|chunk| iter::repeat_n(chunk.iter().sum::<f64>() / panel as f64, panel));
                let gradient = DVector::from_iterator(variables, iter::zip(point.iter(), means).map(|(&value, mean)| value + mean));
                let budgets = &weights * &point;
                let costs = -&gradient - weights.transpose() * DVector::from_element(constraints, 0.125 * scale);
                let conditions = must(Block::new(ZeroConeT(constraints), equality.clone(), budgets.as_slice().to_vec()));
                let objective = 0.5_f64.mul_add(point.dot(&gradient), costs.dot(&point));
                (costs.as_slice().to_vec(), conditions, Planted { objective, point, budgets })
            };
            let (linear, base, expected) = scenario(0);
            let (updates, shifted): (Vec<_>, Vec<_>) = (1..solves)
                .map(|solve| {
                    let (costs, conditions, optimum) = scenario(solve);
                    (Update { linear: costs, blocks: vec![conditions, nonnegative.clone()], .. }, optimum)
                })
                .unzip();
            Quadratic { curvature, linear, blocks: [base, nonnegative], updates, weights, planted: iter::once(expected).chain(shifted).collect() }
        },
        |problem| solve(DefaultSettings { max_threads: 1, ..DefaultSettings::default() }, |_| false, Some(&problem.curvature), &problem.linear, &problem.blocks, &problem.updates),
        |problem, outcome| {
            let solutions = outcome.as_ref().map_err(Refused::joining("QP accepts its problem"))?;
            Refused::equal(solutions.len().get(), problem.planted.len(), "solve answers the base and every update")?;
            iter::zip(solutions.iter(), &problem.planted)
                .map(|(solution, planted)| {
                    let solution = solution.as_ref().map_err(Refused::joining("QP solves"))?;
                    Refused::equal(solution.x.len(), planted.point.len(), "QP solution spans every variable")?;
                    iter::zip(&solution.x, &planted.point).try_for_each(|(&actual, &expected)| Refused::near(actual, expected, TOLERANCE, "QP recovers the planted minimizer"))?;
                    (&problem.weights * DVectorView::from_slice(&solution.x, solution.x.len()) - &planted.budgets)
                        .iter()
                        .try_for_each(|&residual| Refused::near(residual, 0.0, TOLERANCE, "QP meets its equality budgets"))?;
                    Refused::near(solution.obj_val, planted.objective, TOLERANCE, "QP reaches the planted primal objective")?;
                    Refused::near(solution.obj_val_dual, planted.objective, TOLERANCE, "QP reaches the planted dual objective")
                        .map(|()| digest(iter::chain([solution.obj_val, solution.obj_val_dual], solution.x.iter().copied()).map(f64::to_le_bytes)))
                })
                .process_results(|digests| digest(digests.map(u64::to_le_bytes)))
        },
    ))
    .chain(
        Case::new(
            [200_usize, 20_000],
            |points| Id::new("nsga2-rank", "planted-fronts", Size::new(points.strict_cast::<u64>(), "points")),
            |points| {
                let (width, located) = (points / FRONTS, fronts(points));
                let objectives = DMatrix::from_fn(2, points, |axis, point| {
                    let (front, tradeoff) = located(point);
                    let step = match axis {
                        0 => tradeoff,
                        _ => width - 1 - tradeoff,
                    };
                    (step * FRONTS + front) as f64
                });
                let constraints = DMatrix::from_fn(1, points, |_, point| located(point).0.saturating_sub(FRONTS - 3) as f64);
                (objectives, constraints)
            },
            |(objectives, constraints)| rank(objectives.as_view(), Some(constraints.as_view())),
            |(_, constraints), ranked| {
                let ranked = ranked.as_ref().or_refuse("NSGA-II ranks the population")?;
                let (population, located) = (constraints.ncols(), fronts(constraints.ncols()));
                let width = population / FRONTS;
                Refused::equal(ranked.len(), population, "ranking keeps the population")?;
                Refused::unless(
                    ranked.array_windows().all(|[earlier, later]| earlier.front < later.front || (earlier.front == later.front && earlier.crowding >= later.crowding)),
                    "ranking orders fronts, then crowding",
                )?;
                let members = ranked.iter().sorted_unstable_by_key(|member| member.point).collect::<Vec<_>>();
                members.iter().enumerate().try_for_each(|(point, member)| {
                    let (front, tradeoff) = located(point);
                    let crowding = match tradeoff {
                        0 => f64::INFINITY,
                        last if last == width - 1 => f64::INFINITY,
                        _ => 4.0 / (width - 1) as f64,
                    };
                    Refused::unless(
                        member.point == point
                            && member.front == front
                            && member.violation.total_cmp(&constraints[(0, point)]).is_eq()
                            && (member.crowding.total_cmp(&crowding).is_eq() || (member.crowding - crowding).abs() < 1.0e-12),
                        "ranking recovers the planted fronts, violations, and crowding",
                    )
                })?;
                Ok(digest(members.iter().flat_map(|member| [member.point as f64, member.front as f64, member.violation, member.crowding]).map(f64::to_le_bytes)))
            },
        )
        .map(Case::pooled),
    )
}
