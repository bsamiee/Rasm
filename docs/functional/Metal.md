# [METAL]

Functional, expression-oriented Metal Shading Language 4.1 over typed values, with safe math and precise functions for numeric contracts, relaxed math and fast functions where output tolerates both, and every warning as an error.

## [01]-[SHAPES]

One record with fields spanning every case replaces a tag, a union, and the `switch` reading them:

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

- `Shape{float2(0.0F), r}` is a disk, `{e, 0.0F}` a box, `{float2(l, 0.0F), r}` a stadium, and `{e, r}` a rounded box, and every lane runs one formula
- Declared types hold an invariant, a case consumers match, operations they own, or a layout a host shares, and other groups of floats are one vector
- `const auto [mean, spread] = measured(p)` names a returned vector's lanes or a struct's fields, and a lambda captures one as `[mean = mean]` alone
- One C header both sides compile, tags as `typedef enum Mode : uint32_t`, replaces a mirrored struct, and fields typed per side keep `static_assert`
- `packed_float3` takes 12 bytes at 4-byte alignment, `float3` 16 at 16, and `metal::float3x3` 48, so a host field takes the `simd` type of its size
- Uniforms are one named record there, taken as `constant T&`, as entries of a `constant float4*` and fields like `params0` hold meaning by position
- Cases sharing no formula keep a fixed-width enum tag beside their fields, as Metal refuses derived classes and virtual functions
- Records pass by value, as fields nothing reads never load, and by `const device T&` where a test rejects most, as a value loads before its test
- Value parameters and a template `const T&` take `constant`, plain `const float4&` every other space, and a `const constant` member `constant` alone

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
- Metal refuses `auto` parameters, `[]<uint... K>`, lambdas inside `decltype`, and calls to program-scope lambdas, so closures are template arguments
- Calls and types name `metal::`, as `-Wheader-hygiene` refuses `using namespace metal` in a header and matrix types have no global name
- Arithmetic on uniforms stands where it is read, since Metal runs it once per dispatch, so hosts pass authored values and no reciprocal or `exp2`
- Texture reads, barriers, run-time folds, and precise `powr`, `sin`, `atan2`, `fmod`, or `normalize` hold uniform work per thread, not `fast::` forms
- Statistics one pass reduces reach later ones in a `constant` buffer, as a 1x1 texture read keeps every value derived from it per thread

## [03]-[BRANCHING]

Tags decode into coefficients of one formula, as each Porter-Duff operator is a source factor and a destination factor:

```metal
static inline auto composite(const float4 source, const float4 destination, const uint op) -> float4 {
    const uint2 code = (uint2(op) >> uint2(0U, 2U)) & 3U;
    const float2 share = float2(code >> 1U) * float2(destination.a, source.a);
    const float2 factor = metal::select(share, 1.0F - share, bool2(code & 1U));
    return source * factor.x + destination * factor.y;
}
```

- Factor codes 0 to 3 decode to 0, 1, α, and 1 − α, `src_over` as `13U`, and `uint(codes >> (4U * op)) & 15U` reads a host tag's 4 bits from a `ulong`
- `select(a, b, mask)` takes `bool` vectors, which `?:` refuses, and runs both arms with their reads in every lane, so both arms stay total
- Scalar `?:` skips a costly arm or a read in SIMD-groups failing its test, `any(mask) ? select(a, lit(), mask) : a`, its costly arm in closure `lit`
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

Grids map, `simd_sum` and `simd_prefix_exclusive_sum` fold lanes, packs unroll constant counts, and run-time counts fold through a self call:

```metal
static inline auto strongest(const metal::array<float3, 9> window, constant metal::float3x3* const weights, const uint count) -> float3 {
    const auto peak = [=](const auto& self, const float3 held, const uint index) -> float3 {
        const auto response = [=](const auto... tap) { return (... + (window[tap] * weights[index][tap / 3U][tap % 3U])); };
        return index < count ? self(self, metal::max(held, metal::abs(response(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U, 8U))), index + 1U) : held;
    };
    return peak(peak, float3(0.0F), 0U);
}
```

- Self calls loop as the last act of a `?:` chain in their own lambda, beside scalar, vector, or call arms
- `: state` of a struct or 3+ columns recurses where `: done(state)` loops, as can a self call in a second lambda or beside a closure called twice
- Best-candidate folds hold candidate and score in one vector, `float4(select(held.rgb, c, d < held.a), min(held.a, d))`, so `: state` loops
- Recursion past the stack `maxCallStackDepth` reserves returns wrong values or hangs the GPU, and Nx `check--metal` reports each one left in AIR
- `-O0` and `-O1` keep every recursion, so debug libraries keep the default level
- Closures called twice at any depth below a step take `__attribute__((always_inline))` after their parameters, or arguments in place of captures
- Window folds step `at` to `select(at + int2(by.x, 0), int2(first.x, at.y + by.y), bool2(at.x + by.x > last.x))`, `by` 1 or a tile load's group size

## [05]-[FAILURE]

Metal has no exceptions or optional type, so a float holds absence as NaN and an integer as a fold identity:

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

