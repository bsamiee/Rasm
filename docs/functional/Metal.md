# [METAL]

Write Metal Shading Language 4.1 as expressions over typed values. Use safe math and precise functions for numerical contracts, relaxed math and fast functions where the error budget permits, and treat warnings as errors.

## [01]-[SHAPES]

When a family shares an equation, let its parameters span the cases.

```metal
struct Shape {
    float2 half_extent;
    float radius;
};

static inline auto signed_distance(const Shape shape, const float2 p) -> float {
    const float2 q = metal::abs(p) - shape.half_extent;
    return metal::fast::length(metal::max(q, 0.0F)) + metal::min(metal::max(q.x, q.y), 0.0F) - shape.radius;
}
```

- `Shape{float2(0.0F), r}` is a disk, `{e, 0.0F}` a box, `{float2(l, 0.0F), r}` a stadium, and `{e, r}` a rounded box
- Use vectors for interchangeable components and named fields for quantities with different units, ranges, or coordinate spaces
- Use `const auto [mean, spread] = measured(p)` for returned components and capture a binding as `[mean = mean]`
- Share one C declaration and its layout assertions across host and shader. Give case tags a fixed-width underlying type
- Match host layout to Metal size and alignment. `packed_float3` is 12 bytes at alignment 4 and `float3` is 16 bytes at alignment 16
- Use column-major matrices for transforms. `metal::float3x3` occupies 48 bytes. Transpose row-authored inputs explicitly
- Pass uniform records by value or `constant T&`. Use `const device T&` when a rejection can avoid loading the remaining fields
- Use generic references across `thread`, `threadgroup`, and `device` in shared helpers. Qualify entry-point pointers and references
- Use an explicit `constant` address space for uniform references. Generic references cannot bind them
- Keep distinct operations distinct. Use fixed-width enum cases when a shared formula would obscure the meaning of their fields

## [02]-[FUNCTIONS]

Keep the operation on values independent of resource access. A callable argument supplies a sample in the caller's coordinate space.

```metal
template <typename Tap>
static inline auto dispersed(const Tap tap, const float2 at, const float2 spread) -> decltype(tap(at)) {
    const auto center = tap(at);
    return {tap(at - spread).r, center.g, tap(at + spread).b, center.a};
}
```

- Capture the sampler or layer in the entry point. Return a configured callable when its coefficients serve repeated evaluations
- Accept callable types through function templates. Generic lambda parameters and packs follow the supported C++17 forms
- Pass an operation as `template <auto& Step>` and a field as `template <auto Member>` read through `value.*Member`
- Group fixed choices in one struct and pass its value (`fractal<Spec{.octaves = 4U, .ridged = true}>`), as each value names one specialization
- Keep private header operations `static inline` and qualify standard library calls and types with `metal::`
- Derive cheap uniform expressions at their use. The compiler can hoist uniform work and may evaluate it per thread
- Move an invariant to a preparatory operation when it determines resource shape, is reused across commands, or dominates repeated evaluation
- Prefer a `constant` buffer for a statistic shared across lanes when the producer and consumer can use its layout

Compose callables in a record that holds both and is itself callable. Its deduction guide spells the closure types, so a stack of layers nests as an expression.

```metal
template <typename Top, typename Base>
struct Over {
    Top top;
    Base base;

    auto operator()(const float2 at) const -> float4 {
        const float4 source = top(at);
        return source + (1.0F - source.a) * base(at);
    }
};

template <typename Top, typename Base>
Over(Top, Base) -> Over<Top, Base>;
```

- `Over{stain, Over{wear, ground}}` evaluates 3 layers, and a caller adds, removes or reorders one by changing the expression
- Capture uniform fields by value (`[held = tint]`), as a record member cannot keep the address space of a `constant` reference

## [03]-[BRANCHING]

Encode choices as coefficients when the same equation evaluates them. Porter-Duff composition selects a source factor and a destination factor.

```metal
static inline auto composite(const float4 source, const float4 destination, const uint op) -> float4 {
    const uint2 code = (uint2(op) >> uint2(0U, 2U)) & 3U;
    const float2 share = float2(code >> 1U) * float2(destination.a, source.a);
    const float2 factor = metal::select(share, 1.0F - share, bool2(code & 1U));
    return source * factor.x + destination * factor.y;
}
```

