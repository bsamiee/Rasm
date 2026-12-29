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
#include <ranges>
#include <span>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

#include "buffer.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"
#include "graphics/session/session.h"

namespace test::metal {

// --- [TYPES] ---------------------------------------------------------------------------

struct Supplied {
    std::uint32_t role{};
    id<MTLResource> _Nonnull object;
};

struct Picture_size {
    std::uint32_t width;
    std::uint32_t height;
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
    Picture_size size;
    id<MTLDevice> _Nullable device = MTLCreateSystemDefaultDevice();
    id<MTL4CommandQueue> _Nullable queue = [device newMTL4CommandQueue];
    std::unique_ptr<graphics_session, std::constant_wrapper<graphics_session_destroy>> session{};
    std::unique_ptr<graphics_shaders, std::constant_wrapper<graphics_shaders_destroy>> shaders{};
    std::unique_ptr<graphics_stream, std::constant_wrapper<graphics_stream_destroy>> stream{};

    Operation_stage(std::uint32_t width, std::uint32_t height)
        : size{.width = width, .height = height} {
        REQUIRE(graphics_session_open(queue, nullptr, std::out_ptr(session), nullptr) == scheduling_status_done);
    }

    Operation_stage(std::uint32_t width, std::uint32_t height, const std::string& library)
        : Operation_stage{width, height} {
        const scheduling_shaders source{.path = library.c_str(), .bytes = nullptr, .size = 0U};
        REQUIRE(graphics_shaders_create(session.get(), &source, std::out_ptr(shaders), nullptr) == scheduling_status_done);
    }

    // --- [RESOURCES]

    auto target(Picture_size extent, MTLPixelFormat format, bool mipmapped = false) const -> id<MTLTexture> _Nonnull {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:extent.width height:extent.height mipmapped:mipmapped];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | (format == MTLPixelFormatDepth32Float ? MTLTextureUsageUnknown : MTLTextureUsageShaderWrite);
        const id<MTLTexture> made = [device newTextureWithDescriptor:descriptor];
        REQUIRE(made != nil);
        return made;
    }

    auto target(MTLPixelFormat format = MTLPixelFormatRGBA32Float, bool mipmapped = false) const -> id<MTLTexture> _Nonnull { return target(size, format, mipmapped); }

    template <std::regular_invocable<std::uint32_t, std::uint32_t> Sample>
    auto filled(Picture_size extent, MTLPixelFormat format, Sample sample) const -> id<MTLTexture> _Nonnull {
        const auto texel = [&](std::uint32_t at) { return std::invoke(sample, at % extent.width, at / extent.width); };
        const auto held = std::views::indices(extent.width * extent.height) | std::views::transform(texel) | std::ranges::to<std::vector>();
        const auto made = target(extent, format);
        [made replaceRegion:MTLRegionMake2D(0U, 0U, extent.width, extent.height) mipmapLevel:0U withBytes:held.data() bytesPerRow:extent.width * sizeof(held.front())];
        return made;
    }

    auto plane(Picture_size extent) const -> id<MTLTexture> _Nonnull { return target(extent, MTLPixelFormatRGBA32Float); }

    template <std::regular_invocable<std::uint32_t, std::uint32_t> Sample>
    auto plane(Picture_size extent, Sample sample) const -> id<MTLTexture> _Nonnull {
        return filled(extent, MTLPixelFormatRGBA32Float, [&](std::uint32_t x, std::uint32_t y) -> std::array<float, 4> { return std::invoke(sample, x, y); });
    }

    template <std::regular_invocable<std::uint32_t, std::uint32_t> Sample>
    auto plane(Sample sample) const -> id<MTLTexture> _Nonnull {
        return plane(size, std::move(sample));
    }

    template <std::regular_invocable<std::uint32_t, std::uint32_t> Number>
    auto numbered(Number number) const -> id<MTLTexture> _Nonnull {
        return filled(size, MTLPixelFormatR32Uint, [&](std::uint32_t x, std::uint32_t y) -> std::uint32_t { return std::invoke(number, x, y); });
    }

