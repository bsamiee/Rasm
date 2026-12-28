# [SHADING]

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

Give a C record its operation as a call operator under `__METAL_VERSION__` to preserve the layout hosts bind.

- Repeated taps through nested callbacks multiply evaluations. Reuse results at matching positions and footprints
- Use scalar `?:` when only one expression may run. `metal::select` evaluates both operands and `metal::mix` blends by a fractional weight
- Compute fragment derivatives and implicit-LOD samples in uniform control flow. For a divergent sample carry explicit gradients into the branch
- An opaque foreground can skip an independent background sample. Keep collective operations outside a per-lane early exit
- Reserve `if constexpr` for cases where the discarded arm must escape instantiation, such as the end of a parameter pack
- Copy a callable record from a `constant` buffer to a local before calling it, as its unqualified call operator rejects `constant`
- Unqualified references cover `thread`, `threadgroup`, and `device`. Uniforms need `constant T&` or a deduced `const T&`

MSL extends C++17, and these forms fail to compile with warnings as errors:

| [INDEX] | [REFUSED]                                       | [REPLACEMENT]                                   |
| :-----: | :---------------------------------------------- | :---------------------------------------------- |
|  [01]   | Base class, virtual function                    | Member holding the shared part, callable record |
|  [02]   | `concept`, `requires`                           | Case overloads, `metal::enable_if_t`            |
|  [03]   | `consteval`                                     | `constexpr`                                     |
|  [04]   | `pack...[I]`                                    | `metal::integer_sequence` on a template lambda  |
|  [05]   | Lambda at program scope or as template argument | Function or callable struct                     |
|  [06]   | `static` variable in a function                 | `constexpr constant` at program scope           |

Pass `-Wno-c++20-extensions` beside `-Weverything` for a template head on a lambda and a defaulted `operator==`, which the compiler accepts.

Vector and matrix operators can evaluate at compile time. Build tables requiring non-`constexpr` calls such as `metal::sqrt` or `metal::dot` on the host or in a preparatory kernel.

## [03]-[LOCAL_SLOPES]

Evaluate a differentiable field once for its value and local slope. A dual number carries the chain rule through the expression.

- Seed coordinates with their change per pixel for filtering. Convert height gradients to a metric tangent frame using both surface steps
- For `f(x)` multiply the slope of `x` by `f′(x)`. At zero, `exp` has unit derivative and `sqrt` and vector length need an explicit convention
- For `mix(a,b,t)` with spatially varying `t`, add `(b−a) ∇t` to the blended slopes. The same term appears in noise interpolation
- Pass the derivative of the selected side through a hard branch. At a discontinuity integrate coverage over the footprint
- For the local map `x = J u`, pull a column gradient back by `Jᵀ` and its covariance by `Jᵀ C J`

Unresolved variation needs a footprint and a model of the field, such as its spectrum or filtered moments. A tilted plane changes the normal and adds zero slope variance. When combining samples include the spread of their mean slopes. When adding fields include cross-covariance for correlated terms. Doubling one field quadruples its variance, and subtracting it from itself removes it.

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

- For TwoSum use `math_mode(safe)` and `contract(off)` under nearest-even rounding. With `s = a+b` and `d = s−a`, the residual is `(a−(s−d))+(b−d)`
- Recover the product residual with `metal::fma(a, b, -product)` after rounding `product = a * b`. Keep intermediates finite and residuals representable

## [05]-[STENCILS]

Metal 4.1 sampler reads and texture atomics limit each offset component to `-8...7`. Add wider displacements to the signed coordinate before calling `read`, as in `image.read(edge, first + int2(tap))`. For a small stencil, fold over static tap offsets and let the sampler extend the edge. Dispatch one thread per destination texel across a destination that has the source dimensions and separate storage.

```metal
template <int... Tap>
static inline auto binomial(const metal::texture2d<half, metal::access::read> image, const int2 p, metal::integer_sequence<int, Tap...>) -> half4 {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const auto weighted = [&](const int tap) {
        const int2 offset(tap % 3 - 1, tap / 3 - 1);
        const int2 weight = 2 - metal::abs(offset);
        return float4(image.read(edge, p, offset)) * float(weight.x * weight.y);
    };
    return half4((... + weighted(Tap)) * (1.0F / 16.0F));
}

[[kernel]] void
blur(metal::texture2d<half, metal::access::read> source [[texture(0)]], metal::texture2d<half, metal::access::write> target [[texture(1)]],
     uint2 p [[thread_position_in_grid]]) {
    target.write(binomial(source, int2(p), metal::make_integer_sequence<int, 9>{}), p);
}
```

- Pack a unit normal and its tangent sign with `pack_float_to_snorm10a2`

## [06]-[EXCHANGE]

Use a release-acquire pair for a nonblocking exchange between threadgroups. Declare both flags and payload in `coherent(device) device` storage. Each thread owns its slot and can observe a peer's publication.

```metal
slots[index] = index;
metal::atomic_store_explicit(&ready[index], round, metal::memory_order_release, metal::mem_flags::mem_device);
const uint seen = metal::atomic_load_explicit(&ready[peer], metal::memory_order_acquire, metal::mem_flags::mem_device);
observed[index] = seen == round ? slots[peer] : ~0U;
```

- Initialize flags to a value distinct from `round`. Retire readers before reuse and clear stale flags before a generation can repeat
- Use `?:` so only a matching acquire reads the payload. A miss returns `~0U`. Order a later dispatch when every peer must be ready
- Use `memory_coherence_device` for textures when synchronizing access across threadgroups
- `access::read_write` textures take `image.fence()` between one thread's write and its next read of the same texel
