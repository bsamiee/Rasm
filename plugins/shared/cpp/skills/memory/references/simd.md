# [SIMD]

Explicit SIMD kernels maximize instruction-level parallelism, handle partial tails without page faults, dispatch across CPU instruction sets at runtime, and prevent cache-polluting writes on streaming workloads.

## [01]-[HIGHWAY_KERNELS]

Use Google Highway (`hwy::hwy` and `hwy::hwy_contrib`) for portable multi-target SIMD kernels dispatching among supported CPU targets for one architecture (NEON/SVE on ARM64, AVX2/AVX-512/AVX10 on x86-64):
- Structure multi-target units with `#undef HWY_TARGET_INCLUDE`, `#define HWY_TARGET_INCLUDE "<f>.cpp"`, `hwy/foreach_target.h`, and `hwy/highway.h`
- Wrap kernels in `HWY_BEFORE_NAMESPACE()` / `HWY_AFTER_NAMESPACE()` and export once under `#if HWY_ONCE` via `HWY_EXPORT`
- Call `HWY_DYNAMIC_DISPATCH` at batch entries, or hold `HWY_DYNAMIC_POINTER` across a loop of small batches
- Pick `ScalableTag<T>` for native width, `CappedTag<T, Max>` for bounded scratch, `FixedTag<T, 4>` on targets with 4 lanes
- Use `Rebind` for another element type at the same lane count
- Map and combine arrays with `hn::Generate`, `hn::Foreach`, `hn::Transform`, `Transform1`, and `Transform2`, which handle tails
- Pass `Foreach` a fill value for absent lanes
- Mark lambdas passed to Highway algorithms `HWY_ATTR` before their body, so Clang inlines target-specific calls into them
- Use `hn::IfThenElse`, `hn::IfThenElseZero`, and `hn::MaskedMulAddOr` to keep NaN from masked lanes out of the result
- Masked arithmetic suppresses floating-point exceptions only where the ISA supports it
- Reduce through a `hn::UnrollerUnit` (`hwy/contrib/unroller/unroller-inl.h`), which supports four accumulators and handles partial vectors
- Allocate aligned storage with `hwy::AllocateAligned<T>` or `hwy::AlignedVector<T>`, calling `hwy::VQSort` and `hwy/contrib/{math,dot,algo,bit_pack}`

```cpp
HWY_BEFORE_NAMESPACE();

namespace dsp::HWY_NAMESPACE {
namespace hn = hwy::HWY_NAMESPACE;

struct Positive_energy : hn::UnrollerUnit<Positive_energy, float, float> {
    auto Func(std::ptrdiff_t, X_VEC value, Y_VEC sum) -> Y_VEC { return hn::MaskedMulAddOr(sum, hn::Gt(value, hn::Zero(d_in)), value, value, sum); }

    auto StoreAndShortCircuitImpl(std::ptrdiff_t, float*, Y_VEC) -> bool { return true; }

    auto MaskStoreImpl(std::ptrdiff_t, float*, Y_VEC, std::ptrdiff_t) -> std::ptrdiff_t { return 0; }

    auto ReduceImpl(Y_VEC a, Y_VEC b, Y_VEC c, Y_VEC* sum) -> void { *sum = hn::Add(hn::Add(*sum, a), hn::Add(b, c)); }

    auto ReduceImpl(Y_VEC sum, float* out) -> std::ptrdiff_t {
        *out = hn::ReduceSum(d_out, sum);
        return 1;
    }
};

auto positive_energy(const float* samples, std::size_t count) -> float {
    float energy{};
    Positive_energy unit;
    hn::Unroller(unit, samples, &energy, static_cast<std::ptrdiff_t>(count));
    return energy;
}

}

HWY_AFTER_NAMESPACE();

#if HWY_ONCE
namespace dsp {

HWY_EXPORT(positive_energy);

auto positive_energy(std::span<const float> samples) -> float {
    return samples.empty() ? 0.0F : HWY_DYNAMIC_DISPATCH(positive_energy)(samples.data(), samples.size());
}

}
#endif
```

## [02]-[STATIC_SIMD_AND_AUTOVEC]

When compiling for one fixed target ISA (`-mcpu` or `-march`):
- Start with countable loops over `__restrict` aligned spans and inspect `-Rpass-missed=loop-vectorize -Rpass-analysis=loop-vectorize`
- Fold `<simd>` vectors (`std::simd::vec<T>`, `unchecked_load`, `select`, `reduce`) over `views::chunk` for explicit single-ISA vectorization
- Compare each SIMD target against an independent scalar oracle at lengths `{0, 1, lanes - 1, lanes, lanes + 1, 4 * lanes + 1}` and unaligned offsets
- Derive floating-point tolerances and NaN handling from the numerical contract

```cpp
auto sum_clamped(std::span<const float> values, float low, float high) noexcept -> float pre(low <= high) {
    using Lanes = std::simd::vec<float>;
    const auto clamped = [=](auto chunk) { return std::simd::clamp(std::simd::unchecked_load<Lanes>(chunk), Lanes{low}, Lanes{high}); };
    const auto whole = values.first(values.size() - values.size() % Lanes::size());
    const auto lanes = std::ranges::fold_left(whole | std::views::chunk(Lanes::size()) | std::views::transform(clamped), Lanes{0.0F}, std::plus{});
    const auto tail = values.subspan(whole.size()) | std::views::transform([=](float value) { return std::clamp(value, low, high); });
    return std::ranges::fold_left(tail, std::simd::reduce(lanes), std::plus{});
}
```

## [03]-[STREAMING_STORES]

For write-only buffers exceeding last-level cache, write-allocate caches may fetch lines before overwriting them:
- Align the streaming region to cache-line and vector-store boundaries, leaving partial lines to ordinary stores
- Stream full vectors with `hn::Stream(vec, tag, aligned_dst)`; partial vectors can write past their lane count
- Call `hwy::FlushStream()` (`hwy/cache_control.h`) after the loop; release completion and acquire before another core reads output
- Verify net speedup on hardware, as non-temporal stores reduce throughput when output fits in cache or readers touch it immediately

## [04]-[SOFTWARE_PREFETCHING]

Hardware prefetchers track sequential and constant-stride loops, where `__builtin_prefetch` costs load-issue slots, so software prefetching serves random probes:
- Prefetch hash, tree, and sparse-graph probes over tables larger than L2 or LLC
- Derive lookahead depth from memory latency divided by per-probe work, and advance a batch of probe states together
