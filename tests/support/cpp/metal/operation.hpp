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
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/status.h"
#include "graphics/session/session.h"

namespace test::metal {

// --- [TYPES] ---------------------------------------------------------------------------

struct Supplied {
    std::uint32_t role;
    id<MTLTexture> _Nonnull texture;
};

struct Operation_stage {
    std::uint32_t width;
    std::uint32_t height;
    id<MTLDevice> _Nullable device = MTLCreateSystemDefaultDevice();
    id<MTL4CommandQueue> _Nullable queue = [device newMTL4CommandQueue];
    std::unique_ptr<graphics_session, std::constant_wrapper<graphics_session_close>> session{};

    Operation_stage(std::uint32_t across, std::uint32_t down)
        : width{across}, height{down} {
        REQUIRE(graphics_session_open(queue, nullptr, std::out_ptr(session), nullptr) == scheduling_status_done);
    }

    auto plane() const -> id<MTLTexture> _Nonnull {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:width height:height mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        const id<MTLTexture> made = [device newTextureWithDescriptor:descriptor];
        REQUIRE(made != nil);
        return made;
    }

    template <std::regular_invocable<std::uint32_t, std::uint32_t> Sample>
    auto plane(Sample sample) const -> id<MTLTexture> _Nonnull {
        const auto texel = [&](std::uint32_t at) -> std::array<float, 4> { return std::invoke(sample, at % width, at / width); };
        const auto texels = std::views::indices(width * height) | std::views::transform(texel) | std::ranges::to<std::vector>();
        const auto made = plane();
        [made replaceRegion:MTLRegionMake2D(0U, 0U, width, height) mipmapLevel:0U withBytes:texels.data() bytesPerRow:width * sizeof(texels.front())];
        return made;
    }

    template <typename Record>
    auto picture(size_t (*_Nonnull planner)(const Record*, const scheduling_request*, void*, size_t, scheduling_refusal*),
        const Record& record,
        std::uint32_t role,
        std::initializer_list<Supplied> supplied = {}) const -> std::vector<std::array<float, 4>> {
        const auto drawn = plane();
        const auto highest = std::ranges::fold_left(supplied, role, [](std::uint32_t most, const Supplied& given) static { return std::max(most, given.role); });
        std::vector<graphics_resource> resources(highest + 1U);
        resources[role].object = drawn;
        std::ranges::for_each(supplied, [&](const Supplied& given) { resources[given.role].object = given.texture; });
        const auto held = std::ranges::fold_left(supplied, std::uint64_t{}, [](std::uint64_t bits, const Supplied& given) static { return bits | (1ULL << given.role); });
        const graphics_operation operation{
            .planner = reinterpret_cast<scheduling_planner>(planner),
            .record = &record,
            .request = {.width = width, .height = height, .held = held, .wanted = 1ULL << role},
            .resources = resources.data(),
            .resource_count = resources.size()
        };
        REQUIRE(graphics_session_run(session.get(), &operation, 1U, nullptr, nullptr) == scheduling_status_done);
        std::vector<std::array<float, 4>> texels(std::size_t{width} * height);
        [drawn getBytes:texels.data() bytesPerRow:width * sizeof(texels.front()) fromRegion:MTLRegionMake2D(0U, 0U, width, height) mipmapLevel:0U];
        return texels;
    }
};

}
