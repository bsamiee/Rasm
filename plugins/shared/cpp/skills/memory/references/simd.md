# [SIMD]

## [01]-[HIGHWAY_KERNELS]

Use Google Highway (`hwy::hwy` and `hwy::hwy_contrib`) for portable multi-target SIMD kernels dispatching among supported CPU targets for one architecture (NEON/SVE on ARM64, AVX2/AVX-512/AVX10 on x86-64):
- Call `HWY_DYNAMIC_DISPATCH` at batch entries. After target selection, cache `HWY_DYNAMIC_POINTER` across repeated small batches
- Pick `ScalableTag<T>` for native width, `CappedTag<T, Max>` for bounded scratch, or `FixedTag<T, N>` when every compiled target supports that width
- Use `Rebind` for another element type at the same lane count
- Map and combine arrays with `hn::Generate`, `hn::Foreach`, `hn::Transform`, `Transform1`, and `Transform2`, which handle tails
- Pass `Foreach` a fill vector with safe values for absent lanes. Use `LoadN` and `StoreN` for manual tails
- When bypassing partial loads with padding, allocate accessible padding and select the reduction identity in padded lanes before accumulation
- Put `HWY_ATTR` on callback lambdas so Clang can inline their target-specific operations
- Use `IfThenElse` or `IfThenElseZero` for lane selection and `MaskedMulAddOr` for masked accumulation. A zero multiplier still propagates NaN
- Masked results give no portable guarantee of suppressing floating-point exceptions
- Use `hn::Dot::Compute` for supported dot products or independent accumulators for a custom reduction that needs to hide dependency latency
- `hn::UnrollerUnit` can run four accumulators. Handle short input separately if its default tail load would form a pointer before the array
- Allocate with `hwy::AllocateAligned<T>` or `hwy::AlignedVector<T>`. Use `hwy::VQSort` for large contiguous inputs when stability is optional

Save the example as `scale.cpp` with its directory on the include path so Highway can reinclude the source for each target.

```cpp
#include <span>

#undef HWY_TARGET_INCLUDE
#define HWY_TARGET_INCLUDE "scale.cpp"
#include <hwy/foreach_target.h>
#include <hwy/highway.h>
#include <hwy/contrib/algo/transform-inl.h>

HWY_BEFORE_NAMESPACE();

namespace dsp::HWY_NAMESPACE {
namespace hn = hwy::HWY_NAMESPACE;

auto scale_impl(std::span<float> samples, float gain) -> void {
    hn::Transform(hn::ScalableTag<float>{}, samples.data(), samples.size(), [gain](auto tag, auto values) HWY_ATTR { return hn::Mul(values, hn::Set(tag, gain)); });
}

}

HWY_AFTER_NAMESPACE();

#if HWY_ONCE
namespace dsp {

HWY_EXPORT(scale_impl);

auto scale(std::span<float> samples, float gain) -> void { HWY_DYNAMIC_DISPATCH(scale_impl)(samples, gain); }

}
#endif
```

## [02]-[STATIC_SIMD_AND_AUTOVEC]

When compiling for one fixed target ISA (`-mcpu` or `-march`):
- Inspect `-Rpass-missed=loop-vectorize -Rpass-analysis=loop-vectorize` for aliasing, alignment, and profitability decisions on contiguous traversals
- Fold `<simd>` vectors (`std::simd::vec<T>`) loaded by `unchecked_load` from full contiguous chunks
- Handle the tail with scalar code or `partial_load` and `select` to set inactive lanes to the identity before `reduce`

## [03]-[STREAMING_STORES]

For write-only buffers exceeding last-level cache, write-allocate caches may fetch lines before overwriting them:
- Align the streaming region to cache-line and vector-store boundaries, leaving partial lines to ordinary stores
- Stream complete aligned cache lines with `hn::Stream(vec, tag, aligned_dst)`. Each call can overwrite more than the vector width, so keep the entire `HWY_STREAM_MULTIPLE` write inside owned storage and handle partial lines with ordinary stores
- Call `hwy::FlushStream()` from `hwy/cache_control.h` on the writer before publishing with release. Readers acquire before loading
- Non-temporal stores reduce throughput when output fits in cache or readers touch it immediately

## [04]-[SOFTWARE_PREFETCHING]

- Measure software prefetching on latency-bound hash, tree, and sparse-graph traversals. Hardware prefetchers already handle regular strides
- Overlap misses across independent probes with `hwy::Prefetch`. Set lookahead from measured latency and per-probe work
- Keep prefetched addresses within valid storage
