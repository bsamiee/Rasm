# [METAL]

Functional, expression-oriented Metal Shading Language over typed values, with explicit precision, dispatch shape, and resource ownership.

## [01]-[SHAPES]

One record with fields spanning every case replaces a tag, a union, and the `switch` reading them:

```metal
struct Shape {
    float2 half_extent;
    float radius;
};

static inline auto signed_distance(const Shape shape, const float2 p) -> float {
    const float2 q = abs(p) - shape.half_extent;
    return fast::length(max(q, 0.0F)) + min(max(q.x, q.y), 0.0F) - shape.radius;
}
```

- `Shape{float2(0.0F), r}` is a disk, `{e, 0.0F}` a box, `{float2(l, 0.0F), r}` a stadium, and `{e, r}` a rounded box, and every lane runs one formula
- Declared types hold an invariant, a case consumers match, operations they own, or a layout a host shares, and other groups of floats are one vector
- `const auto [mean, spread] = measured(p)` names a returned vector's lanes or a struct's fields, and a lambda captures one as `[mean = mean]` alone
- Declare shared records and fixed-width tags once in C. Assert size, alignment and offsets on each compiler path
- Distinguish packed vector fields from SIMD-aligned fields. Match array stride, column layout and buffer-offset alignment before binding
- Uniforms are one named record there, taken as `constant T&`, as entries of a `constant float4*` and fields like `params0` hold meaning by position
- Cases sharing no formula keep a `uint` tag beside their fields, as Metal refuses derived classes and virtual functions
- Records pass by value, as fields nothing reads never load, and by `const device T&` where a test rejects most, as a value loads before its test
- Value parameters and a template `const T&` take `constant`, plain `const float4&` refuses it, and a `const constant` member runs on `constant` alone

## [02]-[FUNCTIONS]

Header functions are `static inline`, take their subject first among at most 3 parameters, and receive what callers differ in as a closure:

```metal
template <typename Tap>
static inline auto dispersed(const Tap tap, const float2 at, const float2 spread) -> decltype(tap(at)) {
    const auto center = tap(at);
    return {tap(at - spread).r, center.g, tap(at + spread).b, center.a};
}
```

- `[&](const float2 p) { return layer.sample(p); }` taps a `SwiftUI::Layer` as `half4`, `image.sample(linear, p)` a texture as `float4`
- Stages configured once are closures a function returns, `[gain = exp2(stops)](const auto c) { return c * decltype(c.x)(gain); }`, `half4` included
- Use function templates and generic lambda parameters. Pass closure types as template arguments to reuse code across address spaces
- Place algebra near its consumer. Move expensive frame-uniform work to a shared preparation step when generated code repeats it per invocation
- Pass reduced statistics to later passes through the representation their readers use, with visibility from the producing dispatch

## [03]-[BRANCHING]

Tags decode into coefficients of one formula, as each Porter-Duff operator is a source factor and a destination factor:

```metal
static inline auto composite(const float4 source, const float4 destination, const uint op) -> float4 {
    const uint2 code = (uint2(op) >> uint2(0U, 2U)) & 3U;
    const float2 share = float2(code >> 1U) * float2(destination.a, source.a);
    const float2 factor = select(share, 1.0F - share, bool2(code & 1U));
    return source * factor.x + destination * factor.y;
}
```

- Factor codes 0 to 3 decode to 0, 1, α, and 1 − α, `src_over` as `13U`, and `uint(codes >> (4U * op)) & 15U` reads a host tag's 4 bits from a `ulong`
- Both inputs of `select(a, b, mask)` must be valid in every participating lane, including texture and buffer reads
- Use `valid ? sample() : blank` for a guarded read. A mixed SIMD-group can still execute both arms with their active lanes
- Use `simd_any(valid)` for a group-wide decision and keep any lane-specific read guarded by that lane's validity
- Run-time picks index a lane, `float4(a, b, c, d)[i]`, and nest `select` among vectors, as an indexed matrix takes a stack slot
- Open tag sets return from each case of a `switch` without `default`, which fails to compile with a case missing, or call `table[tag](p)` on a table

Divergent lanes of a SIMD-group run both arms, so the time a tag becomes known picks its encoding:

| [INDEX] | [TAG_KNOWN]        | [ENCODING]                                          | [DISPATCH]                      |
| :-----: | :----------------- | :-------------------------------------------------- | :------------------------------ |
|  [01]   | Compile time       | Template argument picking an overload or a row      | One instantiation per case      |
|  [02]   | Pipeline creation  | `[[function_constant]]` value passed as an argument | Specialization deletes arms     |
|  [03]   | Dispatch           | `flag ? f(a) : f(b)` over one closure `f`           | One arm runs, all arms compile  |
|  [04]   | Thread, same shape | Bits of one `uint` decoded into coefficients        | No branch                       |
|  [05]   | Thread, open set   | Closed `switch` or `visible_function_table` call    | Every arm with a live lane runs |

## [04]-[ITERATION]

