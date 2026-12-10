# [METAL]

Metal Shading Language device functions and kernels written as typed expressions over values.

## [01]-[SHAPES]

One record whose fields span every case replaces a tag, a union, and the `switch` reading them:

```metal
struct Shape {
    float2 half_extent;
    float radius;
};

inline auto signed_distance(const Shape shape, const float2 p) -> float {
    const float2 q = abs(p) - shape.half_extent;
    return length(max(q, 0.0F)) + min(max(q.x, q.y), 0.0F) - shape.radius;
}
```

- `Shape{float2(0.0F), r}` is a disk, `{e, 0.0F}` a box, `{float2(l, 0.0F), r}` a stadium, and `{e, r}` a rounded box, and every lane runs one formula
- Records earn a declaration by holding an invariant, fixing a layout the host shares, or naming fields one formula reads, and vectors hold the rest
- Cases sharing no formula keep a `uint` tag beside their fields, as Metal refuses derived classes and virtual functions
- Member functions take `this` in `thread` memory, so `signed_distance` takes its record by value and reads `constant` and `device` records alike
- Units are one template over a tag, `Quantity<struct Meters>`, so mixing units fails to compile with no struct per unit
- Metal 4 takes a record as a template argument, so `template <Config C>` bakes one configuration into one instantiation
- Metal 4 pointers without an address space are generic, so one definition serves `thread`, `threadgroup`, and `device` memory
- `uniform<T>` accepts a constant or another `uniform`, while `make_uniform(x)` wraps any value unchecked and each read assumes it uniform
- `vec_elements<T>::value` and `remove_addrspace_t<decltype(p)>` derive widths and pointee types from a declaration

## [02]-[FUNCTIONS]

Signatures take the subject first, configuration enters once through a closure, and one operator composes stages:

```metal
template <typename T, typename F>
constexpr auto operator|(const T value, const F stage) -> decltype(stage(value)) {
    return stage(value);
}

inline auto exposed(const float stops) {
    return [gain = exp2(stops)](const auto c) { return c * gain; };
}
```

- `c | exposed(stops)` is the data-first call and `exposed(stops)` the data-last stage, so one body serves both and no overload exists
- `[=](const auto v) { return (v | ... | stages); }` composes a pack of stages into one stage
- Init-captures run `exp2(stops)` once where the stage is built, never per element the stage maps
- Generic lambdas take `float` and `float4` alike, and `template <typename T, int N>` deduces element type and width from `vec<T, N>`
- Parameters stop at 3, subject first and configuration in one `constant` record, and results return as one record for `const auto [mean, spread]`
- `[[visible]]` functions are values a `visible_function_table<float3(float3)>` calls per thread, and hosts compose `[[stitchable]]` ones into graphs

## [03]-[BRANCHING]

Divergent lanes of a SIMD-group run both arms, so the time a tag becomes known picks its encoding:

| [INDEX] | [TAG_KNOWN]          | [ENCODING]                                                   | [DISPATCH]                  |
| :-----: | :------------------- | :----------------------------------------------------------- | :-------------------------- |
|  [01]   | Compile time         | Template parameter, `if constexpr`                           | One instantiation per case  |
|  [02]   | Pipeline creation    | `[[function_constant]]` value read by `select`               | Specialization deletes arms |
|  [03]   | Dispatch, SIMD-group | `make_uniform(scene.mode)`, `simd_any(p)`                    | Uniform branch              |
|  [04]   | Thread, same shape   | `constexpr constant` array row, `extract_bits` of one `uint` | One load                    |
|  [05]   | Thread, open set     | Tag indexing a `visible_function_table<Signature>`           | Indirect call               |
|  [06]   | Thread, numeric      | `select`, `mix(a, b, step(edge, x))`, `clamp`, `fmedian3`    | No branch                   |

- `select(fallback, value, mask)` takes scalars and `bool` vectors and evaluates both arms, so arms stay total, and vector `?:` refuses a `bool4` mask
- `select` over a function constant folds when the pipeline is built, so the untaken arm and its loads cost nothing

## [04]-[ITERATION]

