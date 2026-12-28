# [METAL]

Write Metal Shading Language 4.1 as expressions over typed values. Use [Metal](../metal/Metal.md) for what the language, the host API and each GPU family guarantee.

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
- Use column-major matrices for transforms and transpose row-authored inputs explicitly
- Pass uniform records by value or `constant T&`. Use `const device T&` when a rejection can avoid loading the remaining fields
- Unqualified references and member functions cover `thread`, `threadgroup` and `device`. Uniforms need `constant T&` or a deduced `const T&`
- Declare a parameter that receives a member of the enclosing record as `const T&` or a value, as `const thread T&` refuses the default address space
- Copy a callable record from a `constant` buffer to a local before calling it, as its unqualified call operator rejects `constant`
- Give a C record the operation its own package declares as a call operator under `__METAL_VERSION__`, which leaves its layout alone
- Write an operation another package declares as an overload on the record (`drawn(record, site)`), as the record cannot include that package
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

- `dispersed` keeps the center alpha. Use it on opaque input or straight color with an explicit convention for transparent samples
- Capture the sampler or layer in the entry point. Return a configured callable when its coefficients serve repeated evaluations
- Accept callable types through function templates, and put static taps in a generic lambda with a pack (`[&](const auto... tap)`)
- Pass an operation as `template <auto& Step>` and a field as `template <auto Member>` read through `value.*Member`
- Group fixed choices in one struct and pass its value (`fractal<Spec{.octaves = 4U, .ridged = true}>`), as each value names one specialization
- Keep private header operations `static inline`, and mark members defined outside their record `inline`
- Keep writes to a copied record in the caller. Apple's pipeline compiler can fail with `Internal compiler error` when a `[[gnu::noinline]]` function writes through a `thread` pointer or reference into that copy. This applies both to storing bytes at a variable offset and to assigning a whole member. Return the new value and let the caller assign it
- Pass a record over 128 bytes by `const T&`. Apple GPUs can lose fields when an out-of-line call takes or returns it by value
- Deduce the result (`auto`) of a template that takes `const T&`. A local `float2` can make `T` stand for `thread float2`, which cannot be a return type. When returning or storing `T` itself, take the argument by value or by `const thread T&`
- Give an overload for one type `const thread T&` beside a template that takes `const T&`, as the template matches a local value exactly and is called in its place
- Return a large record through `by_reference`, which constructs the result in place. Use `by_reference<true>` to keep a single out-of-line call when inlining repeated work makes a kernel too large to compile
- Mark the lambda it takes (`by_reference([&]() __attribute__((always_inline)) { ... })`), as the lambda gives its record by value
- Add `[[gnu::always_inline]]` to a small operation that hands a large record on by value, and nowhere else
- Qualify standard library calls and types with `metal::`
- Move an invariant to a preparatory operation when it determines resource shape, is reused across commands, or dominates repeated evaluation

Compose layers in a callable record. Both layers return premultiplied linear color. A fully opaque top hides the base. Each tap is pure, captures any required footprint, and can run independently.

```metal
template <typename Top, typename Base>
struct Over {
    Top top;
    Base base;

    auto operator()(const float2 at) const -> float4 {
        const float4 source = top(at);
        return source.a == 1.0F ? source : source + (1.0F - source.a) * base(at);
    }
};

template <typename Top, typename Base>
Over(Top, Base) -> Over<Top, Base>;
```

- `Over{stain, Over{wear, ground}}` evaluates layers from front to back until one is opaque
- Omit the guide and deduction fails, as MSL has no aggregate deduction

Pass a state forward when operations build on each other. Each stage takes the state so far and returns the next, and a recipe is a C struct of stage records that a host fills by name.

```metal
template <typename Stage>
static inline auto operator>>(const State held, const Stage stage) -> State {
    return stage(held);
}

template <typename Recipe, auto... Stage>
struct Formed {
    Recipe recipe;

    auto operator()(const State start) const -> State { return (start >> ... >> (recipe.*Stage)); }
};
```

- `Formed<Finish, &Finish::polish, &Finish::dust>` runs both stages of a recipe `Finish`. The fold needs parentheses around `recipe.*Stage`
- Pass state forward for the same sample. Resample a field when position or footprint changes
- Store an intermediate when consumers need results from other threadgroups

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
- Use `metal::mix` for a fractional weight between values
- Compute fragment derivatives in uniform control flow. Pass those gradients to a sample that only some fragments take
- SIMD reductions include the lanes executing them. For a full group, padding contributes the identity and every thread reaches each barrier
- Use `if constexpr` when the discarded expression would be ill-formed, as at the end of a template pack
- Keep runtime lookup indices in range. Dynamic matrix column selection can require scratch storage
- Map a finite set of distinct operations with exhaustive cases. Use `visible_function_table` when the shader selects a callee at runtime