    template <typename Texel = std::array<float, 4>>
    static auto texels(id<MTLTexture> _Nonnull picture, NSUInteger level = 0U) -> std::vector<Texel> {
        const auto region = MTLRegionMake2D(0U, 0U, std::max<NSUInteger>(picture.width >> level, 1U), std::max<NSUInteger>(picture.height >> level, 1U));
        std::vector<Texel> held(region.size.width * region.size.height);
        [picture getBytes:held.data() bytesPerRow:region.size.width * sizeof(Texel) fromRegion:region mipmapLevel:level];
        return held;
    }

    template <std::ranges::contiguous_range Items>
        requires std::is_trivially_copyable_v<std::ranges::range_value_t<Items>>
    auto buffer(const Items& items) const -> id<MTLBuffer> _Nonnull {
        const auto bytes = std::as_bytes(std::span{items});
        const id<MTLBuffer> made = [device newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared];
        REQUIRE(made != nil);
        return made;
    }

    // --- [RUNS]

    template <typename Record>
    auto run(Plans<Record> auto planner, const Record& record, std::span<const Supplied> results, std::span<const Supplied> supplied, std::span<const id<MTLResource>> reached = {}) const -> void {
        const auto bits = [](std::span<const Supplied> given) static {
            return std::ranges::fold_left(given, std::uint64_t{}, [](std::uint64_t held, const Supplied& next) static { return held | (1ULL << next.role); });
        };
        const auto given = std::views::concat(supplied, results);
        std::vector<graphics_resource> resources(std::ranges::max(given | std::views::transform(&Supplied::role)) + 1U);
        std::ranges::for_each(given, [&](const Supplied& next) { resources[next.role].object = next.object; });

        struct Asked {
            decltype(planner) plan;
            std::reference_wrapper<const Record> record;
        };

        const Asked asked{.plan = planner, .record = std::cref(record)};
        const graphics_operation operation{
            .planner = [](const void* held, const scheduling_request* request, void* storage, std::size_t room, scheduling_refusal* refusal) static -> std::size_t {
                const auto& [plan, stated] = *static_cast<const Asked*>(held);
                return std::invoke(plan, &stated.get(), request, storage, room, refusal);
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

    template <typename Record>
    auto run(Plans<Record> auto planner, const Record& record, const Supplied& result, std::initializer_list<Supplied> supplied = {}) const -> void {
        run(planner, record, std::span{&result, 1UZ}, std::span<const Supplied>{supplied});
    }

    template <typename Record>
    auto picture(Plans<Record> auto planner, const Record& record, std::uint32_t role, std::initializer_list<Supplied> supplied, Picture_size extent) const -> std::vector<std::array<float, 4>> {
        const auto drawn = plane(extent);
        run(planner, record, {.role = role, .object = drawn}, supplied);
        return texels(drawn);
    }

    template <typename Record>
    auto picture(Plans<Record> auto planner, const Record& record, std::uint32_t role, std::initializer_list<Supplied> supplied = {}) const -> std::vector<std::array<float, 4>> {
        return picture(planner, record, role, supplied, size);
    }

    template <typename Item, typename Record>
        requires std::is_trivially_copyable_v<Item>
    auto items(Plans<Record> auto planner,
        const Record& record,
        std::uint32_t role,
        std::size_t count,
        std::initializer_list<Supplied> supplied = {},
        std::initializer_list<id<MTLResource>> reached = {}) const -> std::vector<Item> {
        const auto filled = buffer(std::vector<Item>(count));
        const Supplied result{.role = role, .object = filled};
        run(planner, record, std::span{&result, 1UZ}, std::span<const Supplied>{supplied}, std::span<const id<MTLResource>>{reached});
        std::vector<Item> read(count);
        std::ranges::copy(buffer_span<const std::byte>(filled).first(count * sizeof(Item)), std::as_writable_bytes(std::span{read}).begin());
        return read;
    }
};

}
