# [METAL]

Metal Shading Language device functions and kernels written as typed expressions over values.

## [01]-[SHAPES]

Metal refuses virtual functions and derived classes, so a sum is a tag beside a union, read by one `match`:

```metal
struct Shape {
    enum class Kind : uint {
        disk,
        box,
    } kind;

    union {
        float radius;
        float2 extent;
    };

    template <typename OnDisk, typename OnBox>
    constexpr auto match(const OnDisk on_disk, const OnBox on_box) const {
        switch (kind) {
        case Kind::disk:
            return on_disk(radius);
        case Kind::box:
            return on_box(extent);
        }
    }
};
```

- `match` takes one closure per case in tag order, and `-Wswitch` under `-Werror` fails every `Kind` a `switch` leaves out
- Newtypes are `Quantity<struct MetersTag>` over a one-member template, and refinements hide a private constructor behind `Unit::of(v)`
- `uniform<T>` refines a value to one per dispatch through `make_uniform(x)`, and assigning a nonuniform value to it fails to compile
- `vec_elements<T>::value` and `remove_addrspace_t<decltype(p)>` derive from types, and `template <Config C>` bakes a record into one instantiation
- Pointers and members without an address space are generic, so one definition serves `thread`, `threadgroup`, and `device` memory

## [02]-[FUNCTIONS]

Signatures take the subject first, configuration enters once through a closure, and a pack fold composes stages:

```metal
template <typename T, typename F>
constexpr auto operator|(const T value, const F stage) -> decltype(stage(value)) {
    return stage(value);
}

template <typename... F>
constexpr auto pipe(const F... stages) {
    return [=](const auto value) { return (value | ... | stages); };
}

inline auto exposed(const float stops) {
    return [gain = exp2(stops)](const auto c) { return c * gain; };
}

inline auto exposed(const float3 c, const float stops) -> float3 { return c | exposed(stops); }
```

- `exposed(stops)` is data-last and `exposed(c, stops)` data-first over one body, and its init-capture runs `exp2(stops)` once per stage
- Generic lambdas and `template <typename T>` formulas take `float` and `float4` alike, as builtins apply per lane, so no width needs an overload
- Parameters arrive as one `constant` record, and results leave as one record bound by `const auto [mean, spread] = moments(v);`
- `[[visible]]` functions are values a `visible_function_table<float3(float3)>` calls per thread, and `[[stitchable]]` ones compose on the host

## [03]-[BRANCHING]

Divergent lanes of a SIMD-group run both arms, so the time a tag becomes known picks its encoding:

| [INDEX] | [TAG_KNOWN]          | [ENCODING]                                                    | [DISPATCH]                  |
| :-----: | :------------------- | :------------------------------------------------------------ | :-------------------------- |
|  [01]   | Compile time         | Template parameter, `if constexpr`                            | One instantiation per case  |
|  [02]   | Pipeline creation    | `[[function_constant]]` value, `is_function_constant_defined` | Specialization deletes arms |
|  [03]   | Dispatch, SIMD-group | `uniform<uint>` from a `constant` record, `simd_any(p)`       | Uniform branch              |
|  [04]   | Thread, same shape   | `constexpr constant` array row, `extract_bits` of one `uint`  | One load                    |
|  [05]   | Thread, open set     | Index into `visible_function_table<Signature>`                | Indirect call               |
|  [06]   | Thread, numeric      | `select`, `mix(a, b, step(edge, x))`, `clamp`, `fmedian3`     | No branch                   |

- `select(fallback, value, mask)` takes a `bool` vector, while vector `c ? a : b` refuses `bool4` against `float4`
- Scalar `c ? a : b` over cheap total arms, `switch` over an `enum class` with no `default`, and a lone `if` guarding one write stay final

## [04]-[ITERATION]

Grids map, SIMD-group collectives fold and scan, and any associative record folds through one butterfly:

```metal
struct Welford {
    float3 state;

    constexpr auto operator+(const Welford o) const -> Welford {
        const float n = state.x + o.state.x;
        const float delta = o.state.y - state.y;
        const float share = o.state.x / max(n, 1.0F);
        return {float3(n, state.y + delta * share, state.z + o.state.z + delta * delta * state.x * share)};
    }
};

template <typename M, ushort... Mask>
inline auto butterfly(M acc, integer_sequence<ushort, Mask...>) -> M {
    ((acc = acc + M{simd_shuffle_xor(acc.state, Mask)}), ...);
    return acc;
}
```