Choose the representation at the point where its value becomes known.

| [INDEX] | [VALUE]                     | [REPRESENTATION]                  |
| :-----: | :-------------------------- | :-------------------------------- |
|  [01]   | Fixed type or operation     | Template argument                 |
|  [02]   | Pipeline variant            | Function constant                 |
|  [03]   | Authored control            | Uniform or spatial field          |
|  [04]   | Per-thread choice           | Coefficients or scalar expression |
|  [05]   | Fixed stage sequence        | Template fold                     |
|  [06]   | Graph fixed at link time    | Stitched function                 |
|  [07]   | Callee chosen in the shader | Visible function table            |

- Key a stitched graph by ordered calls and connections. Keep live parameters in bound records
- Export each stitchable stage once as `[[stitchable]]`

## [04]-[ITERATION]

Map independent outputs over the grid and expand static taps with packs. A saturating control stops at its declared maximum. A bound on one dispatch leaves the remaining input for later dispatches.

Here each pass applies up to 16 stencils to the same nine texels. The host binds all `total` matrices. Starting at zero, it advances `first` by `min(stencils_per_pass, total − first)` until it reaches `total`. The componentwise maximum carries the result between passes.

```metal
template <uint Most>
struct Steps {
    const uint count = Most;

    constexpr Steps() = default;
    explicit constexpr Steps(const uint wanted) : count(wanted < Most ? wanted : Most) {}
    explicit constexpr Steps(const float wanted) : Steps(wanted >= 1.0F ? wanted < float(Most) ? uint(wanted) : Most : 0U) {}
};

template <uint Most, typename State, typename Step>
static inline auto fold(const Steps<Most> steps, const State start, const Step step) -> State {
    State state = start;
    for (uint index = 0U; index < metal::min(steps.count, Most); ++index) { state = step(index, state); }
    return state;
}

struct Stencils {
    uint first;
    uint total;
};

constexpr constant uint stencils_per_pass = 16U;

static inline auto strongest(const metal::array<float3, 9> window, const device metal::float3x3* const weights,
                             const Stencils range, const float3 previous) -> float3 {
    const Steps<stencils_per_pass> steps(metal::subsat(range.total, range.first));
    return fold(steps, previous, [&](const uint index, const float3 peak) {
        const auto weight = weights[range.first + index];
        const auto response = [&](const auto... tap) { return (... + (window[tap] * weight[tap / 3U][tap % 3U])); };
        return metal::max(peak, metal::abs(response(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U, 8U)));
    });
}
```

- Include the shading package's bounded traversals (`fold`, `each`, `fold_grid`, `simd_scan`, `partition_point`) before writing one
- Share the pass capacity with the host. A seventeenth stencil starts a second pass and can supply the largest response
- Bound a walk over links by the number of links, and a walk along a ray by the cells it can cross
- Count nested visits across the grid, including transitions between lists and any final pass that applies the last result
- Derive static tap indices with `metal::integer_sequence` when the stencil follows one pattern
- Derive positions from the step count, as a `half` or `float` counter stops moving once its spacing passes the step
- Put termination on the state before the next step. A covered pixel can stop sampling early when the step has no collective operations
- Write the fold as a loop, as a recursive one can consume GPU stack per element under instrumentation or a specialization that skips inlining
- Use `simd_sum` for lane contributions and `simd_prefix_exclusive_sum` for ranks, and pick a stable winner by extremum, tie-break and one shuffle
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
- Clamp texture coordinates after floating-point conversion in the integer domain. Keep the conversion within its representable range

Keep arithmetic mode, intrinsic accuracy, and storage precision independent. A compensated sum returns its rounded value beside its rounding error, and reassociation would remove the second.

```metal
static inline auto two_sum(const float a, const float b) -> float2 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float sum = a + b;
    const float delta = sum - a;
    return float2(sum, (a - (sum - delta)) + (b - delta));
}
```

