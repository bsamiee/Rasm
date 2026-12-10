# [NUMERICAL_BENCHMARKS]

| Target | Workload | Independent oracle |
| :--- | :--- | :--- |
| `numerical_analysis` | Monotone splines, oscillatory root searches, vector-valued quadrature, Gaussian scattered interpolation at 200 and 5,000 sites | Analytic exponential samples, sinusoidal roots, separable integrals, radial-field predictions |
| `optimization` | Sparse and dense-panel LP/QP at 100 and 5,000 variables, 1,000/20,000-point NSGA-II ranking, multidimensional Rosenbrock minimization | Planted optimal shares/solutions, objective and feasibility, exact non-dominated fronts, analytic minimizer |
| `regression` | Weighted, contaminated and rank-deficient polynomial fits at 1,024 and 20,000 observations; joint and variable-projection nonlinear fits | Known design rank and uncontaminated response, analytic nonlinear parameters and predictions |
| `signal_processing` | Radix-two, mixed and prime FFTs; mean and bias-corrected median Welch estimates across 63 and 255 amplitude-modulated frames; windowed FIR and Butterworth IIR, whole convolution and composed overlap-add | Exact multitonal/impulse spectrum, Parseval energy, frequency-calibrated power from analytic Fourier coefficients and exponential order statistics, independent direct filters and exponential convolution recurrence |
| `stats` | 10,000/200,000-sample Saltelli designs, eight-shard t-digest and calibration | Analytic sensitivity indices, independently sorted quantiles, exact sample counts and calibration moments |
| `dynamic_simulation` | Stiff BDF and nonstiff Tsit45 annual thermal trajectories, preallocated RHS sweeps, two-zone co-simulation | Closed-form thermal modes, independent node heat balances, complete hourly grid and analytical staggered RC exchange |

Each wall-time target uses Criterion without allocator hooks. Cases are prepared sequentially outside timed iterations. The separate allocation target gates retained bytes and requires zero allocations for the preallocated RHS. The `counters` target reports Darwin retired instructions and cycles. `paired` interleaves the two FFT shapes and the lumped RHS.

The annual ODE fixture budgets adaptive internal steps according to the annual horizon, rather than the solver's 5,000-step default, without relaxing its accuracy oracle. The Saltelli 200,000-sample regime pools four independent 50,000-sample designs because the public sampling window is `u16`-bounded. The optimization API provides NSGA-II ranking and crowding, not a complete evolution loop; the large QP uses dense Hessian panels. The scattered interpolation API provides Gaussian kernel kriging, not a separate RBF solver. The current FFT API creates its own output and handlers, so zero-allocation reuse is not a supported library contract.
