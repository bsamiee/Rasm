#include "lists.hpp"

#include <algorithm>
#include <cstdint>
#include <functional>
#include <numeric>
#include <ranges>
#include <vector>

#include "graphics/scheduling/transients.hpp"

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto linked(id<MTLDevice> device, std::span<const std::span<const std::byte>> blocks, std::span<const List_link> links) -> std::expected<id<MTLBuffer>, scheduling::Failure> {
    constexpr auto alignment = 16UZ;
    std::vector<std::size_t> places(blocks.size() + 1U);
    std::transform_inclusive_scan(
        blocks.begin(), blocks.end(), places.begin() + 1, std::plus{}, [](std::span<const std::byte> block) static { return (block.size() + alignment - 1U) / alignment * alignment; });
    return scheduling::buffer(device, places.back(), MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
#pragma clang unsafe_buffer_usage begin
        const std::span contents{static_cast<std::byte*>(made.contents), places.back()};
#pragma clang unsafe_buffer_usage end
        std::ranges::for_each(std::views::zip(blocks, places), [&](const auto& entry) {
            const auto& [block, place] = entry;
            std::ranges::copy(block, contents.subspan(place).begin());
        });
        std::ranges::for_each(links, [&](const List_link& link) {
            const std::uint64_t address = made.gpuAddress + places[link.target];
            std::ranges::copy(std::as_bytes(std::span{&address, 1UZ}), contents.subspan(places[link.block] + link.offset).begin());
        });
        return made;
    });
}

}
