# [METAL]

Metal Shading Language device functions and kernels written as typed expressions over values.

## [01]-[SHAPES]

One record whose fields span every case replaces a tag, a union, and the `switch` reading them:

```metal
struct Shape {
    float2 half_extent;
    float radius;
};

static inline auto signed_distance(const Shape shape, const float2 p) -> float {
    const float2 q = abs(p) - shape.half_extent;
    return length(max(q, 0.0F)) + min(max(q.x, q.y), 0.0F) - shape.radius;
}
```

- `Shape{float2(0.0F), r}` is a disk, `{e, 0.0F}` a box, `{float2(l, 0.0F), r}` a stadium, and `{e, r}` a rounded box, and every lane runs one formula
- Declared shapes hold an invariant a private constructor enforces behind `of(v)`, a case consumers match, owned operations, or a host-shared layout
- Argument-only records, tag lists beside their table, and copies of a host struct or vertex output yield to attributes, table rows, and one header
- Thin types along one axis become one type over it: `vec<T, N>` per width, `Quantity<struct Meters>` per unit, `template <Config C>` per setting
- Cases sharing no formula keep a `uint` tag beside their fields, as Metal refuses derived classes and virtual functions
- Metal 4.1 generic pointers and `this` exclude `constant`, so records pass by value into inlined helpers and as `constant T&` into calls
- `uniform<T>` accepts a constant or another `uniform`, while `make_uniform(x)` wraps any value unchecked and each read assumes it uniform

## [02]-[FUNCTIONS]

Header functions are `static inline` and take the subject first among at most 3 parameters, configuration enters once through a closure, and one operator composes stages:

```metal
template <typename T, typename F>
static constexpr auto operator|(const T value, const F stage) -> decltype(stage(value)) {
    return stage(value);
}

static inline auto exposed(const float stops) {
    return [gain = exp2(stops)](const auto c) { return c * gain; };
}
```

- `c | exposed(stops)` calls data-first and `exposed(stops)` alone is a data-last stage of one body, and `(v | ... | stages)` composes a pack
- Hosts fill what parameters and texture sizes alone derive, `log2_base` in place of `base`, and init-captures run `exp2(stops)` once per built stage
- Generic lambdas take `float` and `float4` alike, and `template <typename T, int N>` deduces element type and width from `vec<T, N>`
- Kernels read sizes from `[[threads_per_grid]]`, `[[threads_per_simdgroup]]`, and `get_width()`, so no argument repeats a dispatch or texture size
- Quotients group uniform operands, `p * (2.0F / extent)`, so the divide reads uniforms alone, except where a `floor` or bit-exact host reads them
- `[[visible]]` functions are values a `visible_function_table<float3(float3)>` calls per thread, and hosts compose `[[stitchable]]` ones into graphs

## [03]-[BRANCHING]

Tags decode into coefficients of one formula, as each Porter-Duff operator is a source factor and a destination factor:

```metal
static inline auto composite(const float4 source, const float4 destination, const uint op) -> float4 {
    const uint2 code = (uint2(op) >> uint2(0U, 2U)) & 3U;
    const float2 share = float2(code >> 1U) * float2(destination.a, source.a);
    const float2 factor = select(share, 1.0F - share, bool2(code & 1U));
    return fma(source, factor.x, destination * factor.y);
}
```

- Factor codes 0 to 3 decode to 0, 1, α, and 1 − α, so 4 bits name every pair, `src_over` is `13U`, and `plus` is `5U`, with no `switch` or table
- Contiguous host tags shift their 4 bits out of one constant, `uint(codes >> (4U * op)) & 15U`, its rows `13UL << (4U * src_over)` joined by `|`
- `select(fallback, value, mask)` takes `bool` vectors, which `?:` refuses, and runs both arms with their reads in every lane, so both arms stay total
- Scalar `?:` skips a costly arm or a read in SIMD-groups failing its test, `any(mask) ? select(a, lit(), mask) : a`, its statements in closure `lit`
- Run-time picks nest `select` among vectors and index a lane among scalars, `select(a, b, bool4(i > 3U))[i & 3U]`, as matrices take a stack slot

Divergent lanes of a SIMD-group run both arms, so the time a tag becomes known picks its encoding:

| [INDEX] | [TAG_KNOWN]        | [ENCODING]                                                                     | [DISPATCH]                  |
| :-----: | :----------------- | :----------------------------------------------------------------------------- | :-------------------------- |
|  [01]   | Compile time       | Template argument picking an overload or a row                                 | One instantiation per case  |
|  [02]   | Pipeline creation  | `[[function_constant]]` value read by `select`                                 | Specialization deletes arms |
|  [03]   | Dispatch           | `flag ? f(a) : f(b)` over one closure `f`, `make_uniform(mode)` indexing a row | No divergence, one arm runs |
|  [04]   | Thread, same shape | Bits of one `uint` decoded into coefficients, a `constant` row                 | No branch                   |
|  [05]   | Thread, open set   | Tag indexing a `visible_function_table<Signature>`                             | Indirect call               |
|  [06]   | Thread, numeric    | `select`, `mix(a, b, step(edge, x))`, `clamp`, `fmedian3`                      | No branch                   |