| [INDEX] | [CONTRACT]                | [EXPRESSION]                                                        |
| :-----: | :------------------------ | :------------------------------------------------------------------ |
|  [01]   | Work in powers of 2       | `exp2` and `log2` for exposure stops                                |
|  [02]   | Normalize bounded data    | `v * fast::rsqrt(length_squared(v) + FLT_MIN)` if zero maps to zero |
|  [03]   | Angles in half-turns      | `sinpi(x)` and `cospi(x)` avoid rounding the product `π * x` first  |
|  [04]   | Preserve quadrant or sign | `precise::atan2` with a defined zero-vector result                  |
|  [05]   | Wrap integer indices      | Integer remainder with a nonnegative projection                     |
|  [06]   | Separate nearby squares   | `(a - b) * (a + b)` when factors stay in range                      |
|  [07]   | Classify absent values    | `isnan` or `isfinite` under safe or relaxed math                    |
|  [08]   | Take a cube root          | `copysign(powr(abs(x), 1.0F / 3.0F), x)`, as MSL has no `cbrt`      |

- Use `math_mode(safe)` where reassociation changes the result. The pragma applies to its lexical scope, including lambdas
- Use `contract(off)` when separate rounding matters and explicit `fma` when one rounding is part of the equation
- With `a = 16777216` and `b = 1`, `two_sum` returns `a` and the error 1
- Recover a product's rounding error with `fma(a, b, -product)`. Both residual formulas need finite intermediates and representable errors
- Keep accumulators and sensitive intermediates in `float`. Scale representations that depend on subnormal values on devices that flush them
- Scope `safe` and `precise::` to the call or function that needs them, as precise division costs far more than its fast form
- Apply the representable range at every narrowing store, including imageblocks. Choose wider storage when higher values must survive

## [06]-[EFFECTS]

At the kernel boundary, acquire inputs, evaluate the result, and publish it. Share a sampled window across all operators consuming it. For a variable window, fold over signed texel coordinates. Reserve the sampler's offset argument for taps whose components fit `-8...7`.

```metal
[[kernel]] void edges(metal::texture2d<float, metal::access::read_write> out [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const device metal::float3x3* weights [[buffer(0)]],
    constant Stencils& range [[buffer(1)]],
    uint2 at [[thread_position_in_grid]]) {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const auto window = [&](const auto... tap) { return metal::array<float3, 9>{{source.read(edge, int2(at), int2(tap % 3 - 1, tap / 3 - 1)).rgb...}}; };
    const float3 previous = range.first == 0U ? float3(0.0F) : out.read(at).rgb;
    out.write(float4(strongest(window(0, 1, 2, 3, 4, 5, 6, 7, 8), weights, range, previous), 1.0F), at);
}
```

- Read the position through one helper that adds the dispatch origin (`grid_position()`), as a host can split the grid between commands
- Dispatch one thread per output texel. Keep the source separate and order each pass's writes before the next pass reads them
- Preserve the full peak in `rgba32Float` until the last pass. For an empty stencil set, clear the output to opaque black
- Combine adjacent positive weights with linear sampling at `b / (a + b)` and weight `a + b` when sampler rounding fits the error budget
- Match scratch formats to the consumer's values. A scalar uses one channel and a discrete label uses an integer texture
- Fuse pointwise transformations when they share a compatible working domain. Keep observable color conversion and quantization boundaries

## [07]-[PROCEDURAL_FIELDS]

Express style choices through parameters with named units and valid ranges. Preserve defaults at the authoring boundary and derive sampling geometry from them.

- Derive independent variation from stable element keys and explicit streams, drawing more than one value from each hash
- Turn the domain between octaves, as aligned lattices stack into visible lines, and damp each octave by the slope above it to keep ridges crisp
- Compute the footprint from derivatives or the coordinate transform. Keep normalization, support bounds, and sample offsets in the same space

Evaluate a differentiable field over a dual number to get its value and local slope together. Estimate unresolved slope variance from the field and pixel footprint.

```metal
template <int N>
struct Dual {
    float value;
    metal::vec<float, N> slope;

    auto mapped(const float level, const float rate) const -> Dual { return {level, rate * slope}; }

    friend auto operator+(const Dual a, const Dual b) -> Dual { return {a.value + b.value, a.slope + b.slope}; }
    friend auto operator*(const Dual a, const Dual b) -> Dual {
#pragma METAL fp math_mode(fast)
        return {a.value * b.value, a.slope * b.value + b.slope * a.value};
    }
    friend auto sin(const Dual a) -> Dual { return a.mapped(metal::sin(a.value), metal::cos(a.value)); }
    friend auto max(const Dual a, const Dual b) -> Dual { return a.value > b.value ? a : b; }
};

static inline auto coverage(const Dual<2> distance) -> float {
    const float width = metal::length(distance.slope);
    return width > 0.0F ? metal::saturate(0.5F - distance.value / width) : float(distance.value <= 0.0F);
}
```

