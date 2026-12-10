# [SIMD]

Explicit SIMD kernels maximize instruction-level parallelism, handle partial tails without page faults, dispatch across CPU instruction sets at runtime, and prevent cache-polluting writes on streaming workloads.

## [01]-[HIGHWAY_KERNELS]

Use Google Highway (`hwy::hwy` and `hwy::hwy_contrib`) for portable multi-target SIMD kernels dispatching across NEON, SVE, AVX2, AVX-512, and AVX10 in one binary:
- Structure multi-target units with `#undef HWY_TARGET_INCLUDE`, `#define HWY_TARGET_INCLUDE "<f>.cpp"`, `hwy/foreach_target.h`, and `hwy/highway.h`
- Wrap kernels in `HWY_BEFORE_NAMESPACE()` / `HWY_AFTER_NAMESPACE()` and export once under `#if HWY_ONCE` via `HWY_EXPORT`
- Cache resolved dispatch pointers once outside loops via `HWY_DYNAMIC_POINTER`, or call `HWY_DYNAMIC_DISPATCH` at batch entries
- Pick tags by lane contract: `ScalableTag<T>` native width, `CappedTag<T, Max>` bounded scratch, `FixedTag<T, 4>` geometry, `Rebind` widening
- Read and write partial tails safely with `hn::LoadN(tag, ptr, rem)` and `hn::StoreN(v, tag, ptr, rem)`, which never fault past `ptr + rem`
- Apply branchless lane selection through `hn::IfThenElse`, `hn::IfThenElseZero`, and `hn::MaskedMulAddOr` so masked lanes never compute `0.0 * NaN`
- Unroll FP reductions across `ceil(fma_latency / fma_throughput)` vector accumulators (2 to 4 registers) before one `hn::ReduceSum(tag, acc)`
- Allocate aligned storage with `hwy::AllocateAligned<T>` or `hwy::AlignedVector<T>`, calling `hwy::VQSort` and `hwy/contrib/{math,dot,algo,bit_pack}`

```cpp
HWY_BEFORE_NAMESPACE();
namespace dsp::HWY_NAMESPACE {
namespace hn = hwy::HWY_NAMESPACE;

auto positive_dot_impl(const float* HWY_RESTRICT lhs, const float* HWY_RESTRICT rhs, std::size_t count) noexcept -> float {
    const hn::ScalableTag<float> tag;
    const std::size_t lanes = hn::Lanes(tag);
    const auto zero = hn::Zero(tag);
    auto acc0 = zero;
    auto acc1 = zero;
    std::size_t idx = 0u;
    for (; idx + 2u * lanes <= count; idx += 2u * lanes) {
        const auto a0 = hn::LoadU(tag, lhs + idx);
        const auto b0 = hn::LoadU(tag, rhs + idx);
        const auto a1 = hn::LoadU(tag, lhs + idx + lanes);
        const auto b1 = hn::LoadU(tag, rhs + idx + lanes);
        acc0 = hn::MaskedMulAddOr(acc0, hn::Gt(a0, zero), a0, b0, acc0);
        acc1 = hn::MaskedMulAddOr(acc1, hn::Gt(a1, zero), a1, b1, acc1);
    }
    auto acc = hn::Add(acc0, acc1);
    for (; idx + lanes <= count; idx += lanes) {
        const auto av = hn::LoadU(tag, lhs + idx);
        const auto bv = hn::LoadU(tag, rhs + idx);
        acc = hn::MaskedMulAddOr(acc, hn::Gt(av, zero), av, bv, acc);
    }
    const std::size_t rem = count - idx;
    const auto with_tail = [&]() noexcept {
        const auto av = hn::LoadN(tag, lhs + idx, rem);
        const auto bv = hn::LoadN(tag, rhs + idx, rem);
        return hn::MaskedMulAddOr(acc, hn::Gt(av, zero), av, bv, acc);
    };
    return hn::ReduceSum(tag, rem > 0u ? with_tail() : acc);
}

}
HWY_AFTER_NAMESPACE();

#if HWY_ONCE
namespace dsp {
HWY_EXPORT(positive_dot_impl);

auto positive_dot(std::span<const float> lhs, std::span<const float> rhs) noexcept -> float {
    const std::size_t count = std::min(lhs.size(), rhs.size());
    return HWY_DYNAMIC_DISPATCH(positive_dot_impl)(lhs.data(), rhs.data(), count);
}
}
#endif
```

## [02]-[STATIC_SIMD_AND_AUTOVEC]

When compiling for one fixed target ISA (`-mcpu` or `-march`):
- Start with countable loops over `__restrict` aligned spans and inspect `-Rpass-missed=loop-vectorize -Rpass-analysis=loop-vectorize`
- Use `<simd>` (`std::simd::vec<T>`, `unchecked_load`, `partial_load`, `select`, `reduce`) for explicit static single-ISA vectorization
- Verify every SIMD kernel against a scalar oracle across edge lengths `{0, 1, lanes - 1, lanes, lanes + 1}` and unaligned offsets

```cpp
auto sum_clamped(std::span<const float> values, float lo, float hi) noexcept -> float {
    namespace simd = std::simd;
    using Vec = simd::vec<float>;
    constexpr std::size_t width = Vec::size();
    Vec acc{0.0f};
    std::size_t idx = 0u;
    for (; idx + width <= values.size(); idx += width) {
        acc += simd::clamp(simd::unchecked_load<Vec>(values.subspan(idx, width)), Vec{lo}, Vec{hi});
    }
    const auto tail_vec = [&]() noexcept {
        const auto tail = values.subspan(idx);
        const Vec vec = simd::partial_load<Vec>(tail);
        const auto mask = simd::mask<float>{[n = tail.size()](std::size_t lane) noexcept { return lane < n; }};
        return simd::select(mask, simd::clamp(vec, Vec{lo}, Vec{hi}), Vec{0.0f});
    };
    return simd::reduce(idx < values.size() ? acc + tail_vec() : acc);
}
```

## [03]-[STREAMING_STORES]

For write-only destination buffers exceeding last-level cache that readers will not touch soon, cacheable stores waste up to half of DRAM bandwidth fetching Read-For-Ownership cache lines:
- Peel leading scalar iterations until the destination address aligns to `HWY_ALIGNMENT`
- Write consecutive cache-line-aligned chunks through `hn::Stream(vec, tag, aligned_dst)`
- Call `hwy::FlushStream()` (`hwy/cache_control.h`) after the loop, then publish with a release atomic before another core reads output
- Verify net speedup on hardware, as non-temporal stores reduce throughput when output fits in cache or readers touch it immediately

## [04]-[SOFTWARE_PREFETCHING]

Hardware stride prefetchers track sequential and constant-stride loops; inserting `__builtin_prefetch` on linear scans wastes load-issue slots and reduces throughput:
- Reserve `__builtin_prefetch(addr, rw, locality)` for unpredictable random probes (hash tables, trees, sparse graphs) exceeding L2 or LLC
- Gate prefetching on working-set capacity (`table.capacity() > prefetch_min_capacity`) so L1/L2-resident lookups pay zero extra instructions
- Pipeline batch probes at lookahead depth derived from memory latency divided by per-probe work, advancing a ring of `Probe_state` entries
