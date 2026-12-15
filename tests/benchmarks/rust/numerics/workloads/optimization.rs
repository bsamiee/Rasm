use core::iter;
use core::range::RangeInclusive;

use bounded_integer::BoundedU32;
use clarabel::algebra::CscMatrix;
use clarabel::solver::DefaultSettings;
use clarabel::solver::SupportedConeT::{NonnegativeConeT, ZeroConeT};
use criterion::Throughput;
use good_lp::{Expression, SolutionStatus, highs};
use itertools::{Itertools as _, iproduct};
use nalgebra::{DMatrix, DVector};
use nlopt::Algorithm;
use nonempty_collections::NEBTreeMap;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_optimization::{Block, Coverage, Integrality, Optimizer, Resource, Settings, Target, Update, allocation, optimize, rank, solve};
use rasm_stats::Bounds;
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;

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
    budgets: DVector<f64>,
    objective: f64,
    coverage: Coverage,
    costs: DMatrix<f64>,
    demands: DMatrix<f64>,
    weights: DMatrix<f64>,
    optimum: DMatrix<f64>,
}

struct Planted {
    equality: Block,
    objective: f64,
    linear: Vec<f64>,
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
    let linear = iproduct!(Coupling::VARIANTS, VARIABLES).map(|(&coupling, variables)| {
        Case::new(
            Id::new("lp", coupling.into(), Size::new(variables.strict_cast::<u64>(), "variables")),
            Throughput::Elements(variables.strict_cast::<u64>()),
            move || {
                let items = variables / SITES;
                let optimum = DMatrix::from_fn(items, SITES, |item, site| f64::from(site == (item * 7 + 3) % SITES));
                let demands = DMatrix::from_fn(items, SITES, |item, site| 1.0 + ((item + site) % 4) as f64 / 4.0);
                let weights = coupling.coefficients(variables);
                let costs = DMatrix::from_fn(items, SITES, |item, site| {
                    let shadow = demands[(item, site)].mul_add(0.5, weights.column(site * items + item).sum() * 0.25);
                    5.0 - optimum[(item, site)] - shadow
                });
                Assignment {
                    capacities: DVector::from_fn(SITES, |site, _| demands.column(site).dot(&optimum.column(site))),
                    budgets: &weights * DVector::from_column_slice(optimum.as_slice()),
                    objective: costs.component_mul(&optimum).sum(),
                    coverage: must(Coverage::try_new(RangeInclusive { start: 1.0, last: 1.0 })),
                    costs,
                    demands,
                    weights,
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
                    |_, shares| {
                        let budgets = assignment.weights.row_iter().zip(&assignment.budgets).map(|(coefficients, &budget)| {
                            coefficients.iter().zip(shares.iter()).filter(|&(&weight, _)| weight != 0.0).map(|(&weight, &share)| weight * share).sum::<Expression>().leq(budget)
                        });
                        (Expression::default(), budgets.collect())
                    },
                    |model| Ok(model.set_threads(1)),
                )
            },
            |assignment, solution| {
                let solution = solution.as_ref().map_err(|errors| Refused::joined("LP solves", errors))?;
                Refused::unless(matches!(solution.status, SolutionStatus::Optimal) && solution.duals.is_some(), "LP reaches an optimum with duals")?;
                Refused::unless(solution.shares.shape() == assignment.optimum.shape(), "LP shares cover every item and site")?;
                iter::zip(solution.shares.iter(), assignment.optimum.iter()).try_for_each(|(&actual, &expected)| Refused::near(actual, expected, TOLERANCE, "LP recovers the planted optimum"))?;
                Refused::near(solution.objective, assignment.objective, TOLERANCE, "LP reaches the planted objective")?;
                Ok(digest(iter::once(solution.objective).chain(solution.shares.iter().copied()).map(f64::to_le_bytes)))
            },
        )
        .concurrent()
    });
    let quadratic = iproduct!(Start::VARIANTS, VARIABLES).map(|(&start, variables)| {
        Case::new(
            Id::new("qp", start.into(), Size::new(variables.strict_cast::<u64>(), "variables")),
            Throughput::Elements(variables.strict_cast::<u64>()),
            move || {
                let panel = variables.min(100);
                let (rows, columns): (Vec<_>, Vec<_>) = (0..variables).flat_map(|column| (column / panel * panel..=column).map(move |row| (row, column))).unzip();
                let entries = iter::zip(&rows, &columns).map(|(row, column)| f64::from(row == column) + (panel as f64).recip()).collect();
                let weights = Coupling::Sparse.coefficients(variables);
                let nonnegative =
                    must(Block::new(NonnegativeConeT(variables), CscMatrix::new(variables, variables, (0..=variables).collect(), (0..variables).collect(), vec![-1.0; variables]), vec![
                        0.0;
                        variables
                    ]));
                let solves = match start {
                    Start::Cold => 1,
                    Start::Warm => 2,
                };
                let planted = Vec::from_fn(solves, |solve| {
                    let shift = solve * 3;
                    let constraints = weights.nrows();
                    let scale = (variables as f64).sqrt().recip();
                    let point = DVector::from_fn(variables, |index, _| scale * (1.0 + ((index + shift) % 8) as f64 / 8.0));
                    let curvature = DVector::from_iterator(
                        variables,
                        point.as_slice().chunks_exact(panel).flat_map(|chunk| {
                            let mean = chunk.iter().sum::<f64>() / panel as f64;
                            chunk.iter().map(move |&value| value + mean)
                        }),
                    );
                    let budgets = &weights * &point;
                    let costs = -&curvature - weights.transpose() * DVector::from_element(constraints, 0.125 * scale);
                    let (nonzero_rows, nonzero_columns): (Vec<_>, Vec<_>) =
                        iproduct!(0..variables, 0..constraints).map(|(column, row)| (row, column)).filter(|&(row, column)| weights[(row, column)] != 0.0).unzip();
                    let coefficients = iter::zip(&nonzero_rows, &nonzero_columns).map(|(&row, &column)| weights[(row, column)]).collect();
                    Planted {
                        equality: must(Block::new(
                            ZeroConeT(constraints),
                            CscMatrix::new_from_triplets(constraints, variables, nonzero_rows, nonzero_columns, coefficients),
                            budgets.as_slice().to_vec(),
                        )),
                        objective: 0.5_f64.mul_add(point.dot(&curvature), costs.dot(&point)),
                        linear: costs.as_slice().to_vec(),
                        point,
                        budgets,
                    }
                });
                Quadratic {
                    curvature: CscMatrix::new_from_triplets(variables, variables, rows, columns, entries),
                    linear: planted[0].linear.clone(),
                    blocks: [planted[0].equality.clone(), nonnegative.clone()],
                    updates: planted[1..].iter().map(|update| Update { linear: update.linear.clone(), blocks: vec![update.equality.clone(), nonnegative.clone()], .. }).collect(),
                    weights,
                    planted,
                }
            },
            |problem| solve(DefaultSettings { max_threads: 1, ..DefaultSettings::default() }, |_| false, Some(&problem.curvature), &problem.linear, &problem.blocks, &problem.updates),
            |problem, outcome| {
                let solutions = outcome.as_ref().map_err(|errors| Refused::joined("QP accepts its problem", errors))?;
                Refused::equal(solutions.len().get(), problem.planted.len(), "solve answers the base and every update")?;
                Iterator::try_collect::<Vec<_>>(&mut iter::zip(solutions.iter(), &problem.planted).map(|(solution, planted)| {
                    let solution = solution.as_ref().map_err(|errors| Refused::joined("QP solves", errors))?;
                    Refused::equal(solution.x.len(), planted.point.len(), "QP solution spans every variable")?;
                    iter::zip(&solution.x, &planted.point).try_for_each(|(&actual, &expected)| Refused::near(actual, expected, TOLERANCE, "QP recovers the planted minimizer"))?;
                    (&problem.weights * DVector::from_column_slice(&solution.x) - &planted.budgets)
                        .iter()
                        .try_for_each(|&residual| Refused::near(residual, 0.0, TOLERANCE, "QP meets its equality budgets"))?;
                    Refused::near(solution.obj_val, planted.objective, TOLERANCE, "QP reaches the planted primal objective")?;
                    Refused::near(solution.obj_val_dual, planted.objective, TOLERANCE, "QP reaches the planted dual objective")
                        .map(|()| digest(iter::chain([solution.obj_val, solution.obj_val_dual], solution.x.iter().copied()).map(f64::to_le_bytes)))
                }))
                .map(|digests| digest(digests.iter().map(|value| value.to_le_bytes())))
            },
        )
        .concurrent()
    });
    let ranks = [200_usize, 20_000].into_iter().map(|points| {
        Case::new(
            Id::new("nsga2-rank", "planted-fronts", Size::new(points.strict_cast::<u64>(), "points")),
            Throughput::Elements(points.strict_cast::<u64>()),
            move || {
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
        .pooled()
    });
    let descents = [10_usize, 1000].into_iter().map(|dimensions| {
        Case::new(
            Id::new("lbfgs", "rosenbrock", Size::new(dimensions.strict_cast::<u64>(), "dimensions")),
            Throughput::Elements(dimensions.strict_cast::<u64>()),
            move || {
                let bounds = must(Bounds::try_new(RangeInclusive { start: -5.0, last: 5.0 }));
                (
                    must(NEBTreeMap::try_from_map((0..dimensions).map(|dimension| (dimension, bounds)).collect()).or_refuse("Rosenbrock space holds a dimension")),
                    DVector::from_fn(dimensions, |index, _| match index % 2 {
                        0 => (index % 10) as f64 / 20.0 - 1.2,
                        _ => 1.0,
                    }),
                    Settings {
                        optimizer: Optimizer { algorithm: Algorithm::Lbfgs, maxeval: BoundedU32::const_new::<5_000>(), xtol_rel: Some(as_const!(StrictlyPositiveFinite, 1.0e-10)), .. },
                        seed: 17,
                        ..
                    },
                )
            },
            |(space, start, settings)| {
                optimize(
                    space,
                    start.clone(),
                    Target::Minimize,
                    |point, gradient| -> Result<f64, !> {
                        let pairs = point.as_chunks::<2>().0;
                        gradient.into_iter().for_each(|slopes| {
                            iter::zip(pairs, slopes.as_chunks_mut::<2>().0).for_each(|(&[x, y], slope)| {
                                let residual = x.mul_add(-x, y);
                                *slope = [(-400.0 * x).mul_add(residual, 2.0 * (x - 1.0)), 200.0 * residual];
                            });
                        });
                        Ok(pairs.iter().map(|&[x, y]| 100.0_f64.mul_add(x.mul_add(-x, y).powi(2), (1.0 - x).powi(2))).sum())
                    },
                    settings,
                )
            },
            |(_, start, _), solution| {
                let solution = solution.as_ref().map_err(|failure| failure.as_ref().either(|never| *never, |errors| Refused::joined("L-BFGS descends", errors)))?;
                Refused::equal(solution.point.len(), start.len(), "minimizer spans every dimension")?;
                solution.point.iter().try_for_each(|&coordinate| Refused::near(coordinate, 1.0, TOLERANCE, "minimizer sits at all ones"))?;
                Refused::near(solution.objective, 0.0, TOLERANCE, "minimum is zero")?;
                Ok(digest(iter::once(solution.objective).chain(solution.point.iter().copied()).map(f64::to_le_bytes)))
            },
        )
        .concurrent()
    });
    linear.chain(quadratic).chain(ranks).chain(descents)
}
