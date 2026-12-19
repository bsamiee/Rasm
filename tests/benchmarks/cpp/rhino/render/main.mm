#include <IRhRdkRenderWindow.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "rhino/render/windows.h"
#include "rhino/runtime.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/pixels.h"

namespace bench::render {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <auto Transfer>
[[gnu::aligned(128)]] auto channels(benchmark::State& state) -> void {
    constexpr bool writing = Transfer == &rhino_channel_write;
    const auto width = static_cast<std::int32_t>(state.range(0));
    const auto height = static_cast<std::int32_t>(state.range(1));
    const auto pixels = static_cast<std::size_t>(width) * static_cast<std::size_t>(height);
    const auto indices = std::views::indices(pixels);
    const auto sample = [pixels](std::size_t index) { return static_cast<float>(index + 1U) / static_cast<float>(pixels); };
    const auto at = [width](std::size_t index) { return std::array{static_cast<int>(index % static_cast<std::size_t>(width)), static_cast<int>(index / static_cast<std::size_t>(width))}; };
    with_document(state, [&](CRhinoDoc& document, std::uint32_t) {
        const std::unique_ptr<IRhRdkRenderWindow> window{IRhRdkRenderWindow::New(document, ON_3dmView{})};
        verify_oracle(state, window != nullptr, "RDK refused a standalone render window");
        verify_oracle(state, window && window->SetSize(ON_2iSize{width, height}), "RDK refused the frame dimensions");
        verify_oracle(state, !state.skipped() && window->PreAllocateChannel(IRhRdkRenderWindow::chanRed), "RDK could not allocate the red channel");
        const std::unique_ptr<IRhRdkRenderWindow::IChannel, decltype([](IRhRdkRenderWindow::IChannel* opened) static { opened->Close(); })> held{
            state.skipped() ? nullptr : window->OpenChannel(IRhRdkRenderWindow::chanRed)
        };
        auto* const opened = dynamic_cast<IRhRdkRenderWindow::IChannelEx*>(held.get());
        const auto channel = opened && opened->PixelSize() == sizeof(float) ? std::optional<IRhRdkRenderWindow::IChannelEx&>{*opened} : std::nullopt;
        verify_oracle(state, channel.has_value(), "RDK did not open an extended float channel");
        std::ranges::for_each(channel, [&](IRhRdkRenderWindow::IChannelEx& sdk) {
            const rhino_channel_source source{.source = held.get(), .session = {}, .channel = {}, .kind = rhino_channel_source_kind_channel, .reserved = 0U};
            const auto read_buffer = [&] {
                std::ranges::for_each(indices, [&](std::size_t index) {
                    const auto [x, y] = at(index);
                    const float value = sample(index);
                    sdk.SetValue(x, y, ComponentOrder::Irrelevant, &value);
                });
                return std::vector<float>(pixels);
            };
            auto data = writing ? indices | std::views::transform(sample) | std::ranges::to<std::vector>() : read_buffer();
            const rhino_pixels block{
                .data = data.data(),
                .length = std::span{data}.size_bytes(),
                .stride = static_cast<std::size_t>(width) * sizeof(float),
                .region = {.x = 0, .y = 0, .width = width, .height = height},
                .format = rhino_pixel_format_rgba32f,
                .pixel_size = sizeof(float),
                .bottom_up = false,
                .reserved = {}
            };
            verify_oracle(state, rhino_status_done, measure(state, [&] { return Transfer(&source, &block); }));
            const auto matches = [&](std::size_t index) {
                const auto [x, y] = at(index);
                float value = writing ? 0.0F : data[index];
                return (!writing || sdk.GetValueEx(x, y, ComponentOrder::Irrelevant, &value)) && std::bit_cast<std::uint32_t>(value) == std::bit_cast<std::uint32_t>(sample(index));
            };
            verify_oracle(state, std::ranges::all_of(indices, matches), digest(data), "the transferred frame differs from the SDK pixel values");
            processed(state, static_cast<std::int64_t>(pixels), block.length);
        });
    });
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("render/channel_write", render::channels<rhino_channel_write>)->ArgNames({"width", "height"})->Args({1920, 1080})->Args({3840, 2160});
    benchmark::RegisterBenchmark("render/channel_read", render::channels<rhino_channel_read>)->ArgNames({"width", "height"})->Args({1920, 1080})->Args({3840, 2160});
}