- `Welford{float3(float(present), select(0.0F, x, present), 0.0F)}` is the identity of `+` for an absent sample, so folds hold no branch
- `butterfly(m, integer_sequence<ushort, 16, 8, 4, 2, 1>{})` unrolls at compile time and leaves the fold in every lane
- `until(limit, state, step, done)` holds the one per-thread loop: `limit` keeps it finite, `done` exits early, and `step` threads state
- Stencils fold `(image.read(edge, p, int2(D % 3 - 1, D / 3 - 1)) + ...)` over `integer_sequence<int, D...>`, edge-clamped by the sampler
- Windows take `simd_shuffle_and_fill_down(value, next, delta, modulo)` and `const auto [left, right] = image.block_read<2, 1>(edge, p)`
- `matmul2d` takes lvalue `tensor.slice` tiles into a `cooperative_tensor`, and `reduce_rows(product, peaks, reduction_operation::max, id)` folds it

## [05]-[FAILURE]

Metal has no exceptions, so absence short-circuits through one record and independent faults accumulate through another:

```metal
template <typename T>
struct Maybe {
    T value;
    bool present;

    template <typename F>
    constexpr auto and_then(const F f) const -> decltype(f(value)) {
        const auto next = f(value);
        return {next.value, present && next.present};
    }

    constexpr auto value_or(const T fallback) const -> T { return select(fallback, value, present); }
};
```

- `and_then` runs every step whether a value is present or not, so steps stay total, `map(f)` is `{f(value), present}`, and no lane branches
- `zip_with` over `Checked<T>{value, faults}` returns `{f(checks.value...), (0U | ... | checks.faults)}`, and `simd_or` merges lane faults
- `sparse_color::resident()` marks absent texels, and `assert` expands to `((void) 0)`, leaving defects to Shader Validation

## [06]-[EFFECTS]

Kernel bodies are the imperative shell: each reads, calls pure functions, runs collectives before any branch, and writes once:

```metal
[[kernel]] void keep(const device float4* items [[buffer(0)]], device float4* kept [[buffer(1)]], device atomic_uint* count [[buffer(2)]], uint index [[thread_position_in_grid]]) {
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

- One atomic per SIMD-group replaces one per thread, and `total` runs before the ternary, as a collective in a branch sees active lanes alone
- Resources enter as one `constant Scene&` of textures and pointers, and `function_constant(graded)` on a binding keeps it to one variant
- `atomic_thread_fence(flags, memory_order_release, thread_scope_device)` and `threadgroup_barrier(flags, order, scope)` order no more than needed

## [07]-[DENSITY]

N near-identical declarations collapse into one template, one pack expansion, and one list instantiating it:

```metal
template <typename F, size_t... I>
constexpr auto spread(const F f, index_sequence<I...>) {
    return f(I...);
}

template <typename T, typename F>
constexpr auto spread(const F f) {
    return spread(f, make_index_sequence<vec_elements<T>::value>{});
}

template <typename T>
[[kernel]] void tally(const device T* seeds [[buffer(0)]], device atomic_uint* slots [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    spread<T>([&](const auto... i) { (atomic_fetch_add_explicit(&slots[i], seeds[index][i] & 1U, memory_order_relaxed), ...); });
}

#define TALLY(T) template [[host_name("tally_" #T)]] [[kernel]] void tally<T>(const device T*, device atomic_uint*, uint);
TALLY(uint3)
TALLY(uint4)
```

- `spread<T>([&](const auto... i) { return T(f(v[i])...); })` maps lanes of every width, and `T(v[(i + K) % sizeof...(i)]...)` rotates them
- Template kernels compile only through explicit instantiation under `[[host_name]]`, so one macro line per type names each pipeline

## [08]-[SMELLS]

Each smell takes the rebuild beside it:

| [INDEX] | [SMELL]                                                       | [REBUILD]                                                      |
| :-----: | :------------------------------------------------------------ | :------------------------------------------------------------- |
|  [01]   | `params.logarithmic != 0 ? a : b` tested per thread           | `constant bool logarithmic [[function_constant(0)]]`           |
|  [02]   | `rank == 1 ? x : rank == 2 ? y : z` over a run-time rank      | `template <int Rank>`, or a `constexpr constant` array row     |
|  [03]   | `return -1.0F` for no cell, `{value, has_value}` read by hand | `Maybe<T>` with `and_then` and `value_or`                      |
|  [04]   | `output.write(fallback, position); return;` repeated          | One `write` of `select(fallback, value, valid)`                |
|  [05]   | Sum, correction, and counter mutated in nested loops          | Monoid record through `butterfly`, or `until` over a record    |
|  [06]   | `float m; if (c) m = a; else m = b;`, `if` mutating `.rgb`    | `const float m = c ? a : b;`, `float4(mix(c.rgb, r, w), c.a)`  |
|  [07]   | Mutable `t1`, `t2`, and `winding += 1` or `-= 1` by case      | Sum of `select(-1, 1, upward)` over both roots                 |
|  [08]   | `pcg3d` and `pcg4d` bodies, `float4(f(v.x), ..., f(v.w))`     | One template over `vec<T, N>` with `spread` maps and rotations |
|  [09]   | Parallel texture parameters, atomics in `for (lane < 4)`      | One `constant Scene&` record, comma fold over `spread<T>`      |