- `precise::sqrt` of a negative discriminant is NaN and comparisons with NaN are false, so a miss fails both tests and an origin inside takes `exit`
- `lateral` is the offset normal to the unit `direction`, so its length keeps precision `b * b - length_squared(offset)` cancels at distant origins
- `fmin` and `min` both run `__metal_fmin`, which skips a NaN operand, so `fmin(hit(o, d, a), hit(o, d, b))` keeps the nearest hit, NaN if both miss
- `clamp`, `max(x, 0.0F)`, `smoothstep`, and `fast::sin` drop NaN, so `isfinite(t)` runs first and folds of `x` end in `select(r, NAN, any(isnan(x)))`
- `~0U` is an absent index under `simd_min(select(~0U, lane, found))` and 0 an absent count under `simd_sum`, so absent values fold away
- `assert` expands to `((void) 0)` in every build, so `static_assert` holds each invariant a constant expression decides
- Hosts refuse bad counts, indices, and tags before encoding, and kernels read them unguarded, as a 0 or clamp guard hides them from validation

`-fmetal-math-mode=relaxed` keeps NaN, reorders arithmetic, and fuses `a * b + c`, where `fast` folds `x / x` to 1 and `safe` divides slowly:

| [INDEX] | [EXPRESSION]                           | [FORM]                                                 | [REASON]                              |
| :-----: | :------------------------------------- | :----------------------------------------------------- | :------------------------------------ |
|  [01]   | `powr`, `exp`, `log`, `sqrt`, `length` | `fast::` on pixel and unit values, `exp2`, `log2`      | Precise slow path, none in base 2     |
|  [02]   | `normalize(v)`                         | `v * fast::rsqrt(length_squared(v) + FLT_MIN)`         | `fast::` of 0 is NaN, `max` drops NaN |
|  [03]   | `sin(M_PI_F * t)`, `cos(x)`            | `sinpi(t)`, `fast::cos(x)`                             | Exact quarter turns, slow `cos`       |
|  [04]   | `atan2(y, x)`, `tanh(x)`               | `precise::`, `fast::tanh(clamp(x, -8.0F, 8.0F))`       | NaN at `(0, 0)` and past 43, 0 before |
|  [05]   | `fmod(i, n)`, `i - n * floor(i / n)`   | `%`, `p - n * floor(p / n)` at `p = floor(i) + 0.5F`   | Relaxed `/` gives `n`, `fmod` a sign  |
|  [06]   | `sqrt(a * a - b * b)`, `1.0F - a / b`  | `sqrt((a - b) * (a + b))`, `1.0F - min(a / b, 1.0F)`   | Relaxed falls below 0 at `a == b`     |
|  [07]   | `x != x`, `(a - b) - error`            | `isnan(x)`, body of `math_mode(safe)`, `contract(off)` | `fast` folds test, `relaxed` sum      |

- `#pragma METAL fp math_mode(safe)` opens a body or follows every include, reaches lambdas but no called function, and fuses without `contract(off)`
- `precise::` names a call deciding a sign, a hash, or an error term, as a library's fast function flag reaches calls inside `math_mode(safe)`
- Unqualified and `metal::` names follow that flag, so a shared header names `fast::` or `precise::` at each call with values its range excludes
- Transforms over `half` textures scale each pass by a power of 2, as values below 6.1e-5 flush to 0 and the result is one flat color

## [06]-[EFFECTS]

Kernel bodies read, call pure functions, and write once per thread, and one window serves every value derived from it:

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

- `edges` reads 9 texels for any `count`, where one pass per weight set reads 9 each and holds a scratch texture between passes
- Thresholds and marks fold into the pass reading them, and `[[stitchable]]` functions joined in one `MTLFunctionStitchingGraph` run as one pass
- Windows load into `threadgroup` memory from 5x5 over 32-bit float texels, as direct reads are quicker at 3x3 and over 16-bit texels
- Neighbors of positive weights `a` and `b` fixed by position take one linear `sample` at `b / (a + b)`, rounded to 1/256, scaled by `a + b`
- Scratch textures hold the channels their reader uses, one for a scalar although `write` takes `float4`, and pixel labels take `texture2d<int>`
- Collectives, and `fwidth` or mipmapped `sample` in a fragment, run before any conditional, as a branch drops its inactive lanes from each
- Picture reductions run in one dispatch, adding a SIMD-group's `simd_sum` in one `simd_is_first()` atomic, where halving passes grow with its size
- Appends take the same atomic and rank lanes through `simd_prefix_exclusive_sum` after its `simd_broadcast_first`

## [07]-[DENSITY]

Variants collapse along the axis they vary: functions and element types into one template, flags into function constants, lanes and taps into packs:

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

| [INDEX] | [SMELL]                                                        | [REBUILD]                                                           |
| :-----: | :------------------------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | `return -1.0F` for no hit, `Optional<float>` per distance      | NaN, `fmin` folds, `isfinite` where a hit is read                   |
|  [02]   | `switch (op)` over cases of one formula, `rank == 1 ? x : y`   | Bits decoded into coefficients, `template <int Rank>`               |
|  [03]   | `float m; if (c) m = a; else m = b;`, an `if` mutating `.rgb`  | `const float m = select(b, a, c);`, `float4(mix(c.rgb, r, w), c.a)` |
|  [04]   | `out.write(blank, at); return;` before costly work             | One `write` of `valid ? texel() : blank` over closure `texel`       |
|  [05]   | `if (index >= count) return;` beside a `count` argument        | `dispatchThreads` of `count` threads, which starts none past it     |
|  [06]   | Uniform field holding `1.0F / x`, `threadgroup` slot beside it | Expression in the body                                              |
