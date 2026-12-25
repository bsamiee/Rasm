# [SHADING]

Language facts behind a correct and fast kernel: composition, exact slopes, numeric modes, stencils, and exchange between threadgroups.

## [01]-[FAMILIES]

| [INDEX] | [CAPABILITY]                                                              | [FAMILY]             |
| :-----: | :------------------------------------------------------------------------ | :------------------- |
|  [01]   | SIMD-group permute (`simd_broadcast`, `simd_shuffle`, `simd_is_first`)    | `MTLGPUFamilyApple6` |
|  [02]   | SIMD-group reduction (`simd_sum`, `simd_prefix_*`)                        | `MTLGPUFamilyApple7` |
|  [03]   | SIMD-group matrix (`simdgroup_float8x8`, `simdgroup_multiply_accumulate`) | `MTLGPUFamilyApple7` |
|  [04]   | `MTL4CommandQueue` and its encoders                                       | `MTLGPUFamilyMetal4` |

- Lanes of a partial SIMD-group still read a full `threads_per_simdgroup`, and `simd_sum(1U)` counts the threads that run
- Allocate dynamic scratch with `setThreadgroupMemoryLength:atIndex:` in multiples of 16 bytes
- Read a render attachment at the current fragment as an argument with `[[color(N)]]`, on GPUs with framebuffer fetch

## [02]-[COMPOSITION]

Give a C record its operation as a call operator under `__METAL_VERSION__`. Its layout stays the one hosts bind, and a recipe is a struct of such records folded in order:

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

- `Formed<Finish, &Finish::polish, &Finish::dust>` runs both stages of a recipe `Finish`
- Pass the finished state forward. A callback for earlier stages repeats them at every tap, so 3 taps in 3 stages cost 27 evaluations
- Copy a callable record from a `constant` buffer to a local before calling it, as its unqualified call operator rejects `constant`
- Unqualified references cover `thread`, `threadgroup`, and `device`. Uniforms need `constant T&` or a deduced `const T&`

MSL extends C++17, and these forms fail to compile with warnings as errors:

| [INDEX] | [REFUSED]                                       | [REPLACEMENT]                                   |
| :-----: | :---------------------------------------------- | :---------------------------------------------- |
|  [01]   | Base class, virtual function                    | Member holding the shared part, callable record |
|  [02]   | `concept`, `requires`                           | Case overloads, `enable_if_t`                   |
|  [03]   | `consteval`, defaulted `operator==`             | `constexpr`, named comparison                   |
|  [04]   | `pack...[I]`, template head on a lambda         | `integer_sequence` through a function template  |
|  [05]   | Lambda at program scope or as template argument | Function or callable struct                     |
|  [06]   | `static` variable in a function                 | `constexpr constant` at program scope           |

Vector and matrix operators evaluate at compile time. Tables needing `sqrt`, `min`, `dot`, or another `metal::` function come from the host or a preparatory kernel.

## [03]-[EXACT_SLOPES]

Write a field once over a dual number, a value with its slope. One evaluation then gives the height, the normal, the filter width, and the variance a pixel cannot resolve, in place of three or more taps that disagree with the height:

```metal
template <int N>
struct Dual {
    float value;
    vec<float, N> slope;

    auto mapped(const float level, const float rate) const -> Dual { return {level, rate * slope}; }
    friend auto operator+(const Dual a, const Dual b) -> Dual { return {a.value + b.value, a.slope + b.slope}; }
    friend auto operator*(const Dual a, const Dual b) -> Dual { return {a.value * b.value, a.slope * b.value + b.slope * a.value}; }
    friend auto sin(const Dual a) -> Dual { return a.mapped(metal::sin(a.value), metal::cos(a.value)); }
};
```

- Seed each coordinate with its change per pixel, so the slope of a distance is its filter width
- Overload `sqrt`, `exp`, and `length` through `mapped`, and guard their rate at zero, where one NaN spreads through every later stage
- Fade an octave as its wavelength nears the pixel, and add the squared slope it loses to the roughness of the surface

## [04]-[NUMERICS]

Math mode flags (`-fmetal-math-mode`, `MTLCompileOptions.mathMode`) permit these transformations:

| [INDEX] | [PROPERTY]                         | [FAST]                    | [RELAXED]                 | [SAFE]                     |
| :-----: | :--------------------------------- | :------------------------ | :------------------------ | :------------------------- |
|  [01]   | NaN or infinity inputs and outputs | Undefined                 | Preserved                 | Preserved                  |
|  [02]   | Reassociation of compensated sums  | Allowed                   | Allowed                   | Forbidden                  |
|  [03]   | Contraction of `a * b + c`         | Allowed across statements | Allowed across statements | Allowed within expressions |

- `-fmetal-math-fp32-functions=precise` (`MTLMathFloatingPointFunctionsPrecise`) selects precise FP32 `metal::` functions independently of math mode
- `#pragma METAL fp math_mode(<mode>)` changes arithmetic in its scope. Called functions retain their settings
- Set FP32 defaults with `MTL_MATH_FP32_FUNCTIONS` in Xcode. Explicit `fast::` and `precise::` calls retain their own precision
- `-fmetal-rtz-fp-conversion` rounds narrowing floating-point conversions toward zero. Arithmetic keeps its rounding behavior
- Use `#pragma METAL fp contract(off)` when separate rounding is required within an expression
- Choose `metal::fast::` per call when its input domain, special values, and error meet the numerical contract
- Use `precise::atan2` near zero, `sinpi`/`cospi`/`tanpi` for half turns, and `copysign(powr(abs(x), 1.0F / 3.0F), x)` where `metal::cbrt` is absent

Protect error-free transformations from reassociation at the start of the function body. This sum returns the rounded value beside its rounding error:

```metal
static inline auto two_sum(const float a, const float b) -> float2 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float sum = a + b;
    const float delta = sum - a;
    return float2(sum, (a - (sum - delta)) + (b - delta));
}
```

- Recover a product's rounding error with `fma(a, b, -product)` after `product = a * b` rounds to the working precision

## [05]-[STENCILS]

Metal 4.1 sampler reads and texture atomics limit each offset component to `-8...7`. Add wider displacements to the signed coordinate before calling `read`, as in `image.read(edge, first + int2(tap))`. For a small stencil, fold over static tap offsets and let the sampler extend the edge. Dispatch one thread per destination texel across a destination that has the source dimensions and separate storage.

```metal
template <int... Tap>
static inline auto binomial(const texture2d<half, access::read> image, const int2 p, integer_sequence<int, Tap...>) -> half4 {
    constexpr sampler edge(coord::pixel, address::clamp_to_edge);
    const auto weighted = [&](const int tap) {
        const int2 offset(tap % 3 - 1, tap / 3 - 1);
        const int2 weight = 2 - abs(offset);
        return float4(image.read(edge, p, offset)) * float(weight.x * weight.y);
    };
    return half4((... + weighted(Tap)) * (1.0F / 16.0F));
}

[[kernel]] void
blur(texture2d<half, access::read> source [[texture(0)]], texture2d<half, access::write> target [[texture(1)]], uint2 p [[thread_position_in_grid]]) {
    target.write(binomial(source, int2(p), make_integer_sequence<int, 9>{}), p);
}
```

- Address tiles and cells in Morton order with `interleave`, which places neighbors in the same cache line
- Pack a unit normal and its tangent sign with `pack_float_to_snorm10a2`

## [06]-[EXCHANGE]

Threads of different threadgroups exchange memory through `coherent(device)` and a release-acquire pair naming its `mem_flags`:

```metal
[[kernel]] void exchange(coherent(device) device atomic_uint* ready [[buffer(0)]],
                         coherent(device) device uint* slots [[buffer(1)]],
                         device uint* observed [[buffer(2)]],
                         constant uint& round [[buffer(3)]],
                         uint index [[thread_position_in_grid]],
                         uint count [[threads_per_grid]]) {
    const uint peer = count - 1U - index;
    slots[index] = index;
    atomic_store_explicit(&ready[index], round, memory_order_release, mem_flags::mem_device);
    observed[index] = atomic_load_explicit(&ready[peer], memory_order_acquire, mem_flags::mem_device) == round ? slots[peer] : ~0U;
}
```

- Dispatch an exact 1D grid, initialize flags to a value distinct from `round`, and finish prior readers and writers before reusing storage
- Return `~0U` if an acquire load sees an unpublished flag
- Use `?:` to read `slots[peer]` only after observing publication. `select` evaluates its arguments eagerly
- Use `coherent(device)` for buffers and `memory_coherence_device` for textures when synchronizing access across threadgroups
- Release and acquire operations fail to compile without `mem_flags`
- `access::read_write` textures take `image.fence()` between one thread's write and its next read of the same texel
