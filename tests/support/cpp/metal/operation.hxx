#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

#include "buffer.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/session/session.h"

namespace test::metal {

// --- [TYPES] ---------------------------------------------------------------------------

struct Supplied {
    std::uint32_t role{};
    id<MTLResource> _Nonnull object;
};

template <typename Planner, typename Record>
concept Plans = std::is_invocable_r_v<std::size_t, Planner, const Record*, const scheduling_request*, void*, std::size_t, scheduling_refusal*>;

struct Answer {
    scheduling_status status{};
    NSError* _Nullable error;
};

auto answered(auto call, auto&&... stated) -> Answer {
    void* error = nullptr;
    const auto status = std::invoke(call, std::forward<decltype(stated)>(stated)..., &error);
    return {.status = status, .error = (__bridge_transfer NSError*)error};
}

auto done(auto call, auto&&... stated) -> void {
    const auto [status, error] = answered(call, std::forward<decltype(stated)>(stated)...);
    INFO(([NSString stringWithFormat:@"%@", error].UTF8String));
    REQUIRE(status == scheduling_status_done);
}

struct Operation_stage {
    Extent size;
    id<MTLDevice> _Nullable device = MTLCreateSystemDefaultDevice();
    id<MTL4CommandQueue> _Nullable queue = [device newMTL4CommandQueue];
    std::unique_ptr<graphics_session, std::constant_wrapper<graphics_session_destroy>> session{};
    std::unique_ptr<graphics_shaders, std::constant_wrapper<graphics_shaders_destroy>> shaders{};
    std::unique_ptr<graphics_stream, std::constant_wrapper<graphics_stream_destroy>> stream{};

    Operation_stage(std::uint32_t width, std::uint32_t height)
        : size{.width = width, .height = height} {
        done(graphics_session_open, queue, nullptr, std::out_ptr(session));
    }

    Operation_stage(std::uint32_t width, std::uint32_t height, const std::string& library)
        : Operation_stage{width, height} {
        const scheduling_shaders source{.path = library.c_str(), .bytes = nullptr, .size = 0U};
        done(graphics_shaders_create, session.get(), &source, std::out_ptr(shaders));
    }

    // --- [RESOURCES]

    auto target(Extent extent, MTLPixelFormat format = MTLPixelFormatRGBA32Float, bool mipmapped = false) const -> id<MTLTexture> _Nonnull {
        const id<MTLTexture> made = extent.texture(device, format, MTLStorageModeShared, mipmapped);
        REQUIRE(made != nil);
        return made;
    }

    auto target(MTLPixelFormat format = MTLPixelFormatRGBA32Float, bool mipmapped = false) const -> id<MTLTexture> _Nonnull { return target(size, format, mipmapped); }

    template <std::ranges::contiguous_range Samples>
    auto plane(Extent extent, const Samples& samples, MTLPixelFormat format = pixel_format<std::ranges::range_value_t<Samples>>) const -> id<MTLTexture> _Nonnull {
        REQUIRE(std::ranges::size(samples) == extent.pixels());
        const auto made = target(extent, format);
        write_texels(made, samples);
        return made;
    }

    template <std::invocable<std::uint32_t, std::uint32_t> Sample>
    auto plane(Extent extent, Sample sample, MTLPixelFormat format = pixel_format<std::remove_cvref_t<std::invoke_result_t<Sample&, std::uint32_t, std::uint32_t>>>) const -> id<MTLTexture> _Nonnull {
        return plane(extent, sampled(extent.width, extent.height, std::move(sample)), format);
    }

    auto plane(const auto& source) const -> id<MTLTexture> _Nonnull { return plane(size, source); }

    auto row(std::span<const std::array<float, 4>> samples) const -> id<MTLTexture> _Nonnull { return plane({.width = static_cast<std::uint32_t>(samples.size()), .height = 1U}, samples); }

    auto solid(Extent extent, std::array<float, 4> color) const -> id<MTLTexture> _Nonnull { return plane(extent, std::vector(extent.pixels(), color)); }

    auto solid(std::array<float, 4> color) const -> id<MTLTexture> _Nonnull { return solid(size, color); }

    static auto each_pixel(const auto& pixels, std::uint32_t width, auto visit) -> void {
        std::ranges::for_each(std::views::enumerate(pixels), [&](const auto& sample) {
            const auto& [index, texel] = sample;
            const auto at = static_cast<std::uint32_t>(index);
            std::invoke(visit, at % width, at / width, texel);
        });
    }

