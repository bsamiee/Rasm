# [NUMERICS]

## [01]-[INTEGERS]

Integer arithmetic states what happens past its type's range:
- Integer and `Decimal` arithmetic an input can overflow is `checked_*` mapped to a refusal naming that input, `saturating_*` where the domain clamps
- Arithmetic on an invariant (an issued id, a 1-based number) is `strict_*`, and a counter only displayed is `saturating_*`
- `NonZero` arithmetic stays `NonZero` (`div_ceil`, `saturating_mul`, `strict_add` under `nonzero_strict_ops`), its `get()` read once at the raw call
- `Decimal` splits are `rest = value % radix` and `((value - rest) / radix).trunc()`, as `/` rounds to 28 digits and can carry into the next whole
- Operators stay where the type's range bounds every operand (an index below a slice's length)
- Unsigned division and remainder take a `NonZero` divisor, and `u64 / NonZero<u64>` has no panic path
- Signed division and remainder take `checked_div` and `checked_rem`, `None` for a zero divisor and `MIN / -1`, as `Div<NonZero>` is unsigned alone
- Ranges reaching a type's maximum are `RangeInclusive` (`0..=u16::MAX`), where `0..u16::MAX` and a `u16` count stop one short
- Integers cross bytes in the wire's stated order (`from_le_bytes`, `to_be_bytes`), each field split off by `split_first_chunk::<N>()`
- Generic arithmetic bounds the `num_traits` trait it calls (`CheckedAdd`), and `Signed` where a difference can fall below zero

Integer conversions follow what holds of the value, and `as` serves enum discriminants and integer-to-float conversions no `From` covers alone:

| [INDEX] | [VALUE]                                    | [CONVERSION]                                     |
| :-----: | :----------------------------------------- | :----------------------------------------------- |
|  [01]   | Every value fits                           | `From`, `u64::from(count)`                       |
|  [02]   | Same width, other sign                     | `cast_signed`, `cast_unsigned`                   |
|  [03]   | Range the code or target proves            | `strict_cast::<usize>()` under `integer_casts`   |
|  [04]   | Input that can exceed a target             | `checked_cast` or `try_from` mapped to a refusal |
|  [05]   | Domain that clamps                         | `saturating_cast`                                |
|  [06]   | Value read modulo the target (hash, shard) | `wrapping_cast`                                  |
|  [07]   | Integer a float holds exactly              | `f64::from` to 32 bits, `f32::from` to 16 bits   |
|  [08]   | Integer wider than a float's `From`        | `as f64`, rounding to nearest past the mantissa  |

`usize` has no `From` to or from `u32` and `u64`, and those conversions take the `*_cast` row their value meets. Casts hiding a conversion take its row:

| [INDEX] | [FOUND]                                           | [REBUILD]                                                                    |
| :-----: | :------------------------------------------------ | :--------------------------------------------------------------------------- |
|  [01]   | `count as usize`, `index as u32` between integers | Row the value meets                                                          |
|  [02]   | Primitive casts via `nalgebra` or `simba`         | `value as f64`, or `f64::from` where it exists                               |
|  [03]   | Distance between integer positions                | `a.abs_diff(b) as f64`                                                       |
|  [04]   | Directed unsigned displacement                    | `a.checked_signed_diff(b)` or widen both to a signed type before subtracting |

## [02]-[FLOATS]

Float code takes its order, conversions, and formulas from std and package members:
- `f64::total_cmp` orders floats nothing stores (`max_by(f64::total_cmp)`, `minmax_by(f64::total_cmp)`, `cmp::minmax_by` under `cmp_minmax`)
- Floats held as keys (map keys, queue priorities) take the `typed_floats` type of their sign and finiteness, `NonNaN` admitting infinities
- `typed_floats` arithmetic returns the strictest type its operands guarantee, and `f64` where NaN can result (`NonNaN - NonNaN`) passes `new` again
- Boundary floats (decoded, measured) decode into the `typed_floats` type their readers need, refusing NaN and any infinity it excludes
- Floats narrow through `cast::<f32>()` under `float_conversions`
- Floats become integers through `to_int_checked` mapped to a refusal for input, `to_int_strict` for a proved range, `to_int_saturating` for a clamp
- Float-to-integer conversions truncate toward zero, and a value read as rounded passes through `round`, `floor`, or `ceil` first
- Generic float-to-integer bodies bound `f64: FloatToInt<T>` under `convert_float_to_int`
- Use ordinary arithmetic for bounds and branch decisions. `algebraic_*` permits NaN from finite inputs and can vary across calls
- Whole arrays reduce through `ndarray` `sum` and `dot`, and `core::simd` lanes enter beside the benchmark showing their gain
- Wrapped values (an angle, a longitude) take `rem_euclid`, where `%` keeps the dividend's sign
- `Unit::try_new_and_get` returns a direction with its norm, and `None` for a norm at or below the caller's threshold
- Empty float `sum` is `-0.0`, and a total a reader sees folds from `0.0_f64`
- Members returning NaN for no samples (`Data::quantile`, `WeightedMean::mean`) run after the caller refuses an empty input
- Undefined results (`0.0 / 0.0`) become absence through `NonNaN::new(value).ok()`, and an infinity stays a value

