# [NUMERICS]

## [01]-[INTEGER_SAFETY]

Values that can leave their type's range take standard checked and saturating primitives:

| [INDEX] | [NEED]                                | [OPERATION]                                                                 |
| :-----: | :------------------------------------ | :-------------------------------------------------------------------------- |
|  [01]   | Detect overflow                       | `ckd_add`, `ckd_sub`, `ckd_mul` (`<stdckdint.h>`)                           |
|  [02]   | Clamp overflow to type bounds         | `std::saturating_add`, `saturating_sub`, `saturating_mul`, `saturating_div` |
|  [03]   | Narrowing conversion clamped to range | `std::saturating_cast<Target>(value)`                                       |
|  [04]   | Safe signed vs unsigned comparison    | `std::cmp_less`, `cmp_less_equal`, `cmp_greater`, `cmp_equal`               |
|  [05]   | Runtime representability check        | `std::in_range<Target>(value)`                                              |

`std::saturating_div` requires a nonzero divisor. Test representability before narrowing, and consume the output of `ckd_*` only on success:

```cpp
template <typename Number>
concept Integer = std::same_as<Number, std::remove_cvref_t<Number>> && requires(Number value) { std::saturating_add(value, value); };

template <Integer Target, Integer Source>
constexpr auto checked_narrow(Source value) noexcept -> std::optional<Target> {
    return std::in_range<Target>(value) ? std::optional{static_cast<Target>(value)} : std::nullopt;
}

template <Integer Target>
auto checked_mul(Target lhs, Target rhs) noexcept -> std::optional<Target> {
    Target out{};
    return ckd_mul(&out, lhs, rhs) ? std::nullopt : std::optional{out};
}
```

## [02]-[BIT_OPERATIONS]

Use `<bit>` to test unsigned values with `has_single_bit`, count bits, and rotate words.

```cpp
template <typename Target>
    requires requires(Target value) { std::bit_floor(value); }
constexpr auto checked_bit_ceil(Target value) noexcept -> std::optional<Target> {
    return value <= std::bit_floor(std::numeric_limits<Target>::max()) ? std::optional{std::bit_ceil(value)} : std::nullopt;
}
```

- `std::bit_ceil` rounds zero to one and has undefined behavior when the rounded value exceeds the type's range
- Clear the lowest set bit with `rest & (rest - 1U)` in `flux::unfold`. Stop at zero and use `std::countr_zero` to read each index

## [03]-[FLOATING_POINT]

- Build non-finite checks and rounding error calculations without `-ffast-math`, which assumes finite values and permits reassociation
- Use `std::fma(a, b, c)` when single rounding is required. Disable contraction when an algorithm depends on rounding the multiply and add separately
- Reject non-finite inputs when the domain requires finite values, and check intermediate results that can overflow with finite operands
- Order floating-point keys with `std::strong_order` when NaN must have an order. Normalize signed zeros only when the key treats both as equivalent

Compensated summation requires round-to-nearest arithmetic, ordered additions, and finite intermediates:

```cpp
inline constexpr auto compensated_sum = [](std::ranges::input_range auto&& samples) static -> double {
    const auto [total, error] = std::ranges::fold_left(samples, std::pair{0.0, 0.0}, [](auto held, double value) static {
        const double next = held.first + value;
        const double added = next - held.first;
        const double residual = (held.first - (next - added)) + (value - added);
        return std::pair{next, held.second + residual};
    });
    return total + error;
};
```

## [04]-[DIMENSIONAL_TYPES]

Represent a point relative to an origin and a displacement as a quantity. For physical units, `mp_units::quantity_point` and `mp_units::quantity` enforce the distinction and check unit compatibility:

```cpp
using mp_units::si::unit_symbols::deg_C;

constexpr auto start = mp_units::point<deg_C>(20.0);
constexpr auto increase = mp_units::delta<deg_C>(5.0);
constexpr auto finish = start + increase;
static_assert(finish - start == increase);
```

- Use `std::chrono::duration` and `std::chrono::time_point` for elapsed intervals and timestamps, the same affine pair over time