## [04]-[ITERATION]

Grids map, SIMD-group collectives fold and scan, and any associative merge folds across lanes through one butterfly:

```metal
static inline auto merge(const float3 a, const float3 b) -> float3 {
    const float n = a.x + b.x;
    const float delta = b.y - a.y;
    const float share = b.x / max(n, 1.0F);
    return float3(n, fma(delta, share, a.y), fma(delta * delta * a.x, share, a.z + b.z));
}

template <typename T, typename F, ushort... Mask>
static inline auto butterfly(const T value, const F op, integer_sequence<ushort, Mask...>) -> T {
    return (value | ... | [op](const T acc) { return op(acc, simd_shuffle_xor(acc, Mask)); });
}
```

- `merge` combines `float3(count, mean, m2)` Welford states, and states stay vectors, as `simd_shuffle_xor` refuses a struct
- Samples enter as `float3(float(present), select(0.0F, x, present), 0.0F)`, so an absent one is `float3(0.0F)`, the identity of `merge`
- `butterfly(m, merge, integer_sequence<ushort, 16, 8, 4, 2, 1>{})` unrolls through `operator|` at compile time and leaves the result in every lane
- `simd_sum`, `simd_max`, and `simd_prefix_inclusive_sum` hold built-in monoids, and `butterfly` holds every other
- Run-time trip counts, barriers included, tail-call under one `?:` through `const auto& self`, the other arm a scalar, vector, or call
- Steps pass what they derive beside the state, a best candidate with its distance, and end a record or matrix in `done(state)` or `then(a, b)`
- AIR from `metal -S -emit-llvm` shows stack slots as `alloca` and uninlined closures, functions, and recursion as calls outside `air.` and `llvm.`
- Lambdas still left as calls take `__attribute__((always_inline))`, functions `[[gnu::always_inline]]`, and large stages derived values as arguments
- Tail calls over a 2D window step `at` with `select(at + int2(1, 0), int2(first.x, at.y + 1), bool2(at.x == last.x))`, so nested loops become one
- Sums over a run-time window subtract the prefix-sum entries at its ends, so reads stay constant and rounding grows with the running total
- 3×3 stencils fold over `integer_sequence<int, D...>`, tap `D` reading `image.read(edge, p, int2(D % 3 - 1, D / 3 - 1))`
- Binomial weights derive from tap distance `r` on each axis, `2 - r` over 3 taps and `6 - r * (r + 3) / 2` over 5, where a table would be typed
- Windows take `simd_shuffle_and_fill_down(value, next, delta, modulo)` and `const auto [left, right] = image.block_read<2, 1>(edge, p)`
- `matmul2d` takes lvalue `tensor.slice` tiles into a `cooperative_tensor`, and `matmul2d_cooperative_tensor_layout::linear` gives a thread whole rows
- `reduce_rows(product, peaks, reduction_operation::max, reduction_operation_identity<float>::max_identity)` overrides an identity defaulting to 0

## [05]-[FAILURE]

Metal has no exceptions or optional type, so a float holds absence as NaN and an integer as a fold identity:

```metal
static inline auto hit(const float3 origin, const float3 direction, const float4 sphere) -> float {
    const float3 offset = origin - sphere.xyz;
    const float b = dot(offset, direction);
    const float t = -b - sqrt(fma(b, b, fma(sphere.w, sphere.w, -length_squared(offset))));
    return select(NAN, t, t > 0.0F);
}
```

- `sqrt` of a negative discriminant returns NaN, and comparisons with NaN are false, so `t > 0.0F` rejects misses and hits behind the origin
- Libraries compile with `-fmetal-math-mode=safe` and `-ffp-contract=off`, so NaN survives and each `a * b + c` states `fma(a, b, c)`
- `#pragma METAL fp math_mode(fast)` covers the scope it opens and lambdas inside it alone, so a helper taken out of that scope repeats the pragma
- `fmin` and `fmax` return whichever operand is not NaN, so `fmin(hit(o, d, a), hit(o, d, b))` keeps the nearest hit and stays NaN where both miss
- `clamp` and `select(INFINITY, x, x > t)` drop NaN, so clamps follow `isfinite(t)` and folds of arguments `x` end in `select(r, NAN, any(isnan(x)))`
- `~0U` is an absent index under `simd_min(select(~0U, lane, found))` and 0 an absent count under `simd_sum`, so absent values fold away
- Independent checks OR their fault bits, `(0U | ... | checks)` within a thread and `simd_or` across lanes, so every fault reports at once
- `assert` expands to `((void) 0)` in every build, so `static_assert` holds each invariant a constant expression decides

