#include <benchmark/state.h>

#include <array>
#include <cstdint>
#include <expected>
#include <ranges>
#include <variant>
#include <vector>

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/optics/bloom.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_harness;
using test::metal::Dispatch;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t half_texel_bytes = 4U * sizeof(_Float16);
constexpr std::array downsamples{Bloom_downsample{.weighted = 1U}, Bloom_downsample{.weighted = 0U}};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto extents_of(Extent extent, std::size_t levels) -> std::vector<Extent> {
    return std::views::iota(0UZ, levels)
           | std::views::transform([extent](std::size_t level) { return std::ranges::fold_left(std::views::iota(0UZ, level + 1U), extent, [](Extent held, std::size_t) { return held.halved(); }); })
           | std::ranges::to<std::vector>();
}

auto planes_of(const Compute_harness& harness, std::span<const Extent> extents) {
    return test::metal::collected(extents | std::views::transform([&harness](Extent size) { return plane_of(harness, size, MTLPixelFormatRGBA16Float); }));
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto bloom(benchmark::State& state) -> void {
    const Extent extent = extent_of(state);
    const auto extents = extents_of(extent, static_cast<std::size_t>(state.range(2)));
    const std::size_t levels = extents.size();
    const auto merges = std::views::indices(levels) | std::views::transform([levels](std::size_t at) {
        const auto scale = static_cast<float>(levels + 1U - at);
        return Bloom_merge{.fine = 1.0F / scale, .coarse = (scale - 1.0F) / scale};
    }) | std::ranges::to<std::vector>();
    run_case(state, [&](const Compute_harness& harness) {
        return joined(uploaded(harness, downsamples),
            uploaded(harness, merges),
            planes_of(harness, extents),
            planes_of(harness, std::span{extents}.first(levels - 1U)),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [downsampled, merged, pyramid, blends, target, first, second] = held;
                const auto size = [&](std::size_t at) { return at == 0U ? extent : extents[at - 1U]; };
                const auto frame = [&](id<MTLTexture> source) {
                    const auto finer = [&](std::size_t at) { return at == 0U ? source : pyramid[at - 1U]; };
                    const auto blended = [&](std::size_t at) { return at == 0U ? target : at == levels ? pyramid[levels - 1U] : blends[at - 1U]; };
                    return std::views::indices(2U * levels) | std::views::transform([&](std::size_t pass) -> std::variant<test::metal::Dispatch, test::metal::Fill, test::metal::Copy> {
                        const auto at = pass < levels ? pass : 2U * levels - 1U - pass;
                        return pass < levels ? Dispatch{.entry = "bloom_downsample",
                                                   .grid = extents[at].size(),
                                                   .buffers = {{.index = 0, .buffer = downsampled, .offset = (at == 0U ? 0U : 1U) * sizeof(Bloom_downsample)}},
                                                   .textures = {{.index = 0, .texture = pyramid[at]}, {.index = 1, .texture = finer(at)}},
                                               }
                                             : Dispatch{.entry = "bloom_merge",
                                                   .grid = size(at).size(),
                                                   .buffers = {{.index = 0, .buffer = merged, .offset = at * sizeof(Bloom_merge)}},
                                                   .textures = {{.index = 0, .texture = blended(at)}, {.index = 1, .texture = finer(at)}, {.index = 2, .texture = blended(at + 1U)}},
                                               };
                    }) | std::ranges::to<std::vector>();
                };
                const auto texel = [](std::size_t at) { return at == 0U ? texel_bytes : half_texel_bytes; };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = target,
                    .bytes = std::ranges::fold_left(
                        std::views::indices(levels), 0UZ, [&](std::size_t sum, std::size_t at) { return sum + (size(at).pixels() * texel(at) * 3U) + (extents[at].pixels() * half_texel_bytes * 2U); }),
                    .complexity = extent.pixels(),
                };
            });
    });
}

}
