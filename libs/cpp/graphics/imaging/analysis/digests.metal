#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/random/hash.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void texture_digest(const metal::texture2d<float, metal::access::read> source [[texture(0)]],
    device metal::atomic_uint* digest [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    constexpr uint words = 4U;
    threadgroup metal::atomic_uint sums[words];
    const uint4 place = pcg(uint4(position, source.get_width(), source.get_height()));
    const uint4 partial = metal::simd_sum(pcg(as_type<uint4>(source.read(position)) ^ place));
    add_tallies(digest, sums, words, {index, size.x * size.y}, [&](const auto held) {
        return each(Steps<words>(metal::simd_is_first() ? words : 0U), [&](const uint word) { return metal::atomic_fetch_add_explicit(&held[word], partial[word], metal::memory_order_relaxed); });
    });
}