Float forms a member or the language already states rebuild to it:

| [INDEX] | [FOUND]                                                          | [REBUILD]                                                  |
| :-----: | :--------------------------------------------------------------- | :--------------------------------------------------------- |
|  [01]   | Method on an unsuffixed literal or a value seeded by one         | Suffixed literal (`0.0_f64`, `2049_usize`) fixing its type |
|  [02]   | `fold([first; 2], \|[low, high], x\| ..)` seeding a range        | `minmax_by(f64::total_cmp).into_option()`                  |
|  [03]   | Arm restating an IEEE 754 result (`f64::INFINITY` for `x / 0.0`) | Plain operation, its infinity signed by both operands      |
|  [04]   | `outer.x0 <= inner.x0 + tolerance && ..` per coordinate          | `outer.inflate(tolerance, tolerance).contains_rect(inner)` |

## [03]-[TOLERANCES]

Tolerances and limits are values a caller passes, and comparisons read them:
- Tolerances pair an absolute part for values near zero with a relative part for values of any magnitude
- Tolerances on a derived quantity (an offset's perimeter, a swept area) scale the caller's tolerance by the measure the operation acts on
- Comparisons take `almost::equal_with(a, b, relative)` for nonzero values and `almost::zero_with(value, absolute)` against zero
- `almost` panics in debug builds on a `relative` outside `[EPSILON, 1)` or an `absolute` not above zero
- Rank and residual tests scale machine noise by their problem as `f64::EPSILON * n * max`, `n` its dimension and `max` its largest magnitude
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

`Length`, `Velocity`, and `Time` come from `uom::si::f64`, `travel` declared to return a `Length` fails to compile, and `span` serves each dimension whose kind implements `marker::Sub`:
- `ThermodynamicTemperature` implements neither `marker::Sub` nor `Sub` of itself
- Differences of 2 temperature readings build a `TemperatureInterval` from both read in one unit

Plain values meet quantities at fixed points:
- Kernels over `f64` read each quantity once through `get::<meter>()` and return through `Length::new::<meter>`
- `Q::new::<U>(q.get::<U>())` restates `q`, and the quantity passes as it is
- Angles cross every public signature as `Angle`, trigonometry staying on quantities (`Angle::sin_cos`, `y.atan2(x)` over one dimension)
- Const quantities are a `const fn` building `Quantity { dimension: PhantomData, units: PhantomData, value }` in base units
- Quantities serialize as their bare base-unit value, and a decoded number reads as base units
- Durations build through their unit's constructor (`Duration::from_mins`, `SignedDuration::from_hours`)

## [05]-[SOLVERS]

Numerical methods a package implements (roots, integrals, factorizations, transforms, programs) are its members:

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

Reuse symbolic analysis while the nonzero pattern stays fixed. For a fixed number of entries, use the same array width when building the pattern and supplying new values.

```rust
#[derive(Debug)]
pub struct Pattern<const N: usize> {
    symbolic: SymbolicLlt<usize>,
    structure: SymbolicSparseColMat<usize>,
    order: Argsort<usize>,
}

impl<const N: usize> Pattern<N> {
    pub fn new(size: usize, entries: &[Pair<usize, usize>; N]) -> Result<Self, CreationError> {
        let (structure, order) = SymbolicSparseColMat::try_new_from_indices(size, size, entries)?;
        Ok(Self { symbolic: SymbolicLlt::try_new(structure.as_ref(), Side::Lower)?, structure, order })
    }

    pub fn factor(&self, values: &[f64; N]) -> Result<Llt<usize, f64>, LltError> {
        let matrix = SparseColMat::new_from_argsort(self.structure.clone(), &self.order, values)?;
        Llt::try_new_with_symbolic(self.symbolic.clone(), matrix.as_ref(), Side::Lower)
    }
}
```

- Supply values in the original entry order. The permutation groups entries into sparse columns, including multiple entries at one coordinate
- For dynamic patterns derive values from the retained entries, or resolve external values to the pattern's count once before `new_from_argsort`, which asserts that count
- `SymbolicLlt` clones share the analysis. Reuse the numerical factor when only the right-hand side changes, and use `Solve::solve_in_place` to reuse that buffer
- Value sets that are not positive definite return `LltError::Numeric`, and `LltError::Generic` holds an allocation failure
