#include <IRhRdkRenderWindow.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <format>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "rhino/render/windows.h"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/pixels.h"
#include "rhino_host/runtime.hpp"

namespace bench {

// --- [BENCHMARKS] ----------------------------------------------------------------------

namespace {

template <auto Transfer>
[[gnu::aligned(128)]] auto channels(benchmark::State& state) -> void {
    constexpr bool writing = Transfer == &rhino_channel_write;
    const ON_2iSize extent{static_cast<int>(state.range(0)), static_cast<int>(state.range(1))};
    const auto width = static_cast<std::size_t>(extent.cx);
    const auto indices = std::views::indices(width * static_cast<std::size_t>(extent.cy));
    const auto sample = [count = indices.size()](std::size_t index) { return static_cast<float>(index + 1U) / static_cast<float>(count); };
    const auto at = [width](std::size_t index) { return ON_2iPoint{static_cast<int>(index % width), static_cast<int>(index / width)}; };
    with_document(state, [&](CRhinoDoc& document, std::uint32_t) {
        const std::unique_ptr<IRhRdkRenderWindow> window{IRhRdkRenderWindow::New(document, ON_3dmView{})};
        const std::string_view refusal = !window                                                    ? "RDK refused a standalone render window"
                                         : !window->SetSize(extent)                                 ? "RDK refused the frame dimensions"
                                         : !window->PreAllocateChannel(IRhRdkRenderWindow::chanRed) ? "RDK could not allocate the red channel"
                                                                                                    : "";
        const std::unique_ptr<IRhRdkRenderWindow::IChannel, decltype([](IRhRdkRenderWindow::IChannel* opened) static noexcept { rhino::values::contain([opened] { opened->Close(); }); })> held{
            refusal.empty() ? window->OpenChannel(IRhRdkRenderWindow::chanRed) : nullptr
        };
        auto* const opened = dynamic_cast<IRhRdkRenderWindow::IChannelEx*>(held.get());
        const auto channel = opened && opened->PixelSize() == sizeof(float) ? std::optional<IRhRdkRenderWindow::IChannelEx&>{*opened} : std::nullopt;
        verify(state, channel.has_value(), refusal.empty() ? "RDK did not open an extended float channel" : refusal);
        std::ranges::for_each(channel, [&](IRhRdkRenderWindow::IChannelEx& sdk) {
            const rhino_channel_source source{.source = held.get(), .session = {}, .channel = {}, .kind = rhino_channel_source_kind_channel, .reserved = 0U};
            const auto read_buffer = [&] {
                std::ranges::for_each(indices, [&](std::size_t index) {
                    const auto point = at(index);
                    const float value = sample(index);
                    sdk.SetValue(point.x, point.y, ComponentOrder::Irrelevant, &value);
                });
                return std::vector<float>(indices.size());
            };
            auto data = writing ? indices | std::views::transform(sample) | std::ranges::to<std::vector>() : read_buffer();
            const rhino_pixels block{
                .data = data.data(),
                .length = std::span{data}.size_bytes(),
                .stride = width * sizeof(float),
                .region = {.x = 0, .y = 0, .width = extent.cx, .height = extent.cy},
                .format = rhino_pixel_format_rgba32f,
                .pixel_size = sizeof(float),
                .bottom_up = false,
                .reserved = {}
            };
            auto status = rhino_status_done;
            verify(state, rhino_status_done, measure(state, [&] {
                const auto result = Transfer(&source, &block);
                return status = status == rhino_status_done ? result : status;
            }));
            const auto differs = [&](std::size_t index) {
                const auto point = at(index);
                float value = writing ? 0.0F : data[index];
                return (writing && !sdk.GetValueEx(point.x, point.y, ComponentOrder::Irrelevant, &value)) || std::bit_cast<std::uint32_t>(value) != std::bit_cast<std::uint32_t>(sample(index));
            };
            const auto wrong = std::ranges::find_if(indices, differs);
            const auto message = [&] {
                const auto point = at(*wrong);
                return std::format("the transferred frame differs from the SDK at ({}, {}), expected {}", point.x, point.y, sample(*wrong));
            };
            record_digest(state, digest(data));
            verify(state, wrong == indices.end(), wrong == indices.end() ? "" : message());
            processed(state, static_cast<std::int64_t>(indices.size()), block.length);
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    ON::Begin();
    std::ranges::for_each(
        std::array{std::pair{"render/channel_write", channels<rhino_channel_write>}, std::pair{"render/channel_read", channels<rhino_channel_read>}}, [](const auto& workload) static {
            const auto& [name, run] = workload;
            benchmark::RegisterBenchmark(name, run)->ArgNames({"width", "height"})->Args({1920, 1080})->Args({3840, 2160});
        });
}

}
