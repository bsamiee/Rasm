use core::iter;
use core::range::RangeInclusive;

use clarabel::algebra::CscMatrix;
use clarabel::solver::SupportedConeT::{NonnegativeConeT, ZeroConeT};
use clarabel::solver::{DefaultSettings, SolverStatus};
use good_lp::{Expression, SolutionStatus, highs};
use nalgebra::{DMatrix, DVector, convert};
use nlopt::Algorithm;
use nonempty_collections::{IntoNonEmptyIterator as _, NEBTreeMap, NonEmptyIterator as _};
use rasm_bench::{digest_chunks, must};
use rasm_optimization::{Block, Coverage, Integrality, Optimizer, Resource, Settings, Target, allocation, optimize, rank, solve};
use rasm_stats::Bounds;
use typed_floats::tf64::StrictlyPositiveFinite;

use super::{Case, Failure};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Coupling {
    Sparse,
    Dense,
}

impl Coupling {
    const fn name(self) -> &'static str {
        match self {
            Self::Sparse => "sparse",
            Self::Dense => "dense",
        }
    }

    fn coefficients(self, rows: usize, variables: usize) -> DMatrix<f64> {
        DMatrix::from_fn(rows, variables, |row, column| match self {
            Self::Sparse if column % rows != row => 0.0,
            Self::Sparse | Self::Dense => 0.5 + convert::<usize, f64>((row * 3 + column * 7) % 8) / 8.0,
        })
    }
}

// --- [MODELS] --------------------------------------------------------------------------

struct LinearFixture {
    costs: DMatrix<f64>,
    demands: DMatrix<f64>,
    capacities: DVector<f64>,
    weights: DMatrix<f64>,
    budgets: DVector<f64>,
    coverage: Coverage,
    optimum: DMatrix<f64>,
    objective: f64,
}