- Factor codes 0 to 3 select 0, 1, α, and 1 − α. Source-over packs 1 and 3 as `13U`
- Use `metal::select` for total operands. Both expressions evaluate before scalar or per-component selection
- Use scalar `?:` around optional resource reads or expensive expressions. Divergent SIMD lanes can execute different arms
- Vote at the required scope before selecting an arm that uses derivatives or collectives. Select excluded lanes' result after the evaluation
- Keep runtime lookup indices in range. Dynamic matrix column selection can require scratch storage
- Map a finite set of distinct operations with exhaustive cases. Use `visible_function_table` for callable sequences supplied at runtime

Choose the representation at the point where its value becomes known.

| [INDEX] | [VALUE]                 | [REPRESENTATION]                  |
| :-----: | :---------------------- | :-------------------------------- |
|  [01]   | Fixed type or operation | Template argument                 |
|  [02]   | Pipeline variant        | Function constant                 |
|  [03]   | Authored control        | Uniform or spatial field          |
|  [04]   | Per-thread choice       | Coefficients or scalar expression |

## [04]-[ITERATION]

Map independent outputs over the grid, expand static taps with packs, and express variable work as a bounded fold.

```metal
static inline auto strongest(const metal::array<float3, 9> window, constant metal::float3x3* const weights, const uint count) -> float3 {
    return fold(0U, count, 1U, float3(0.0F), [&](const uint index, const float3 peak) {
        const auto response = [=](const auto... tap) { return (... + (window[tap] * weights[index][tap / 3U][tap % 3U])); };
        return metal::max(peak, metal::abs(response(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U, 8U)));
    });
}
```

- Derive static tap indices with `metal::integer_sequence` when the stencil follows one pattern
- Define the fold over a half-open range with positive stride and an initial accumulator. Keep its traversal at constant stack depth
- Put termination on the state before the next step. A covered pixel can stop sampling early when the step has no collective operations
- Tail-position lambdas can consume GPU stack per element, since inlining gives no bound across specializations and instrumentation modes
- Use `simd_sum` for lane contributions and `simd_prefix_exclusive_sum` for ranks. Inactive lanes contribute no value
- Let a group subtotal feed the next scope. Fill padding with the reduction identity and keep barriers in uniform group flow
- Pick a stable winner with the score extremum, a tie-breaking lane reduction, and one shuffle of the winning record
- Compact with one range reservation per group and prefix ranks. Preserve explicit sort order where the consumer depends on it
- Separate grid-wide producers and consumers into ordered passes when a threadgroup cannot see all inputs

## [05]-[FAILURE]

Choose an absence representation that composes with its consumer's fold. A miss can be NaN for a nearest-hit minimum.

```metal
static inline auto hit(const float3 origin, const float3 direction, const float4 sphere) -> float {
#pragma METAL fp math_mode(safe)
    const float3 offset = origin - sphere.xyz;
    const float b = metal::dot(offset, direction);
    const float3 lateral = offset - b * direction;
    const float root = metal::precise::sqrt(sphere.w * sphere.w - metal::length_squared(lateral));
    const float entry = -b - root;
    const float exit = -b + root;
    return entry > 0.0F ? entry : exit > 0.0F ? exit : NAN;
}
```

- Unit `direction` makes `lateral` the perpendicular offset. Its squared length avoids subtracting large squared distances
- Negative discriminants yield NaN. The comparisons fail on a miss and a ray starting inside takes `exit`
- Find the nearest hit with `metal::precise::fmin`. A number wins over NaN and matching NaNs preserve absence
- Classify absence before operations that can discard NaN. Select the sentinel after a fold when any missing input must propagate
- Use `~0U` as the absent lane for `simd_min` and zero as the absent contribution for `simd_sum`
- Use `static_assert` for constant-expression invariants. The Metal `assert` macro is a no-op
- Derive host dispatch bounds from semantic counts and preserve bounds for indices or counts generated on the GPU
- Clamp texture coordinates after floating-point conversion in the integer domain. Keep the conversion within its representable range

