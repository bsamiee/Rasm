# [NUMERICS]

## [01]-[INTEGERS]

Integer arithmetic states what happens past its type's range:
- Integer and `Decimal` arithmetic an input can overflow is `checked_*` mapped to a refusal naming that input, `saturating_*` where the domain clamps
- Arithmetic on an invariant (an issued id, a 1-based number) is `strict_*`, and a counter only displayed is `saturating_*`
- `NonZero` arithmetic stays `NonZero` (`div_ceil`, `saturating_mul`, `strict_add` under `nonzero_strict_ops`), its `get()` read once at the raw call
- `Decimal` splits are `rest = value % radix` and `((value - rest) / radix).trunc()`, as `/` rounds to 28 digits and can carry into the next whole
- Operators stay where the type's range bounds every operand (an index below a slice's length)
- Unsigned division and remainder take a `NonZero` divisor, and `u64 / NonZero<u64>` has no panic path
- Signed division takes `checked_div`, `None` for a zero divisor and for `MIN / -1`, and `Div<NonZero>` exists for unsigned types alone
- Ranges reaching a type's maximum are `RangeInclusive` (`0..=u16::MAX`), where `0..u16::MAX` and a `u16` count stop one short
- Integers cross bytes in the wire's stated order (`from_le_bytes`, `to_be_bytes`), each field split off by `split_first_chunk::<N>()`
- Generic arithmetic bounds the `num_traits` trait it calls (`CheckedAdd`), and `Signed` where a difference can fall below zero

Integer conversions follow what holds of the value, and `as` serves enum discriminants and wide integers entering float arithmetic alone:

| [INDEX] | [VALUE]                        | [CONVERSION]                                     |
| :-----: | :----------------------------- | :----------------------------------------------- |
|  [01]   | Every value fits               | `From`, `u64::from(count)`                       |
|  [02]   | Same width, other sign         | `cast_signed`, `cast_unsigned`                   |
|  [03]   | Range the code proves          | `strict_cast::<usize>()` under `integer_casts`   |
|  [04]   | Input that can exceed a target | `checked_cast` or `try_from` mapped to a refusal |
|  [05]   | Domain that clamps             | `saturating_cast`                                |
|  [06]   | Hash or shard index            | `wrapping_cast`                                  |
|  [07]   | Integer to 32 bits into float  | `f64::from`                                      |
|  [08]   | Wider integer into a float     | `as f64`, its rounding the documented loss       |

`u32` to `usize` and `usize` to `u64` have no `From`, and a value the code bounds takes `strict_cast` in place of `as`.

## [02]-[FLOATS]

Float code takes its order, conversions, and formulas from std and package members:
- `f64::total_cmp` orders floats nothing stores (`max_by(f64::total_cmp)`, `cmp::minmax_by(a, b, f64::total_cmp)` under `cmp_minmax`)
- Floats stored as keys are a `typed_floats` type implementing `Eq`, `Ord`, and `Hash`, or `NotNan<f64>` where infinities are valid keys
- `NotNan` arithmetic panics on a NaN result (`inf - inf`), and code computes on `into_inner` values and refuses NaN through `NotNan::new`
- Floats entering from a boundary (decoded, measured) are refused there when not finite
- Floats narrow through `cast::<f32>()` under `float_conversions`
- Floats become integers through `to_int_checked` mapped to a refusal for input, `to_int_strict` for a proved range, `to_int_saturating` for a clamp
- Generic float-to-integer bodies bound `f64: FloatToInt<T>` (`convert_float_to_int`), and each conversion truncates toward zero after any `round`
- `nalgebra::convert` and `simba` casts between primitive scalars are `as` under another name, and the forms above replace them
- Per-sample reductions take `algebraic_add` and `algebraic_mul`, whole arrays `ndarray` `sum` and `dot`, and `core::simd` serves a measured loop
- Wrapped values (an angle, a longitude) take `rem_euclid`, where `%` keeps the dividend's sign
- Formulas a package member names take it (`Point::lerp`, `Vector2::perp`, `Unit::try_new_and_get` returning a direction with its norm)
- Empty float `sum` is `-0.0`, and a total a reader sees folds from `0.0`
- Members returning NaN for no samples (`Data::quantile`, `WeightedMean::mean`) run after the caller refuses an empty input
- Undefined float results (`0.0 / 0.0`) become `None` through `Some(value).filter(|value| !value.is_nan())`, and an infinity stays a value

## [03]-[TOLERANCES]

