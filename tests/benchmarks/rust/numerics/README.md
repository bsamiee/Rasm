# [NUMERICAL_BENCHMARKS]

## [01]-[WORKLOADS]

Each target measures:
- `numerical_analysis`: monotone splines, oscillatory root searches, vector-valued quadrature, Gaussian scattered interpolation at 200 and 5,000 sites
- `optimization`:
  - Sparse and dense-panel LP/QP at 100 and 5,000 variables
  - 1,000/20,000-point NSGA-II ranking, multidimensional Rosenbrock minimization
- `regression`:
  - Weighted, contaminated, and rank-deficient polynomial fits at 1,024 and 20,000 observations
  - Joint and variable-projection nonlinear fits
- `signal_processing`:
  - Radix-2, mixed, and prime FFTs
  - Mean and bias-corrected median Welch estimates across 63 and 255 amplitude-modulated frames
  - Windowed FIR and Butterworth IIR, whole convolution, and composed overlap-add
- `stats`: 10,000/200,000-sample Saltelli designs, eight-shard t-digest and calibration
- `dynamic_simulation`: stiff BDF and nonstiff Tsit45 annual thermal trajectories, preallocated RHS sweeps, two-zone co-simulation

## [02]-[ORACLES]

Independent oracles check each target:
- `numerical_analysis`: analytic exponential samples, sinusoidal roots, separable integrals, radial-field predictions
- `optimization`: planted optimal shares/solutions, objective and feasibility, exact non-dominated fronts, analytic minimizer
- `regression`: known design rank and uncontaminated response, analytic nonlinear parameters and predictions
- `signal_processing`:
  - Exact multitonal/impulse spectrum and Parseval energy
  - Frequency-calibrated power from analytic Fourier coefficients and exponential order statistics
  - Independent direct filters and exponential convolution recurrence
- `stats`: analytic sensitivity indices, independently sorted quantiles, exact sample counts and calibration moments
- `dynamic_simulation`: closed-form thermal modes, independent node heat balances, complete hourly grid and analytical staggered RC exchange

## [03]-[MEASUREMENT]

Each wall-time target uses Criterion without allocator hooks. Cases are prepared sequentially outside timed iterations. Separate allocation target gates retained bytes and requires zero allocations for the preallocated RHS. Target `counters` reports Darwin retired instructions and cycles. Target `paired` interleaves both FFT shapes and the lumped RHS.

Annual ODE fixture budgets adaptive internal steps by the annual horizon in place of the solver's 5,000-step default, without relaxing its accuracy oracle. Saltelli 200,000-sample regime pools four independent 50,000-sample designs, as the public sampling window is `u16`-bounded. Optimization API provides NSGA-II ranking and crowding, not a complete evolution loop, and the large QP uses dense Hessian panels. Scattered interpolation API provides Gaussian kernel kriging, not a separate RBF solver. Current FFT API creates its own output and handlers, so zero-allocation reuse is no supported library contract.