Keep arithmetic mode, intrinsic accuracy, and storage precision independent.

| [INDEX] | [CONTRACT]                | [EXPRESSION]                                                        |
| :-----: | :------------------------ | :------------------------------------------------------------------ |
|  [01]   | Work in powers of 2       | `exp2` and `log2` for exposure stops                                |
|  [02]   | Normalize bounded data    | `v * fast::rsqrt(length_squared(v) + FLT_MIN)` if zero maps to zero |
|  [03]   | Work in half-turns        | `sinpi` and `cospi`                                                 |
|  [04]   | Preserve quadrant or sign | `precise::atan2` with a defined zero-vector result                  |
|  [05]   | Wrap integer indices      | Integer remainder with a nonnegative projection                     |
|  [06]   | Separate nearby squares   | `(a - b) * (a + b)` when factors stay in range                      |
|  [07]   | Classify absent values    | `isnan` or `isfinite` under safe or relaxed math                    |

- Use `math_mode(safe)` where reassociation changes the result. The pragma applies to its lexical scope, including lambdas
- Use `contract(off)` when separate rounding matters and explicit `fma` when one rounding is part of the equation
- Use `precise::` or `fast::` per call where the contract differs from the library's default FP32 functions
- Keep accumulators and sensitive intermediates in `float`. Scale representations that depend on subnormal values on devices that flush them
- Apply the representable range at every narrowing store, including imageblocks. Choose wider storage when higher values must survive

## [06]-[EFFECTS]

At the kernel boundary, acquire inputs, evaluate the result, and publish it. Share a sampled window across all operators consuming it. For a variable window, fold over signed texel coordinates. Reserve the sampler's offset argument for taps whose components fit `-8...7`.

```metal
[[kernel]] void edges(metal::texture2d<float, metal::access::write> out [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant metal::float3x3* weights [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    uint2 at [[thread_position_in_grid]]) {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const auto window = [&](const auto... tap) { return metal::array<float3, 9>{{source.read(edge, int2(at), int2(tap % 3 - 1, tap / 3 - 1)).rgb...}}; };
    out.write(float4(strongest(window(0, 1, 2, 3, 4, 5, 6, 7, 8), weights, count), 1.0F), at);
}
```

- Use signed sampler reads for clamped integer offsets and `block_read<2, 1>` or `block_read<1, 2>` for adjacent full texels
- Preserve tap order, edge behavior, and missing-sample weights when combining reads. `gather` has its own four-sample channel order
- Share a tile when neighbors reuse enough samples. Derive the tile and its halo from the group geometry and tap support
- Combine adjacent positive weights with linear sampling at `b / (a + b)` and weight `a + b` when sampler rounding fits the error budget
- Match scratch formats to the consumer's values. A scalar uses one channel and a discrete label uses an integer texture
- Fuse pointwise transformations when they share a compatible working domain. Keep observable color conversion and quantization boundaries

## [07]-[PROCEDURAL_FIELDS]

Express style choices through parameters with named units and valid ranges. Preserve defaults at the authoring boundary and derive sampling geometry from them.

- Keep density, pitch, radius, and intensity independent
- Express lattice occupancy as a probability. Use a finite population when the count is exact
- Derive independent variation from stable element keys and explicit streams. Use a shared draw when the properties are intentionally correlated
- Compute the footprint from derivatives or the coordinate transform. Keep normalization, support bounds, and sample offsets in the same space
- Derive a conservative influence region from the material, filter, and motion. Use the same bound for evaluation, caching, and culling
- Keep discrete records and layer textures explicit. Distinguish approximate baked coverage from coverage that defines exact candidate membership
- Keep coverage, transmittance, and additive radiance distinct up to composition. Preserve the alpha convention at each entry point

Write a field once over a generic number. `float` returns its value, and a dual number returns its value with an exact slope at no extra tap. Slope supplies the normal, the footprint, and the variance roughness gains with distance.

