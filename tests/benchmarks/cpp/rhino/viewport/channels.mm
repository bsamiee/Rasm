#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <vector>

#include "../runtime.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/render/render.h"

namespace rasm::bench::viewport {

[[gnu::aligned(128)]] auto channels(benchmark::State& state) -> void {
    constexpr rasm_rhino_uuid channel{.data1 = 0x161DE01FU, .data2 = 0x457AU, .data3 = 0x462BU, .data4 = {0x95U, 0xA7U, 0x6CU, 0xA3U, 0x8EU, 0x55U, 0x19U, 0xA2U}};
    const auto width = static_cast<std::int32_t>(state.range(0));
    const auto height = static_cast<std::int32_t>(state.range(1));
    const auto pixels = static_cast<std::size_t>(width) * static_cast<std::size_t>(height);
    const rasm_rhino_pixel_buffer buffer{
        .region = {.x = 0, .y = 0, .width = width, .height = height},
        .count = pixels * sizeof(float),
        .stride = static_cast<std::size_t>(width) * sizeof(float),
        .pixel_size = sizeof(float),
        .reserved = 0U,
    };
    const auto input = std::views::indices(pixels)
                       | std::views::transform([&](auto index) { return std::bit_cast<std::array<std::uint8_t, sizeof(float)>>(static_cast<float>(index + 1U) / static_cast<float>(pixels)); })
                       | std::views::join
                       | std::ranges::to<std::vector>();
    std::vector<std::uint8_t> output(input.size());
    with_document(state, [&](auto&, auto serial) {
        const ON_3dmView view;
        std::unique_ptr<void, decltype(&rasm_rhino_render_window_destroy)> window{nullptr, rasm_rhino_render_window_destroy};
        const auto created = rasm_rhino_render_window_create(serial, &view, width, height, std::out_ptr(window));
        verify_oracle(state,
            created == rasm_rhino_status_done && rasm_rhino_render_window_channel_add(window.get(), channel, buffer.pixel_size) == rasm_rhino_status_done,
            "render window or float channel unavailable");
        const auto copied = measure(state, [&] {
            return rasm_rhino_render_window_channel_write(window.get(), channel, &buffer, input.data()) == rasm_rhino_status_done
                   && rasm_rhino_render_window_channel_read(window.get(), channel, &buffer, output.data()) == rasm_rhino_status_done;
        });
        verify_oracle(state, copied && output == input, "channel transfer changed pixel values");
        processed(state, static_cast<std::int64_t>(pixels), 2U * buffer.count);
    });
}

}
