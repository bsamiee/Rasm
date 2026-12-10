# [NUMERICS]

Numeric code selects explicit overflow, mixed-sign, bit-manipulation, and floating-point contracts in place of wrap-around, implicit conversions, or unsafe math flags.

## [01]-[INTEGER_SAFETY]

Signed integer overflow is undefined behavior and mixed signed/unsigned comparisons silently promote negative values to large positives. Use standard library checked and saturating primitives directly:

| [INDEX] | [NEED]                                | [OPERATION]                                                                 |
| :-----: | :------------------------------------ | :-------------------------------------------------------------------------- |
|  [01]   | Detect overflow into `std::optional`  | `ckd_add`, `ckd_sub`, `ckd_mul` (`<stdckdint.h>`)                           |
|  [02]   | Clamp overflow to type bounds         | `std::saturating_add`, `saturating_sub`, `saturating_mul`, `saturating_div` |
|  [03]   | Narrowing conversion clamped to range | `std::saturating_cast<Target>(value)`                                       |
|  [04]   | Safe signed vs unsigned comparison    | `std::cmp_less`, `cmp_less_equal`, `cmp_greater`, `cmp_equal`               |
|  [05]   | Runtime representability check        | `std::in_range<Target>(value)`                                              |

```cpp
template <std::integral Target, std::integral Source>
constexpr auto checked_narrow(Source value) noexcept -> std::optional<Target> {
    return std::in_range<Target>(value) ? std::optional{static_cast<Target>(value)} : std::nullopt;
}

template <std::integral Target>
constexpr auto checked_mul(Target lhs, Target rhs) noexcept -> std::optional<Target> {
    Target out{};
    return ckd_mul(&out, lhs, rhs) ? std::nullopt : std::optional{out};
}
```

- Reject narrowing conversions at boundaries through `checked_narrow` before indexing or allocation
- Use `std::size_t` for counts and byte sizes, `std::ptrdiff_t` for signed strides, and fixed-width integers for storage and wire formats

## [02]-[BIT_OPERATIONS]

Express power-of-2 checks, alignment rounding, bit counting, and rotations through `<bit>` functions on unsigned integers in place of shift masks:

| [INDEX] | [OPERATION]                     | [FUNCTION]                              |
| :-----: | :------------------------------ | :-------------------------------------- |
|  [01]   | Test power of 2                 | `std::has_single_bit(x)`                |
|  [02]   | Round up or down to power of 2  | `std::bit_ceil(x)`, `std::bit_floor(x)` |
|  [03]   | Minimum bits to represent value | `std::bit_width(x)`                     |
|  [04]   | Population count                | `std::popcount(x)`                      |
|  [05]   | Leading or trailing zero bits   | `std::countl_zero(x)`, `countr_zero(x)` |
|  [06]   | Bitwise rotate left or right    | `std::rotl(x, n)`, `std::rotr(x, n)`    |

```cpp
template <std::unsigned_integral Target>
constexpr auto checked_bit_ceil(Target value) noexcept -> std::optional<Target> {
    constexpr auto limit = Target{1} << (std::numeric_limits<Target>::digits - 1);
    return value <= limit ? std::optional{std::bit_ceil(value)} : std::nullopt;
}
```

- Guard `std::bit_ceil(x)` through `checked_bit_ceil` so values above `Target{1} << (digits - 1)` return `std::nullopt` instead of overflowing
- Iterate sparse bitmasks with `std::countr_zero(mask)` and `mask &= mask - 1u` in place of scanning every bit position

## [03]-[FLOATING_POINT]

Compile numeric code with `-fno-fast-math -ffp-contract=fast` so FMA contraction activates while `std::isnan`, `std::isfinite`, signed zero, and compensated summation stay intact:
- Global `-ffast-math` implies `-ffinite-math-only` (collapsing `std::isnan` to `false`) and `-fassociative-math` (erasing compensated sum terms)
- Use `std::fma(a, b, c)` when single rounding is required (polynomial evaluation, exact product residuals)
- Reject non-finite inputs (`!std::isfinite(value)`) at domain boundaries through a `Refined` type so internal math reads proven finite values
- Compare floating-point keys totally through `std::strong_order` and fold `-0.0` to `+0.0` before sorting or key comparison

```cpp
struct Compensated_sum {
    double total{};
    double compensation{};
};

inline constexpr auto neumaier_sum = [](std::ranges::input_range auto&& samples) static -> double {
    const auto state = std::ranges::fold_left(samples, Compensated_sum{}, [](Compensated_sum acc, double value) static noexcept {
        const double next = acc.total + value;
        const double error = std::abs(acc.total) >= std::abs(value) ? (acc.total - next) + value : (value - next) + acc.total;
        return Compensated_sum{.total = next, .compensation = acc.compensation + error};
    });
    return state.total + state.compensation;
};
```

## [04]-[DIMENSIONAL_TYPES]

Distinguish incompatible physical quantities with dedicated value types or `std::chrono::duration` so units never swap silently:

```cpp
struct Displacement {
    double meters{};
    friend constexpr auto operator+(Displacement a, Displacement b) noexcept -> Displacement { return {a.meters + b.meters}; }
};

struct Position {
    double meters{};
    friend constexpr auto operator-(Position a, Position b) noexcept -> Displacement { return {a.meters - b.meters}; }
    friend constexpr auto operator+(Position p, Displacement d) noexcept -> Position { return {p.meters + d.meters}; }
};
```

- Use `std::chrono::duration` and `std::chrono::time_point` for elapsed intervals and timestamps in place of raw `double` seconds
- Restrict arithmetic operators to dimensionally valid combinations (point minus point yields displacement, rejecting point plus point)
