# [SIMD]

Explicit SIMD kernels maximize instruction-level parallelism, handle partial tails without page faults, dispatch across CPU instruction sets at runtime, and prevent cache-polluting writes on streaming workloads.

## [01]-[HIGHWAY_KERNELS]

Use Google Highway (`hwy::hwy` and `hwy::hwy_contrib`) for portable multi-target SIMD kernels dispatching across NEON, SVE, AVX2, AVX-512, and AVX10 in one binary:
- Structure multi-target units with `#undef HWY_TARGET_INCLUDE`, `#define HWY_TARGET_INCLUDE "<f>.cpp"`, `hwy/foreach_target.h`, and `hwy/highway.h`
- Wrap kernels in `HWY_BEFORE_NAMESPACE()` / `HWY_AFTER_NAMESPACE()` and export once under `#if HWY_ONCE` via `HWY_EXPORT`
- Call `HWY_DYNAMIC_DISPATCH` at batch entries, or hold `HWY_DYNAMIC_POINTER` across a loop of small batches
- Pick tags by lane contract: `ScalableTag<T>` native width, `CappedTag<T, Max>` bounded scratch, `FixedTag<T, 4>` geometry, `Rebind` widening
- Map and combine arrays through `hn::Generate`, `hn::Foreach`, `hn::Transform`, `Transform1`, and `Transform2`, which own the loop and its tail
- Mark lambdas passed to Highway algorithms `HWY_ATTR` before their body, so Clang inlines target-specific calls into them
- Apply branchless lane selection through `hn::IfThenElse`, `hn::IfThenElseZero`, and `hn::MaskedMulAddOr` so masked lanes never compute `0.0 * NaN`
- Reduce through a `hn::UnrollerUnit` (`hwy/contrib/unroller/unroller-inl.h`), which runs 4 vector accumulators and masks the last partial vector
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

    auto ReduceImpl(Y_VEC sum, float* out) -> std::ptrdiff_t { return *out = hn::ReduceSum(d_out, sum), 1; }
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

auto positive_energy(std::span<const float> samples) -> float { return HWY_DYNAMIC_DISPATCH(positive_energy)(samples.data(), samples.size()); }

}
#endif
```

## [02]-[STATIC_SIMD_AND_AUTOVEC]

When compiling for one fixed target ISA (`-mcpu` or `-march`):
- Start with countable loops over `__restrict` aligned spans and inspect `-Rpass-missed=loop-vectorize -Rpass-analysis=loop-vectorize`
- Fold `<simd>` vectors (`std::simd::vec<T>`, `unchecked_load`, `select`, `reduce`) over `views::chunk` for explicit single-ISA vectorization
- Verify every SIMD kernel against a scalar oracle across edge lengths `{0, 1, lanes - 1, lanes, lanes + 1}` and unaligned offsets

```cpp
auto sum_clamped(std::span<const float> values, float low, float high) noexcept -> float {
    using Lanes = std::simd::vec<float>;
    const auto clamped = [=](auto chunk) { return std::simd::clamp(std::simd::unchecked_load<Lanes>(chunk), Lanes{low}, Lanes{high}); };
    const auto whole = values.first(values.size() - values.size() % Lanes::size());
    const auto lanes = std::ranges::fold_left(whole | std::views::chunk(Lanes::size()) | std::views::transform(clamped), Lanes{}, std::plus{});
    const auto tail = values.subspan(whole.size()) | std::views::transform([=](float value) { return std::clamp(value, low, high); });
    return std::ranges::fold_left(tail, std::simd::reduce(lanes), std::plus{});
}
```

## [03]-[STREAMING_STORES]

For write-only destination buffers exceeding last-level cache that readers will not touch soon, cacheable stores waste up to half of DRAM bandwidth fetching Read-For-Ownership cache lines:
- Peel leading scalar iterations until the destination address aligns to `HWY_ALIGNMENT`
- Write consecutive cache-line-aligned chunks through `hn::Stream(vec, tag, aligned_dst)`
- Call `hwy::FlushStream()` (`hwy/cache_control.h`) after the loop, then publish with a release atomic before another core reads output
- Verify net speedup on hardware, as non-temporal stores reduce throughput when output fits in cache or readers touch it immediately

## [04]-[SOFTWARE_PREFETCHING]

Hardware prefetchers track sequential and constant-stride loops, where `__builtin_prefetch` costs load-issue slots, so software prefetching serves random probes:
- Prefetch hash, tree, and sparse-graph probes over tables larger than L2 or LLC
- Derive lookahead depth from memory latency divided by per-probe work, and advance a batch of probe states together