    auto each_pixel(const auto& pixels, auto visit) const -> void {
        REQUIRE(std::ranges::size(pixels) == size.pixels());
        each_pixel(pixels, size.width, std::move(visit));
    }

    template <std::ranges::contiguous_range Items>
        requires std::is_trivially_copyable_v<std::ranges::range_value_t<Items>>
    auto buffer(const Items& items) const -> id<MTLBuffer> _Nonnull {
        const auto bytes = std::as_bytes(std::span{items});
        const id<MTLBuffer> made = [device newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared];
        REQUIRE(made != nil);
        return made;
    }

    template <typename Item>
        requires std::is_trivially_copyable_v<Item>
    auto buffer(std::size_t count) const -> id<MTLBuffer> _Nonnull {
        const id<MTLBuffer> made = count <= device.maxBufferLength / sizeof(Item) ? [device newBufferWithLength:count * sizeof(Item) options:MTLResourceStorageModeShared] : nil;
        REQUIRE(made != nil);
        return made;
    }

    // --- [RUNS]

    template <typename Record>
    auto run(Plans<Record> auto planner, const Record& record, std::span<const Supplied> results, std::span<const Supplied> supplied, std::span<const id<MTLResource>> reached = {}) const -> void {
        const auto bits = [](std::span<const Supplied> given) static {
            return std::ranges::fold_left(given, std::uint64_t{}, [](std::uint64_t held, const Supplied& next) static { return held | graphics::scheduling::role_mask(next.role); });
        };
        const auto given = std::views::concat(supplied, results);
        std::vector<graphics_resource> resources(std::ranges::max(given | std::views::transform(&Supplied::role)) + 1U);
        std::ranges::for_each(given, [&](const Supplied& next) { resources[next.role].object = next.object; });

        const std::pair asked{planner, &record};
        const graphics_operation operation{
            .planner = [](const void* held, const scheduling_request* request, void* _Nullable storage, std::size_t room, scheduling_refusal* _Nullable refusal) static -> std::size_t {
                const auto& [plan, stated] = *static_cast<decltype(&asked)>(held);
                return std::invoke(plan, stated, request, storage, room, refusal);
            },
            .record = &asked,
            .shaders = shaders.get(),
            .request = {.width = size.width, .height = size.height, .held = bits(supplied), .wanted = bits(results)},
            .resources = resources.data(),
            .resource_count = resources.size(),
            .reached = reached.data(),
            .reached_count = reached.size(),
            .stream = stream.get()
        };
        done(graphics_session_run, session.get(), &operation, 1UZ, nullptr);
    }

    template <typename Record, typename Inputs = std::initializer_list<Supplied>, typename Resources = std::initializer_list<id<MTLResource>>>
    auto run(Plans<Record> auto planner, const Record& record, const Supplied& result, const Inputs& supplied = {}, const Resources& reached = {}) const -> void {
        run(planner, record, std::span{&result, 1UZ}, std::span<const Supplied>{supplied}, std::span<const id<MTLResource>>{reached});
    }

    template <typename Texel = std::array<float, 4>, typename Record, typename Inputs = std::initializer_list<Supplied>, typename Resources = std::initializer_list<id<MTLResource>>>
    auto picture(Plans<Record> auto planner, const Record& record, std::uint32_t role, const Inputs& supplied = {}, std::optional<Extent> extent = {}, const Resources& reached = {}) const
        -> std::vector<Texel> {
        const auto drawn = target(extent.value_or(size), pixel_format<Texel>);
        run(planner, record, {.role = role, .object = drawn}, supplied, reached);
        return texels<Texel>(drawn);
    }

    template <typename Item, typename Record, typename Inputs = std::initializer_list<Supplied>, typename Resources = std::initializer_list<id<MTLResource>>>
        requires std::is_trivially_copyable_v<Item>
    auto items(Plans<Record> auto planner, const Record& record, std::uint32_t role, std::size_t count, const Inputs& supplied = {}, const Resources& reached = {}) const -> std::vector<Item> {
        NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> output = buffer<Item>(count);
        run(planner, record, {.role = role, .object = output}, supplied, reached);
        return buffer_span<const Item>(output).first(count) | std::ranges::to<std::vector>();
    }
};

auto with_stage(std::uint32_t width, std::uint32_t height, std::invocable<Operation_stage> auto run) {
    @autoreleasepool {
        return std::invoke(std::move(run), Operation_stage{width, height});
    }
}

}
