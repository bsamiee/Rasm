#pragma once

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <map>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "metal/compute.hpp"
#include "metal/image.hpp"

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

struct Read_role {
    std::uint32_t role;
    NSUInteger width;
    std::vector<std::array<float, 4>> pixels;
};

inline auto run_plan(const Image& image, std::invocable<const scheduling_request*, void*, std::size_t> auto planner, const std::map<std::uint32_t, id<MTLTexture>>& held, std::uint32_t wanted)
    -> Read_role {
    using graphics::scheduling::listed;
    const auto bits = std::ranges::fold_left(held | std::views::keys, std::uint64_t{0}, [](std::uint64_t sum, std::uint32_t role) static { return sum | (std::uint64_t{1} << role); });
    const scheduling_request request{
        .width = static_cast<std::uint32_t>(image.extent.width), .height = static_cast<std::uint32_t>(image.extent.height), .restarted = 1U, .held = bits, .wanted = std::uint64_t{1} << wanted
    };
    std::vector<std::max_align_t> storage((planner(&request, nullptr, 0UZ) / sizeof(std::max_align_t)) + 1UZ);
    REQUIRE(planner(&request, storage.data(), storage.size() * sizeof(std::max_align_t)) > 0UZ);
    const auto& plan = *static_cast<const scheduling_plan*>(static_cast<const void*>(storage.data()));
    const auto resources = listed(plan.resources, plan.resource_count);
    const auto textures = resources | std::views::transform([&](const scheduling_resource& resource) -> id<MTLTexture> {
        const auto supplied = resource.source == scheduling_source_caller ? held.find(resource.role) : held.end();
        const auto format = resource.role == wanted && resource.source == scheduling_source_caller ? MTLPixelFormatRGBA32Float : static_cast<MTLPixelFormat>(resource.format);
        return supplied != held.end() ? supplied->second
                                      : checked(image.gpu.texture(MTLSizeMake(resource.extent[0], resource.extent[1], 1U), format, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
    }) | std::ranges::to<std::vector<id<MTLTexture>>>();
    const auto steps = listed(plan.passes, plan.pass_count) | std::views::transform([&](const scheduling_pass& pass) -> Step {
        const auto arguments = listed(pass.arguments, pass.argument_count);
        const auto grid = MTLSizeMake(pass.grid[0], pass.grid[1], pass.grid[2]);
        test::metal::Dispatch dispatch{
            .entry = pass.function,
            .threadgroup = pass.group[0] > 0U ? std::optional{MTLSizeMake(pass.group[0], pass.group[1], pass.group[2])} : std::nullopt,
            .threadgroups = pass.unit == scheduling_unit_groups ? std::optional{grid} : std::nullopt
        };
        dispatch.grid = grid;
        std::ranges::transform(arguments | std::views::filter([](const auto& argument) static { return argument.kind == scheduling_argument_kind_texture; }),
            std::back_inserter(dispatch.textures),
            [&](const scheduling_argument& argument) { return test::metal::Texture_binding{.index = argument.slot, .texture = argument.resource > 0U ? textures.at(argument.resource - 1U) : nil}; });
        std::ranges::transform(arguments | std::views::filter([](const auto& argument) static { return argument.kind == scheduling_argument_kind_record; }),
            std::back_inserter(dispatch.buffers),
            [&](const scheduling_argument& argument) {
                return test::metal::Buffer_binding{.index = argument.slot, .buffer = checked(image.gpu.upload(listed(static_cast<const std::byte*>(argument.bytes), argument.size)))};
            });
        std::ranges::transform(listed(pass.constants, pass.constant_count), std::back_inserter(dispatch.constants), [](const scheduling_constant& constant) static {
            return test::metal::Function_constant{.index = constant.index, .value = constant.value};
        });
        return dispatch;
    }) | std::ranges::to<std::vector>();
    const auto read = std::ranges::find_if(resources, [&](const scheduling_resource& resource) { return resource.source == scheduling_source_caller && resource.role == wanted; });
    REQUIRE(read != resources.end());
    return {.role = wanted, .width = read->extent[0], .pixels = image.read(textures.at(static_cast<std::size_t>(std::ranges::distance(resources.begin(), read))), steps)};
}

}