- Seed coordinates with their change per pixel. `coverage` approximates a one-pixel ramp, with the boundary inside when the slope vanishes
- Convert height derivatives to metric slopes with both surface steps. A pixel gradient changes with the view
- Overload each function a field calls (`sqrt`, `exp`) through `mapped` with its derivative, and return the chosen side at `min` and `select`
- Differentiate a ratio `q = a / b` as `∇q = (∇a − q∇b) / b`, as the squared reciprocal of a small divisor can overflow where `q` and its slope fit
- Define the slope convention for `sqrt` and `length` at zero. At a tie `max` above takes the second slope
- Use `math_mode(fast)` for products only where its assumptions hold. It allows the compiler to drop terms with known zero slopes
- Differentiate both the corner values and the interpolation weights of gradient noise. Carry second derivatives where a consumer reads curvature
- Fade an octave as its wavelength nears the pixel and carry its unresolved slope variance separately from the local derivative

## [08]-[SPECIALIZATION]

Specialize only what changes the operation or its argument layout. Keep live values in the bound record.

```metal
#define INSTANTIATE(name, stage, form, ...) template [[host_name(name)]] [[stage]] decltype(form<__VA_ARGS__>) form<__VA_ARGS__>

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

INSTANTIATE("inverted", kernel, pass, inverted);
```

- Use one macro for every kind of entry point, the stage its argument, and give exported template instantiations distinct `[[host_name]]` values
- Use `inline` external linkage for template operations that appear in exported instantiations
- Mark optional bindings and their reads with the same function constant. Specialize `masked` to remove both
- Give a SwiftUI stitchable variant its own entry point when the operation requires a different static specialization
- Fill static tables in a `constexpr` function. Operators, matrix products and `metal::plus` evaluate at compile time
- Compute tables needing any other `metal::` function (`sqrt`, `min`, `dot`, `popcount`) on the host or in a preparatory kernel

MSL extends C++17, and these forms fail to compile with warnings as errors:

| [INDEX] | [REFUSED]                                       | [REPLACEMENT]                                   |
| :-----: | :---------------------------------------------- | :---------------------------------------------- |
|  [01]   | Base class, virtual function                    | Member holding the shared part, callable record |
|  [02]   | `concept`, `requires`                           | Case overloads, `metal::enable_if_t`            |
|  [03]   | `consteval`                                     | `constexpr`                                     |
|  [04]   | `pack...[I]`                                    | `metal::integer_sequence` on a template lambda  |
|  [05]   | Lambda at program scope or as template argument | Function or callable struct                     |
|  [06]   | `static` variable in a function                 | `constexpr constant` at program scope           |

## [09]-[SMELLS]

Use the expression that represents the operation's meaning.

| [INDEX] | [SMELL]                                                       | [REBUILD]                                                               |
| :-----: | :------------------------------------------------------------ | :---------------------------------------------------------------------- |
|  [01]   | `return -1.0F` for no hit, `Optional<float>` per distance     | NaN, `fmin` folds, `isfinite` where a hit is read                       |
|  [02]   | `switch (op)` over cases of one formula, `rank == 1 ? x : y`  | Bits decoded into coefficients, `template <int Rank>`                   |
|  [03]   | `float m; if (c) m = a; else m = b;`, an `if` mutating `.rgb` | `const float m = c ? a : b;`, `change ? float4(rgb(), color.a) : color` |
|  [04]   | Write in each arm for the same valid texel                    | One write of `covered ? shade() : blank` for independent shading        |
|  [05]   | Rounded-up grid for independent outputs                       | Exact threads where the kernel permits partial groups                   |
|  [06]   | Derivative function, or taps beside a height for its slope    | One field over `Dual`                                                   |
|  [07]   | Struct or function per combination of layers                  | Callable record with a deduction guide                                  |
|  [08]   | Row of `bool` and `uint` template parameters                  | One struct value                                                        |
|  [09]   | Saturating an input length at a dispatch limit                | Fold each remaining window into the previous result                     |