```metal
template <typename T, int N>
struct Dual {
    T value;
    metal::vec<T, N> slope;

    friend auto operator+(const Dual a, const Dual b) -> Dual { return {a.value + b.value, a.slope + b.slope}; }
    friend auto operator*(const Dual a, const Dual b) -> Dual { return {a.value * b.value, a.slope * b.value + b.slope * a.value}; }
};

template <typename Height>
static inline auto normal_of(const Height height, const float2 at) -> float3 {
    const auto surface = height(Dual<float, 2>{at.x, float2(1.0F, 0.0F)}, Dual<float, 2>{at.y, float2(0.0F, 1.0F)});
    return metal::normalize(float3(-surface.slope, 1.0F));
}
```

- Overload each function a field calls (`sin`, `sqrt`, `mix`) for `Dual` by its chain rule
- Take the slope of the chosen side at `min`, `max` and `select`, where a derivative jumps

Use a composition of influence regions for sampling stages. Add a stencil radius to the maximum displacement when the stencil follows the displacement. Take the componentwise maximum when both stages sample independently from the same origin.

## [08]-[SPECIALIZATION]

Specialize only what changes the operation or its argument layout. Keep live values in the bound record.

```metal
#define INSTANTIATE_KERNEL(name, form, ...) template [[host_name(name)]] [[kernel]] decltype(form<__VA_ARGS__>) form<__VA_ARGS__>

constant bool masked [[function_constant(0)]];

inline auto inverted(const float4 color) -> float4 { return float4(color.a - color.rgb, color.a); }

template <auto& Step>
[[kernel]] void pass(metal::texture2d<float, metal::access::write> out [[texture(0)]],
    metal::texture2d<float, metal::access::read> image [[texture(1)]],
    metal::texture2d<float, metal::access::read> mask [[texture(2), function_constant(masked)]],
    uint2 at [[thread_position_in_grid]]) {
    const float4 color = image.read(at);
    out.write(metal::mix(color, Step(color), masked ? mask.read(at).r : 1.0F), at);
}

INSTANTIATE_KERNEL("inverted", pass, inverted);
```

- Use one declaration form per entry point kind and give exported template instantiations distinct `[[host_name]]` values
- Use `inline` external linkage for template operations that appear in exported instantiations
- Mark optional bindings and their reads with the same function constant. Specialize `masked` to remove both
- Give a SwiftUI stitchable variant its own entry point when the operation requires a different static specialization
- Derive static tables and transforms with constant expressions. Vector and matrix arithmetic, `metal::plus` and its siblings evaluate at compile time
- Math functions (`sqrt`, `cos`, `min`, `interleave`) evaluate at run time alone, so a table needing one fills on the host or in a preparatory kernel

## [09]-[SMELLS]

Use the expression that represents the operation's meaning.

| [INDEX] | [SMELL]                                                       | [REBUILD]                                                             |
| :-----: | :------------------------------------------------------------ | :-------------------------------------------------------------------- |
|  [01]   | `return -1.0F` for no hit, `Optional<float>` per distance     | NaN, `fmin` folds, `isfinite` where a hit is read                     |
|  [02]   | `switch (op)` over cases of one formula, `rank == 1 ? x : y`  | Bits decoded into coefficients, `template <int Rank>`                 |
|  [03]   | `float m; if (c) m = a; else m = b;`, an `if` mutating `.rgb` | `const float m = select(b, a, c);`, `float4(mix(c.rgb, r, w), c.a)`   |
|  [04]   | `out.write(blank, at); return;` before costly work            | One `write` of `valid ? texel() : blank` over closure `texel`         |
|  [05]   | Rounded-up grid for independent outputs                       | Exact threads where the kernel permits partial groups                 |
|  [06]   | Duplicate logical count and physical capacity                 | One work domain with derived padding                                  |
|  [07]   | Unconditional use of a device-specific intrinsic              | `metal::interleave` on supported GPUs, shared bit spreading elsewhere |
|  [08]   | Derivative function or 3 taps beside a height                 | One field over `Dual`                                                 |
|  [09]   | Struct or function per combination of layers                  | Callable record with a deduction guide                                |
|  [10]   | Row of `bool` and `uint` template parameters                  | One struct value                                                      |
|  [11]   | Base class, concept, template head on a lambda, `pack...[I]`  | Case overloads, `metal::enable_if_t`, function template over indices  |