Map independent outputs over the grid. Reduce and rank across active lanes with SIMD-group collectives. Unroll small fixed tap sets with packs. Fold over a dynamic count in the kernel when the compiler lowers the tail call to iteration.

```metal
static inline auto strongest(const array<float3, 9> window, constant float3x3* const weights, const uint count) -> float3 {
    const auto peak = [=](const auto& self, const float3 held, const uint index) -> float3 {
        const auto response = [=](const auto... tap) { return (... + (window[tap] * weights[index][tap / 3U][tap % 3U])); };
        return index < count ? self(self, max(held, abs(response(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U, 8U))), index + 1U) : held;
    };
    return peak(peak, float3(0.0F), 0U);
}
```

- Keep the accumulator in a fixed-size value. A best-candidate fold carries both the candidate and its score
- Use a bounded local loop when a tail call survives lowering. Reserve pipeline stack depth for bounded call graphs that genuinely recurse
- Move a large reduction to SIMD-group or staged partial reductions when a per-thread fold defeats occupancy or serializes the workload
- Choose exact grids for independent outputs. Use full groups and neutral inputs when the algorithm depends on fixed group shape
- Bound every cooperative tile load by the source extent and stride it by the actual group shape. Keep all participating lanes at the barrier

## [05]-[FAILURE]

Use NaN for absent floating-point results when every consumer preserves it. Keep a validity field when the data format or math mode loses NaN. The ray below uses a unit direction and returns the nearest forward sphere hit.

```metal
static inline auto hit(const float3 origin, const float3 direction, const float4 sphere) -> float {
#pragma METAL fp math_mode(safe)
    const float3 offset = origin - sphere.xyz;
    const float b = dot(offset, direction);
    const float discriminant = b * b - length_squared(offset) + sphere.w * sphere.w;
    const float root = precise::sqrt(discriminant);
    const float entry = -b - root;
    const float exit = -b + root;
    return entry > 0.0F ? entry : exit > 0.0F ? exit : NAN;
}
```

- Negative discriminants produce NaN with precise square root. From inside the sphere, the positive farther root is the exit
- `fmin` and `fmax` return whichever operand is not NaN, so `fmin(hit(o, d, a), hit(o, d, b))` keeps the nearest hit and stays NaN where both miss
- `clamp`, `min`, `max`, `smoothstep`, and `fast::sin` drop NaN, so `isfinite(t)` runs first and folds of `x` end in `select(r, NAN, any(isnan(x)))`
- `~0U` is an absent index under `simd_min(select(~0U, lane, found))` and 0 an absent count under `simd_sum`, so absent values fold away
- Use `static_assert` for compile-time invariants. Encode a validity result when GPU-derived inputs can violate a runtime precondition
- Validate CPU-provided bounds before encoding. Guard indices derived in a shader before using them in resource reads or writes

`-fmetal-math-mode=relaxed` keeps NaN, reorders arithmetic, and fuses `a * b + c`, where `fast` folds `x / x` to 1 and `safe` divides slowly:

| [INDEX] | [EXPRESSION]                           | [FORM]                                                 | [REASON]                              |
| :-----: | :------------------------------------- | :----------------------------------------------------- | :------------------------------------ |
|  [01]   | `powr`, `exp`, `log`, `sqrt`, `length` | `fast::` on pixel and unit values, `exp2`, `log2`      | Precise slow path, none in base 2     |
|  [02]   | `normalize(v)`                         | `v * fast::rsqrt(length_squared(v) + FLT_MIN)`         | `fast::` of 0 is NaN, `max` drops NaN |
|  [03]   | `sin(M_PI_F * t)`, `cos(x)`            | `sinpi(t)`, `fast::cos(x)`                             | Exact quarter turns, slow `cos`       |
|  [04]   | `atan2(y, x)`, `tanh(x)`               | `precise::`, `fast::tanh(clamp(x, -8.0F, 8.0F))`       | NaN at `(0, 0)` and past 43, 0 before |
|  [05]   | `fmod(i, n)`, `i - n * floor(i / n)`   | `%`, `p - n * floor(p / n)` at `p = floor(i) + 0.5F`   | Relaxed `/` gives `n`, `fmod` a sign  |
|  [06]   | `sqrt(a * a - b * b)`, `1.0F - a / b`  | `sqrt((a - b) * (a + b))`, `1.0F - min(a / b, 1.0F)`   | Relaxed falls below 0 at `a == b`     |
|  [07]   | `x != x`, `(a - b) - error`            | `isnan(x)`, body of `math_mode(safe)`, `contract(off)` | Relaxed math can fold both            |

- `#pragma METAL fp math_mode(safe)` opens a body or follows every include, reaches lambdas but no called function, and fuses without `contract(off)`
- `precise::` names a call deciding a sign, a hash, or an error term, as a library's fast function flag reaches calls inside `math_mode(safe)`
- Unqualified and `metal::` names follow that flag, so a shared header names `fast::` or `precise::` at each call with values its range excludes
- Choose precision from the smallest signal and the accumulated error. Keep float accumulators when half storage serves the bandwidth requirement

