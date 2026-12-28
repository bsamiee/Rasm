#pragma once

#import <Metal/Metal.h>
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
#include <type_traits>
#include <utility>
#include <vector>

#include "buffer.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/status.h"
#include "graphics/session/session.h"

namespace test::metal {

// --- [TYPES] ---------------------------------------------------------------------------

struct Supplied {
    std::uint32_t role;
    id<MTLResource> _Nonnull object;
};

struct Picture_size {
    std::uint32_t width;
    std::uint32_t height;
};

struct Operation_stage {
    Picture_size size;
    id<MTLDevice> _Nullable device = MTLCreateSystemDefaultDevice();
    id<MTL4CommandQueue> _Nullable queue = [device newMTL4CommandQueue];
    std::unique_ptr<graphics_session, std::constant_wrapper<graphics_session_close>> session{};
    std::unique_ptr<graphics_shaders, std::constant_wrapper<graphics_shaders_destroy>> shaders{};
    std::unique_ptr<graphics_stream, std::constant_wrapper<graphics_stream_destroy>> stream{};

    Operation_stage(std::uint32_t width, std::uint32_t height)
        : size{.width = width, .height = height} {
        REQUIRE(graphics_session_open(queue, nullptr, std::out_ptr(session), nullptr) == scheduling_status_done);
    }

    Operation_stage(std::uint32_t width, std::uint32_t height, const char* _Nonnull library)
        : Operation_stage{width, height} {
        const scheduling_shaders source{.path = library, .bytes = nullptr, .size = 0U};
        REQUIRE(graphics_shaders_create(session.get(), &source, std::out_ptr(shaders), nullptr) == scheduling_status_done);
    }

    // --- [RESOURCES]

    auto plane(Picture_size extent) const -> id<MTLTexture> _Nonnull {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:extent.width height:extent.height mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        const id<MTLTexture> made = [device newTextureWithDescriptor:descriptor];
        REQUIRE(made != nil);
        return made;
    }

    template <std::regular_invocable<std::uint32_t, std::uint32_t> Sample>
    auto plane(Picture_size extent, Sample sample) const -> id<MTLTexture> _Nonnull {
        const auto texel = [&](std::uint32_t at) -> std::array<float, 4> { return std::invoke(sample, at % extent.width, at / extent.width); };
        const auto texels = std::views::indices(extent.width * extent.height) | std::views::transform(texel) | std::ranges::to<std::vector>();
        const auto made = plane(extent);
        [made replaceRegion:MTLRegionMake2D(0U, 0U, extent.width, extent.height) mipmapLevel:0U withBytes:texels.data() bytesPerRow:extent.width * sizeof(texels.front())];
        return made;
    }

    template <std::regular_invocable<std::uint32_t, std::uint32_t> Sample>
    auto plane(Sample sample) const -> id<MTLTexture> _Nonnull {
        return plane(size, std::move(sample));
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
    auto run(size_t (*_Nonnull planner)(const Record*, const scheduling_request*, void*, size_t, scheduling_refusal*),
        const Record& record,
        const Supplied& result,
        std::initializer_list<Supplied> supplied = {}) const -> void {
        const auto highest = std::ranges::fold_left(supplied, result.role, [](std::uint32_t most, const Supplied& given) static { return std::max(most, given.role); });
        std::vector<graphics_resource> resources(highest + 1U);
        std::ranges::for_each(supplied, [&](const Supplied& given) { resources[given.role].object = given.object; });
        resources[result.role].object = result.object;
        const auto held = std::ranges::fold_left(supplied, std::uint64_t{}, [](std::uint64_t bits, const Supplied& given) static { return bits | (1ULL << given.role); });
        const graphics_operation operation{
            .planner = reinterpret_cast<scheduling_planner>(planner),
            .record = &record,
            .shaders = shaders.get(),
            .request = {.width = size.width, .height = size.height, .held = held, .wanted = 1ULL << result.role},
            .resources = resources.data(),
            .resource_count = resources.size(),
            .stream = stream.get()
        };
        REQUIRE(graphics_session_run(session.get(), &operation, 1U, nullptr, nullptr) == scheduling_status_done);
    }

    template <typename Record>
    auto picture(size_t (*_Nonnull planner)(const Record*, const scheduling_request*, void*, size_t, scheduling_refusal*),
        const Record& record,
        std::uint32_t role,
        std::initializer_list<Supplied> supplied,
        Picture_size extent) const -> std::vector<std::array<float, 4>> {
        const auto drawn = plane(extent);
        run(planner, record, {.role = role, .object = drawn}, supplied);
        std::vector<std::array<float, 4>> texels(std::size_t{extent.width} * extent.height);
        [drawn getBytes:texels.data() bytesPerRow:extent.width * sizeof(texels.front()) fromRegion:MTLRegionMake2D(0U, 0U, extent.width, extent.height) mipmapLevel:0U];
        return texels;
    }

    template <typename Record>
    auto picture(size_t (*_Nonnull planner)(const Record*, const scheduling_request*, void*, size_t, scheduling_refusal*),
        const Record& record,
        std::uint32_t role,
        std::initializer_list<Supplied> supplied = {}) const -> std::vector<std::array<float, 4>> {
        return picture(planner, record, role, supplied, size);
    }

    template <typename Item, typename Record>
        requires std::is_trivially_copyable_v<Item>
    auto items(size_t (*_Nonnull planner)(const Record*, const scheduling_request*, void*, size_t, scheduling_refusal*),
        const Record& record,
        std::uint32_t role,
        std::size_t count,
        std::initializer_list<Supplied> supplied = {}) const -> std::vector<Item> {
        const auto filled = buffer(std::vector<Item>(count));
        run(planner, record, {.role = role, .object = filled}, supplied);
        std::vector<Item> read(count);
        std::ranges::copy(buffer_span<const std::byte>(filled).first(count * sizeof(Item)), std::as_writable_bytes(std::span{read}).begin());
        return read;
    }
};

}
