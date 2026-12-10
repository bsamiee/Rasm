# [NUMERICS]

Numeric code selects explicit overflow, mixed-sign, bit-manipulation, and floating-point contracts in place of wrap-around, implicit conversions, or unsafe math flags.

## [01]-[INTEGER_SAFETY]

Values that can leave their type's range take standard checked and saturating primitives:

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

## [02]-[BIT_OPERATIONS]

Power-of-2 checks, alignment rounding, bit counting, and rotations call `<bit>` functions on unsigned integers in place of shift masks:

```cpp
template <std::unsigned_integral Target>
constexpr auto checked_bit_ceil(Target value) noexcept -> std::optional<Target> {
    return value <= std::bit_floor(std::numeric_limits<Target>::max()) ? std::optional{std::bit_ceil(value)} : std::nullopt;
}
```

- `std::bit_ceil` is undefined above the largest power of 2 a type holds, which `checked_bit_ceil` returns as `std::nullopt`
- Visit set bits with `flux::unfold([](auto rest) static { return rest & (rest - 1U); }, mask).take_while(std::identity{})` and `std::countr_zero`

## [03]-[FLOATING_POINT]

Compile numeric code with `-ffp-contract=fast`, which fuses multiply-adds across statements and keeps `std::isnan`, `std::isfinite`, signed zero, and compensated summation intact:
- Global `-ffast-math` implies `-ffinite-math-only` (collapsing `std::isnan` to `false`) and `-fassociative-math` (erasing compensated sum terms)
- Use `std::fma(a, b, c)` when single rounding is required (polynomial evaluation, exact product residuals)
- Reject non-finite inputs (`!std::isfinite(value)`) at domain boundaries through a `Refined` type so internal math reads proven finite values
- Compare floating-point keys totally through `std::strong_order` and fold `-0.0` to `+0.0` before sorting or key comparison

```cpp
inline constexpr auto compensated_sum = [](std::ranges::input_range auto&& samples) static -> double {
    const auto [total, error] = std::ranges::fold_left(samples, std::pair{0.0, 0.0}, [](auto held, double value) static {
        const double next = held.first + value;
        const double added = next - held.first;
        return std::pair{next, held.second + (held.first - (next - added)) + (value - added)};
    });
    return total + error;
};
```

## [04]-[DIMENSIONAL_TYPES]

Units and roles are parameters of one type, where positions weigh 1 and displacements 0, so `+` and `-` exist only where the resulting weight is 0 or 1:

```cpp
template <typename Unit, int Weight>
    requires(Weight == 0 || Weight == 1)
struct Affine {
    double value{};
    auto operator<=>(const Affine&) const = default;
};

template <typename Unit, int Left, int Right>
constexpr auto operator+(Affine<Unit, Left> a, Affine<Unit, Right> b) -> Affine<Unit, Left + Right> {
    return {a.value + b.value};
}

template <typename Unit, int Left, int Right>
constexpr auto operator-(Affine<Unit, Left> a, Affine<Unit, Right> b) -> Affine<Unit, Left - Right> {
    return {a.value - b.value};
}

using Position = Affine<struct Meters, 1>;
using Displacement = Affine<struct Meters, 0>;
```

- Use `std::chrono::duration` and `std::chrono::time_point` for elapsed intervals and timestamps, the same affine pair over time