## [06]-[RESOURCE_ACCESSES]

Entry points own resource reads, synchronization and writes. Pure functions own the value calculation. A single neighborhood can feed multiple measures.

```metal
[[kernel]] void edges(texture2d<float, access::write> out [[texture(0)]],
    texture2d<float, access::read> source [[texture(1)]],
    constant float3x3* weights [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    uint2 at [[thread_position_in_grid]]) {
    constexpr sampler edge(coord::pixel, address::clamp_to_edge);
    const auto window = [&](const auto... tap) { return array<float3, 9>{{source.read(edge, int2(at), int2(tap % 3 - 1, tap / 3 - 1)).rgb...}}; };
    out.write(float4(strongest(window(0, 1, 2, 3, 4, 5, 6, 7, 8), weights, count), 1.0F), at);
}
```

- `edges` reads 9 texels for any `count`, where one pass per weight set reads 9 each and holds a scratch texture between passes
- Fuse pointwise steps that share values. Split stages for changed grids, global ordering or smaller working sets that outweigh memory traffic
- Use threadgroup tiles when shared taps amortize the halo, barriers and storage. Direct reads suit small windows with effective texture caching
- Combine adjacent positive taps with a linear sample at `b / (a + b)` scaled by `a + b` when the sampling precision meets the error budget
- Scratch textures hold the channels their reader uses, one for a scalar although `write` takes `float4`, and pixel labels take `texture2d<int>`
- Reduce the intended active lanes, supplying identity values for excluded elements where the algorithm needs every lane
- Compute implicit derivatives in uniform fragment control flow. Use explicit gradients where a sample must depend on a divergent branch
- Aggregate per SIMD-group before atomics. Use a second reduction pass when contention or reproducible accumulation order matters
- For unordered appends, reserve one range per group, broadcast its base and add each lane's exclusive rank
- For stable appends, scan per-group counts in input order before scattering. Carry payload identity so ties and reordered inputs stay meaningful
- Pass bounded output ranges and counts from compaction to the indirect consumer. Order the consumer's stage after argument and payload writes

## [07]-[DENSITY]

Variants collapse along the axis they vary: functions and element types into one template, flags into function constants, lanes and taps into packs:

```metal
#define INSTANTIATE_KERNEL(name, form, ...) template [[host_name(name)]] [[kernel]] decltype(form<__VA_ARGS__>) form<__VA_ARGS__>

constant bool masked [[function_constant(0)]];

inline auto inverted(const float4 color) -> float4 { return float4(color.a - color.rgb, color.a); }

template <auto& Step>
[[kernel]] void pass(texture2d<float, access::write> out [[texture(0)]],
    texture2d<float, access::read> image [[texture(1)]],
    texture2d<float, access::read> mask [[texture(2), function_constant(masked)]],
    uint2 at [[thread_position_in_grid]]) {
    const float4 color = image.read(at);
    out.write(mix(color, Step(color), masked ? mask.read(at).r : 1.0F), at);
}

INSTANTIATE_KERNEL("inverted", pass, inverted);
```

- One macro per function kind writes instantiations, as in MLX: a written one names its type twice and no template or alias holds `[[host_name]]`
- `[[host_name]]` names every instantiation, `[[stitchable]]` included, as a second one without it collides with the first's name
- Template arguments are `inline` functions, even in headers, as kernels over a `static` one or an unnamed-namespace type never reach the library
- Function constants pick an algorithm, as a uniform tag compiles every arm, and sliders stay uniforms, as each constant value compiles a pipeline
- SwiftUI sets no function constant, so a `[[stitchable]]` function takes one `[[host_name]]` instance per mode in place of a mode parameter
- Tags a function constant picks leave their record and enter headers as arguments, as kernels reading one need `newFunctionWithName:constantValues:`
- `masked` folds at pipeline creation, so a false one deletes the mask's binding with its read and one body serves both variants
- `constexpr constant` matrices derive from others through products, `transpose`, and `determinant`, and no math function is constant, `min` included

## [08]-[SMELLS]

Each smell takes the rebuild beside it:

| [INDEX] | [SMELL]                                                       | [REBUILD]                                                           |
| :-----: | :------------------------------------------------------------ | :------------------------------------------------------------------ |
|  [01]   | `return -1.0F` for no hit, `Optional<float>` per distance     | NaN, `fmin` folds, `isfinite` where a hit is read                   |
|  [02]   | `switch (op)` over cases of one formula, `rank == 1 ? x : y`  | Bits decoded into coefficients, `template <int Rank>`               |
|  [03]   | `float m; if (c) m = a; else m = b;`, an `if` mutating `.rgb` | `const float m = select(b, a, c);`, `float4(mix(c.rgb, r, w), c.a)` |
|  [04]   | `out.write(blank, at); return;` before costly work            | One `write` of `valid ? texel() : blank` over closure `texel`       |
|  [05]   | Rounded-up grid for an independent output per element         | Exact `dispatchThreads` on supported devices                       |
|  [06]   | One counter update per visible instance                       | Per-group reservation, then an indirect draw                         |