struct QuadraticFixture {
    quadratic: CscMatrix<f64>,
    linear: Vec<f64>,
    blocks: [Block; 2],
    weights: DMatrix<f64>,
    budgets: DVector<f64>,
    optimum: DVector<f64>,
    objective: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn linear_case(variables: usize, coupling: Coupling) -> Case {
    let sites = 10;
    let items = variables / sites;
    let optimum = DMatrix::from_fn(items, sites, |item, site| f64::from(site == (item * 7 + 3) % sites));
    let demands = DMatrix::from_fn(items, sites, |item, site| 1.0 + convert::<usize, f64>((item + site) % 4) / 4.0);
    let capacities = Vec::from_fn(sites, |site| demands.column(site).dot(&optimum.column(site)));
    let weights = coupling.coefficients(4, variables);
    let budgets = &weights * DVector::from_column_slice(optimum.as_slice());
    let costs = DMatrix::from_fn(items, sites, |item, site| {
        let premium = 1.0 - optimum[(item, site)];
        let shadow = demands[(item, site)].mul_add(0.5, weights.column(site * items + item).sum() * 0.25);
        4.0 + premium - shadow
    });
    let objective = costs.component_mul(&optimum).sum();
    Case::new(
        format!("lp/highs/{}/{variables}", coupling.name()),
        convert::<usize, u64>(variables),
        LinearFixture { costs, demands, capacities: DVector::from_vec(capacities), weights, budgets, coverage: must(Coverage::try_new(RangeInclusive { start: 1.0, last: 1.0 })), optimum, objective },
        |fixture| {
            allocation(
                fixture.costs.as_view(),
                &[Resource { demands: fixture.demands.as_view(), capacities: fixture.capacities.as_view() }],
                fixture.coverage,
                Integrality::Continuous,
                highs,
                |_, shares| {
                    let constraints = fixture
                        .weights
                        .row_iter()
                        .zip(&fixture.budgets)
                        .map(|(coefficients, &budget)| {
                            let usage = coefficients.iter().zip(shares.iter()).filter(|&(&weight, _)| weight != 0.0).map(|(&weight, &share)| weight * share).sum::<Expression>();
                            usage.leq(budget)
                        })
                        .collect();
                    (Expression::default(), constraints)
                },
                |problem| Ok(problem.set_threads(1)),
            )
            .map_err(Failure::OptimizeMany)
        },
        |fixture, solution| {
            assert!(matches!(solution.status, SolutionStatus::Optimal), "LP optimal status");
            assert!(solution.duals.is_some(), "LP dual solution");
            assert!(solution.shares.shape() == fixture.optimum.shape(), "LP solution shape");
            assert!(solution.shares.iter().zip(&fixture.optimum).all(|(&actual, &expected)| (actual - expected).abs() < 1.0e-7), "LP planted unique optimum");
            assert!((solution.objective - fixture.objective).abs() < 1.0e-6, "LP exact optimal objective");
            Ok(digest_chunks(iter::once(solution.objective).chain(solution.shares.iter().copied()).map(f64::to_le_bytes)))
        },
    )
}

fn nonlinear_case(dimensions: usize) -> Case {
    let bounds = must(Bounds::try_new(RangeInclusive { start: -5.0, last: 5.0 }));
    let space = must(NEBTreeMap::try_from_map((0..dimensions).map(|dimension| (dimension, bounds)).collect()).ok_or("nonempty Rosenbrock space"));
    let start = DVector::from_fn(dimensions, |index, _| match index % 2 {
        0 => -1.2 + convert::<usize, f64>(index % 10) / 20.0,
        _ => 1.0,
    });
    let settings =
        Settings { optimizer: Optimizer { algorithm: Algorithm::Lbfgs, maxeval: must(5_000_u32.try_into()), xtol_rel: Some(must(StrictlyPositiveFinite::try_from(1.0e-10))), .. }, seed: 17, .. };
    Case::new(
        format!("nonlinear/lbfgs/rosenbrock/{dimensions}"),
        convert::<usize, u64>(dimensions),
        (space, start, settings),
        |(space, start, settings)| {
            optimize(
                space,
                start.clone(),
                Target::Minimize,
                |point, gradient| {
                    let pairs = point.as_chunks::<2>().0;
                    for (&[x, y], output) in iter::zip(pairs, gradient.into_iter().flat_map(|values| values.as_chunks_mut::<2>().0)) {
                        let residual = x.mul_add(-x, y);
                        *output = [(-400.0 * x).mul_add(residual, 2.0 * (x - 1.0)), 200.0 * residual];
                    }
                    Ok::<_, !>(pairs.iter().map(|&[x, y]| 100.0_f64.mul_add(x.mul_add(-x, y).powi(2), (1.0 - x).powi(2))).sum())
                },
                settings,
            )
            .map_err(|error| error.either(|impossible| match impossible {}, Failure::OptimizeMany))
        },
        move |_, solution| {
            assert!(solution.point.len() == dimensions, "Rosenbrock solution shape");
            assert!(solution.point.iter().all(|value| (value - 1.0).abs() < 1.0e-6), "Rosenbrock analytical minimizer");
            assert!(solution.objective.abs() < 1.0e-6, "Rosenbrock optimal objective");
            Ok(digest_chunks(iter::once(solution.objective).chain(solution.point.iter().copied()).map(f64::to_le_bytes)))
        },
    )
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    fn quadratic_case(variables: usize, coupling: Coupling) -> Case {
        let panel = match coupling {
            Coupling::Sparse => 1,
            Coupling::Dense => 100,
        };
        let scale = convert::<usize, f64>(variables).sqrt().recip();
        let optimum = DVector::from_fn(variables, |index, _| scale * (1.0 + convert::<usize, f64>(index % 8) / 8.0));
        let curvature = DVector::from_iterator(
            variables,
            optimum.as_slice().chunks_exact(panel).flat_map(|chunk| {
                let mean = chunk.iter().sum::<f64>() / convert::<usize, f64>(panel);
                chunk.iter().map(move |&value| value + mean)
            }),
        );
        let quadratic_entries = (0..variables).flat_map(|column| (column / panel * panel..=column).map(move |row| (row, column)));
        let (quadratic_rows, quadratic_columns): (Vec<_>, Vec<_>) = quadratic_entries.unzip();
        let curvature_entries = iter::zip(&quadratic_rows, &quadratic_columns).map(|(row, column)| f64::from(row == column) + convert::<usize, f64>(panel).recip()).collect();
        let quadratic = CscMatrix::new_from_triplets(variables, variables, quadratic_rows, quadratic_columns, curvature_entries);
        let weights = coupling.coefficients(4, variables);
        let budgets = &weights * &optimum;
        let linear = -&curvature - weights.transpose() * DVector::from_element(weights.nrows(), 0.125 * scale);
        let objective = 0.5_f64.mul_add(optimum.dot(&curvature), linear.dot(&optimum));
        let weight_entries = (0..variables).flat_map(|column| (0..weights.nrows()).map(move |row| (row, column))).filter(|&(row, column)| weights[(row, column)] != 0.0);
        let (rows, columns): (Vec<_>, Vec<_>) = weight_entries.unzip();
        let entries = iter::zip(&rows, &columns).map(|(&row, &column)| weights[(row, column)]).collect();
        let equality = must(Block::new(ZeroConeT(weights.nrows()), CscMatrix::new_from_triplets(weights.nrows(), variables, rows, columns, entries), budgets.as_slice().to_vec()));
        let nonnegative =
            must(Block::new(NonnegativeConeT(variables), CscMatrix::new(variables, variables, (0..=variables).collect(), (0..variables).collect(), vec![-1.0; variables]), vec![0.0; variables]));
        Case::new(
            format!("qp/clarabel/{}/panel-{panel}/{variables}", coupling.name()),
            convert::<usize, u64>(variables),
            QuadraticFixture { quadratic, linear: linear.as_slice().to_vec(), blocks: [equality, nonnegative], weights, budgets, optimum, objective },
            |fixture| {
                let settings = DefaultSettings { max_threads: 1, ..DefaultSettings::default() };
                let (base, _) = solve(settings, |_| false, Some(&fixture.quadratic), &fixture.linear, &fixture.blocks, &[]).map_err(Failure::OptimizeMany)?.into_nonempty_iter().next();
                base.map_err(Failure::OptimizeMany)
            },
            |fixture, solution| {
                assert!(matches!(solution.status, SolverStatus::Solved | SolverStatus::AlmostSolved), "QP optimal status");
                assert!(solution.x.len() == fixture.optimum.len(), "QP solution shape");
                assert!(iter::zip(&solution.x, &fixture.optimum).all(|(&actual, &expected)| (actual - expected).abs() < 1.0e-6), "QP analytical minimizer");
                assert!((&fixture.weights * DVector::from_column_slice(&solution.x) - &fixture.budgets).iter().all(|residual| residual.abs() < 1.0e-6), "QP equality feasibility");
                assert!((solution.obj_val - fixture.objective).abs() < 1.0e-6 && (solution.obj_val_dual - fixture.objective).abs() < 1.0e-6, "QP primal and dual optimal objective");
                Ok(digest_chunks(iter::chain([solution.obj_val, solution.obj_val_dual], solution.x.iter().copied()).map(f64::to_le_bytes)))
            },
        )
    }
    fn pareto_case(points: usize) -> Case {
        let depth = 20;
        let width = points / depth;
        let coordinates = move |point| {
            let slot = point * 37 % points;
            (slot % depth, slot / depth)
        };
        let objectives = DMatrix::from_fn(2, points, |axis, point| {
            let (front, tradeoff) = coordinates(point);
            let step = match axis {
                0 => tradeoff,
                _ => width - 1 - tradeoff,
            };
            convert::<usize, f64>(step * depth + front)
        });
        let constraints = DMatrix::from_fn(1, points, |_, point| convert::<usize, f64>(coordinates(point).0.saturating_sub(depth - 3)));
        Case::new(
            format!("nsga2-ranking/{points}"),
            convert::<usize, u64>(points),
            (objectives, constraints),
            |(objectives, constraints)| rank(objectives.as_view(), Some(constraints.as_view())).map_err(Failure::Optimize),
            move |(_, constraints), solution| {
                assert!(solution.len() == points, "Pareto population retained");
                assert!(solution.windows(2).all(|pair| pair[0].front < pair[1].front || (pair[0].front == pair[1].front && pair[0].crowding >= pair[1].crowding)), "Pareto front and crowding order");
                let mut members = solution.iter().collect::<Vec<_>>();
                members.sort_unstable_by_key(|member| member.point);
                assert!(
                    members.iter().enumerate().all(|(point, member)| {
                        let (front, tradeoff) = coordinates(point);
                        let crowding = match tradeoff {
                            0 => f64::INFINITY,
                            last if last == width - 1 => f64::INFINITY,
                            _ => 4.0 / convert::<usize, f64>(width - 1),
                        };
                        member.point == point
                            && member.front == front
                            && member.violation.total_cmp(&constraints[(0, point)]).is_eq()
                            && (member.crowding.total_cmp(&crowding).is_eq() || (member.crowding - crowding).abs() < 1.0e-12)
                    }),
                    "Pareto analytical fronts, violations and normalized crowding"
                );
                Ok(digest_chunks(
                    members.into_iter().flat_map(|member| [convert::<usize, f64>(member.point), convert::<usize, f64>(member.front), member.violation, member.crowding]).map(f64::to_le_bytes),
                ))
            },
        )
    }
    [100, 5_000]
        .into_iter()
        .flat_map(|variables| [Coupling::Sparse, Coupling::Dense].into_iter().flat_map(move |coupling| [linear_case(variables, coupling), quadratic_case(variables, coupling)]))
        .chain([1_000, 20_000].into_iter().map(pareto_case))
        .chain([10, 100].into_iter().map(nonlinear_case))
}