## [06]-[EFFECTS]

Kernel bodies are the imperative shell: each reads, calls pure functions, runs collectives, and writes once:

```metal
[[kernel]] void partition(const device float4* items [[buffer(0)]],
                          device float4* parted [[buffer(1)]],
                          uint index [[thread_position_in_grid]],
                          uint lane [[thread_index_in_simdgroup]]) {
    const float4 item = items[index];
    const bool live = all(isfinite(item)) && item.w > 0.0F;
    const uint rank = simd_prefix_exclusive_sum(uint(live));
    parted[index - lane + select(simd_sum(uint(live)) + lane - rank, rank, live)] = item;
}
```

- From `index - lane`, a 1D grid's SIMD-group start, live items take slot `rank` and dropped ones the live count plus `lane - rank`, all distinct
- Stores and atomics some lanes skip take one `if`, as Metal has no masked store, `select` runs both arms, and adding 0 still contends for its word
- Threadgroup stages run through one closure `pass(count, effect)`, which strides `effect` by `threads_per_threadgroup` and ends in its barrier
- Dispatch-uniform values only shader code derives run once per threadgroup in `made` of `shared(slot, index, made)`, after texture reads
- Dense appends add a SIMD-group's live count once from its `simd_is_first()` lane and share the old count through `simd_broadcast_first`
- Collectives run before any conditional, as one inside a branch reduces active lanes alone
- `atomic_thread_fence(flags, memory_order_release, thread_scope_device)` and `threadgroup_barrier(flags)` order no more memory than a consumer reads

## [07]-[DENSITY]

Variants collapse along the axis they vary: element types into one template, flags into function constants, lanes and single-read taps into pack expansions, and multi-read taps into a tail call over a constant count:

```metal
constant bool accumulating [[function_constant(0)]];

template <typename T>
[[kernel]] void axpy(const device T* x [[buffer(0)]], device T* y [[buffer(1)]], constant T& a [[buffer(2)]], uint i [[thread_position_in_grid]]) {
    y[i] = fma(a, x[i], select(T(0), y[i], accumulating));
}

template [[host_name("axpy_half")]] [[kernel]] void axpy<half>(const device half*, device half*, constant half&, uint);
```

- `accumulating` folds at pipeline creation, so its false variant never loads `y[i]`, and one body serves scaling and accumulation
- Arguments marked `[[texture(1), function_constant(graded)]]` exist in variants with `graded` true alone, so a flag deletes its binding with its arm
- Template kernels exist only through explicit instantiation, and a second one without `[[host_name]]` collides with the first's name
- Lambdas expand values as `[&](const auto... lane) { (f(lane), ...); }(0U, 1U, 2U, 3U)`, as `[]<uint... K>` is a C++20 extension `-Werror` refuses
- Lanes expand `T(f(v[I])...)` over `make_index_sequence<vec_elements_v<T>>`, and `T(v[(I + K) % N]...)` rotates them
- Metal 4.1 evaluates matrix products, `transpose`, `determinant`, and `plus<T>` as constants, so `constexpr constant` matrices derive from others

## [08]-[SMELLS]

Each smell takes the rebuild beside it:

| [INDEX] | [SMELL]                                                         | [REBUILD]                                                           |
| :-----: | :-------------------------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | `enum class Kind`, a union, and a `switch` per formula          | One record whose fields span the cases, as `Shape` spans four       |
|  [02]   | Struct carrying `operator+`, sum and counter mutated in loops   | Free `merge(float3, float3)` passed to `butterfly`                  |
|  [03]   | Result struct `{float mean; float spread;}`                     | `float2` named by `const auto [mean, spread]`                       |
|  [04]   | `return -1.0F` for no hit, `Maybe<T>{value, present}` per float | NaN under safe math, `fmin` folds, `isfinite` at the boundary       |
|  [05]   | `switch (op)` over blend modes, `rank == 1 ? x : y` by rank     | Bits decoded into one formula's coefficients, `template <int Rank>` |
|  [06]   | `float m; if (c) m = a; else m = b;`, an `if` mutating `.rgb`   | `const float m = select(b, a, c);`, `float4(mix(c.rgb, r, w), c.a)` |
|  [07]   | `output.write(fallback, position); return;` before costly work  | One `write` of `valid ? texel() : fallback`, statements in `texel`  |
|  [08]   | `if (index >= count) return;` beside a `count` argument         | `dispatchThreads` of `count` threads, which launches none past it   |
|  [09]   | `for` loop to a run-time exit, `[&]` closure built in each step | Tail call with a step budget, closures built before it              |
|  [10]   | Mutable `t1`, `t2`, and `winding += 1` or `-= 1` by case        | Sum of `select(-1, 1, upward)` over both roots                      |
|  [11]   | Kernel copied per element type or per flag                      | One template with `[[host_name]]` lines, function constants         |