Grids map, SIMD-group collectives fold and scan, and any associative merge folds across lanes through one butterfly:

```metal
inline auto merge(const float3 a, const float3 b) -> float3 {
    const float n = a.x + b.x;
    const float delta = b.y - a.y;
    const float share = b.x / max(n, 1.0F);
    return float3(n, a.y + delta * share, a.z + b.z + delta * delta * a.x * share);
}

template <typename T, typename F, ushort... Mask>
inline auto butterfly(const T value, const F op, integer_sequence<ushort, Mask...>) -> T {
    return (value | ... | [op](const T acc) { return op(acc, simd_shuffle_xor(acc, Mask)); });
}
```

- `merge` combines `float3(count, mean, m2)` Welford states, and states stay vectors, as `simd_shuffle_xor` refuses a struct
- Samples enter as `float3(float(present), select(0.0F, x, present), 0.0F)`, so an absent one is `float3(0.0F)`, the identity of `merge`
- `butterfly(m, merge, integer_sequence<ushort, 16, 8, 4, 2, 1>{})` unrolls through `operator|` at compile time and leaves the result in every lane
- `simd_sum`, `simd_max`, and `simd_prefix_inclusive_sum` hold the built-in monoids, and `butterfly` holds the rest
- Run-time trip counts keep one `for` of `state = step(state)` under a finite bound, as forward progress lets the compiler assume a pure loop exits
- 3×3 stencils fold over `integer_sequence<int, D...>`, tap `D` reading `image.read(edge, p, int2(D % 3 - 1, D / 3 - 1))`
- Binomial weights derive from the tap as `(2 - abs(D % 3 - 1)) * (2 - abs(D / 3 - 1))`, where a table would be typed
- Windows take `simd_shuffle_and_fill_down(value, next, delta, modulo)` and `const auto [left, right] = image.block_read<2, 1>(edge, p)`
- `matmul2d` takes lvalue `tensor.slice` tiles into a `cooperative_tensor`, and `matmul2d_cooperative_tensor_layout::linear` gives a thread whole rows
- `reduce_rows(product, peaks, reduction_operation::max, reduction_operation_identity<float>::max_identity)` passes the identity, as it defaults to 0

## [05]-[FAILURE]

Metal has no exceptions or optional type, so a float holds absence as NaN, and an integer as the identity of the fold reading it:

```metal
inline auto hit(const float3 origin, const float3 direction, const float4 sphere) -> float {
#pragma METAL fp math_mode(safe)
    const float3 offset = origin - sphere.xyz;
    const float b = dot(offset, direction);
    const float t = -b - sqrt(b * b - length_squared(offset) + sphere.w * sphere.w);
    return select(NAN, t, t > 0.0F);
}
```

- `sqrt` of a negative discriminant returns NaN, and comparisons with NaN are false, so `t > 0.0F` rejects misses and hits behind the origin
- Fast math folds `t * 0.0F + 1.0F` to `1.0F` and loses the NaN, so each function holding absence opens with `#pragma METAL fp math_mode(safe)`
- `fmin` and `fmax` return the operand that is not NaN, so `fmin(hit(o, d, a), hit(o, d, b))` keeps the nearest hit and stays NaN where both miss
- `clamp` and `saturate` return their lower bound for NaN, so they run after the boundary reads `isfinite(t)`
- `~0U` is an absent index under `simd_min(select(~0U, lane, found))` and 0 an absent count under `simd_sum`, so absent values fold away
- Independent checks OR their fault bits, `(0U | ... | checks)` within a thread and `simd_or` across lanes, so every fault reports at once
- `sparse_read` returns a `sparse_color` with `resident()` false for an unmapped texel, and `assert` expands to `((void) 0)` in every build

## [06]-[EFFECTS]

Kernel bodies are the imperative shell: each reads, calls pure functions, runs collectives before any branch, and writes once:

```metal
[[kernel]] void keep(const device float4* items [[buffer(0)]],
                     device float4* kept [[buffer(1)]],
                     device atomic_uint* count [[buffer(2)]],
                     uint index [[thread_position_in_grid]]) {
    const float4 item = items[index];
    const bool live = all(isfinite(item)) && item.w > 0.0F;
    const uint rank = simd_prefix_exclusive_sum(uint(live));
    const uint total = simd_sum(uint(live));
    const uint base = simd_broadcast_first(simd_is_first() ? atomic_fetch_add_explicit(count, total, memory_order_relaxed) : 0U);
    if (live) {
        kept[base + rank] = item;
    }
}
```

- One atomic per SIMD-group replaces one per thread, and collectives run before any conditional, as one inside a branch reduces active lanes alone
- Effects some lanes skip keep a conditional, as `select` runs both arms: the leader's atomic sits in a `?:` arm, a dropped item's store in one `if`
- Resources enter as one `constant Scene&` record, and an argument marked `[[texture(1), function_constant(graded)]]` exists in one variant alone
- `atomic_thread_fence(flags, memory_order_release, thread_scope_device)` and `threadgroup_barrier(flags)` order no more memory than a consumer reads

## [07]-[DENSITY]

Variants collapse along the axis they vary: element types into one template, flags into function constants, lanes and taps into pack expansions:

```metal
constant bool accumulating [[function_constant(0)]];

template <typename T>
[[kernel]] void axpy(const device T* x [[buffer(0)]], device T* y [[buffer(1)]], constant T& a [[buffer(2)]], uint i [[thread_position_in_grid]]) {
    y[i] = fma(a, x[i], select(T(0), y[i], accumulating));
}

template [[host_name("axpy_half")]] [[kernel]] void axpy<half>(const device half*, device half*, constant half&, uint);
```

- `accumulating` folds when the pipeline is built, so the variant with it false never loads `y[i]`, and one body serves scaling and accumulation
- Template kernels exist only through explicit instantiation, and `[[host_name]]` names each for `newFunctionWithName:`, one line per element type
- Lanes expand `T(f(v[I])...)` over `make_index_sequence<vec_elements<T>::value>`, and `T(v[(I + K) % N]...)` rotates them
- Formulas over an index replace typed tables, and a `constexpr constant` table indexed by tag replaces a chain of comparisons where no formula exists

## [08]-[SMELLS]

Each smell takes the rebuild beside it:

| [INDEX] | [SMELL]                                                         | [REBUILD]                                                           |
| :-----: | :-------------------------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | `enum class Kind`, a union, and a `switch` per formula          | One record whose fields span the cases, as `Shape` spans four       |
|  [02]   | Struct wrapping one vector to carry `operator+`                 | Free `merge(float3, float3)` passed to `butterfly`                  |
|  [03]   | `return -1.0F` for no hit, `Maybe<T>{value, present}` per float | NaN under safe math, `fmin` folds, `isfinite` at the boundary       |
|  [04]   | `params.logarithmic != 0 ? a : b` tested per thread             | `constant bool logarithmic [[function_constant(0)]]` in `select`    |
|  [05]   | `rank == 1 ? x : rank == 2 ? y : z` over a run-time rank        | `template <int Rank>`, or a `constexpr constant` array row          |
|  [06]   | `float m; if (c) m = a; else m = b;`, an `if` mutating `.rgb`   | `const float m = select(b, a, c);`, `float4(mix(c.rgb, r, w), c.a)` |
|  [07]   | `output.write(fallback, position); return;` repeated            | One `write` of `select(fallback, value, valid)`                     |
|  [08]   | Sum, correction, and counter mutated in nested loops            | Welford `merge` through `butterfly`                                 |
|  [09]   | Mutable `t1`, `t2`, and `winding += 1` or `-= 1` by case        | Sum of `select(-1, 1, upward)` over both roots                      |
|  [10]   | Atomic per thread appending to a shared buffer                  | `simd_prefix_exclusive_sum` rank, one atomic per SIMD-group         |
|  [11]   | Kernel copied per element type or per flag                      | One template with `[[host_name]]` lines, function constants         |
|  [12]   | Typed weight tables, nine hand-written taps                     | Weights derived from the tap index, one pack fold                   |
|  [13]   | Parallel texture parameters on every kernel                     | One `constant Scene&` record                                        |