Tolerances and limits are values a caller passes, and comparisons read them:
- Tolerances pair an absolute part for values near zero with a relative part for values of any magnitude
- Library comparisons call `almost::equal_with(a, b, relative)` and `almost::zero_with(value, absolute)`, `relative` in `[EPSILON, 1)`
- Tests compare through `approx` (`assert_relative_eq!`), whose macros print both values on failure
- Machine noise is one crate constant, and a rank or residual test scales it as `EPSILON * n * max`
- Solvers take the caller's tolerance and iteration limit through their setters (`with_abs_tol`, `with_max_iter`)
- Limits a callee derives from its input (a schedule's length) are `Option`, `None` where the input yields none
- Absent limits stay `None` through every read, a stand-in (`f64::INFINITY`, `u64::MAX`) appearing only as a foreign call's plain argument

## [04]-[UNITS]

Quantities cross a signature as `uom` values, and a dimension error fails the build:

```rust
#[must_use]
pub fn travel(distance: Length, speed: Velocity) -> Time { distance / speed }

#[must_use]
pub fn span<D>(low: Quantity<D, SI<f64>, f64>, high: Quantity<D, SI<f64>, f64>) -> Quantity<D, SI<f64>, f64>
where
    D: Dimension + ?Sized,
    D::Kind: marker::Sub,
{
    high - low
}
```

`Length`, `Velocity`, and `Time` come from `uom::si::f64`, and `travel` declared to return a `Length` fails to compile:
- `span` subtracts quantities of any dimension with a kind implementing `marker::Sub`, `TemperatureInterval` among them
- `ThermodynamicTemperature` operands fail the bound of `span`

Plain values meet quantities at fixed points:
- Kernels over `f64` read each quantity once through `get::<meter>()` and return through `Length::new::<meter>`
- `Q::new::<U>(q.get::<U>())` restates `q`, and the quantity passes as it is
- Angles cross every public signature as `Angle`, trigonometry staying on it (`sin_cos`, `Ratio::atan2`)
- Const quantities are a `const fn` building `Quantity { dimension: PhantomData, units: PhantomData, value }` in base units
- `uom` serializes under its `serde` feature
- Durations build through their unit's constructor (`Duration::from_mins`, `SignedDuration::from_hours`)

## [05]-[SOLVERS]

Roots, integrals, differential equations, factorizations, derivatives, statistics, transforms, neighbors, and programs are package members:

| [INDEX] | [PROBLEM]                 | [MEMBER]                                                               |
| :-----: | :------------------------ | :--------------------------------------------------------------------- |
|  [01]   | Bracketed scalar root     | `basin` `Toms748Root::solve`, `BrentRoot::solve`                       |
|  [02]   | Bounded smooth minimum    | `basin` `Lbfgsb` run by `Executor`                                     |
|  [03]   | Fixed-order integral      | `gauss_quad` `GaussLegendre::new(degree).integrate(a, b, f)`           |
|  [04]   | Integral within tolerance | `bilby` `AdaptiveIntegrator` with `with_abs_tol` and `with_rel_tol`    |
|  [05]   | Initial value problem     | `diffsol` `OdeBuilder`, then `bdf` when stiff, else `tsit45`           |
|  [06]   | Dense factorization       | `faer` `partial_piv_lu`, `qr`, `thin_svd`, `llt`, `self_adjoint_eigen` |
|  [07]   | Sparse factorization      | `faer` `SymbolicLlt::try_new`, `Llt::try_new_with_symbolic`            |
|  [08]   | Derivative                | `num_dual` `first_derivative`, `gradient`, `hessian`                   |
|  [09]   | Mean and variance         | `average` `Variance`, `WeightedMean` collected from an iterator        |
|  [10]   | Quantile                  | `statrs` `Data::quantile` of `OrderStatistics`                         |
|  [11]   | Fourier transform         | `rustfft` `FftPlanner`, `realfft` `RealFftPlanner` for real input      |
|  [12]   | Nearest points            | `kiddo` `ImmutableKdTree::new_from_slice`, `query(..).nearest_n(..)`   |
|  [13]   | Linear program            | `good_lp` `using(highs)` under its `highs` feature                     |
|  [14]   | Conic program             | `clarabel` `DefaultSolver`                                             |
|  [15]   | Nonlinear program         | `nlopt` `Nlopt::optimize`                                              |

- Fourier transforms of one length share a plan, one `process` call running each chunk of a buffer holding a multiple of that length
- Fourier transform outputs are unnormalized, and code scales a forward then inverse round trip by `1 / len`
- Spatial indexes hold each point's position in the slice they were built from, and results join back to records through it

Sparse systems solved for many value sets over one pattern analyze the pattern once:

```rust
#[derive(Debug)]
pub struct Pattern {
    structure: SymbolicSparseColMat<usize>,
    order: Argsort<usize>,
    symbolic: SymbolicLlt<usize>,
}

impl Pattern {
    pub fn new(size: usize, entries: &[Pair<usize, usize>]) -> Result<Self, CreationError> {
        let (structure, order) = SymbolicSparseColMat::try_new_from_indices(size, size, entries)?;
        let symbolic = SymbolicLlt::try_new(structure.as_ref(), Side::Lower)?;
        Ok(Self { structure, order, symbolic })
    }

    pub fn solved(&self, values: &[f64], load: &Col<f64>) -> Result<Col<f64>, LltError> {
        let matrix = SparseColMat::new_from_argsort(self.structure.clone(), &self.order, values)?;
        Ok(Llt::try_new_with_symbolic(self.symbolic.clone(), matrix.as_ref(), Side::Lower)?.solve(load))
    }
}
```

`Pattern::new` sorts entry positions and runs symbolic Cholesky analysis once, and `solved` factors each value set numerically alone:
- `solved` places `values` through the stored `Argsort`, and `values` follow the order of `entries`
- `SymbolicLlt` clones share one analysis through an `Arc`
- `faer::linalg::solvers::Solve` supplies `solve`
- Value sets that are not positive definite return `LltError`
