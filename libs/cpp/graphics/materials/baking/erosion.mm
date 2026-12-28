#include "erosion.hpp"

#include <simd/simd.h>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <map>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/relief/transport.h"
#include "graphics/scheduling/plan.h"

using graphics::scheduling::Argument;
using graphics::scheduling::required;
using graphics::scheduling::valid;
using graphics::scheduling::viewed;

namespace graphics::materials {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto run(Recorder& recorder, const scheduling_plan& plan, const std::map<std::uint32_t, id<MTLTexture>>& supplied) -> std::map<std::uint32_t, id<MTLTexture>> {
    const auto stated = viewed(plan.resources, plan.resource_count);
    const auto given = [&](const scheduling_resource& content) { return content.source == scheduling_source_caller && supplied.contains(content.role); };
    const auto placed = [&](const scheduling_resource& content) -> id<MTLTexture> {
        return given(content) ? supplied.at(content.role) : recorder.image(static_cast<MTLPixelFormat>(content.format), MTLSizeMake(content.extent[0], content.extent[1], 1U));
    };
    const auto resources = stated | std::views::transform(placed) | std::ranges::to<std::vector<id<MTLTexture>>>();
    std::ranges::for_each(viewed(plan.passes, plan.pass_count), [&](const scheduling_pass& pass) {
        const auto of = [&](scheduling_argument_kind kind) {
            return viewed(pass.arguments, pass.argument_count) | std::views::filter([kind](const scheduling_argument& argument) { return argument.kind == kind; });
        };
        const auto texture = [&](const scheduling_argument& argument) -> id<MTLTexture> { return argument.resource != 0U ? resources[argument.resource - 1U] : nil; };
        const auto record = [](const scheduling_argument& argument) static {
            return Argument{.slot = argument.slot, .value = std::vector<std::byte>{std::from_range, viewed(static_cast<const std::byte*>(argument.bytes), argument.size)}};
        };
        recorder.dispatch(pass.function,
            MTLSizeMake(pass.grid[0], pass.grid[1], pass.grid[2]),
            of(scheduling_argument_kind_texture) | std::views::transform(texture) | std::ranges::to<std::vector<id<MTLTexture> _Nullable>>(),
            of(scheduling_argument_kind_record) | std::views::transform(record) | std::ranges::to<std::vector>());
    });
    return std::views::zip(stated, resources)
           | std::views::filter([&](const auto& row) { return std::get<0>(row).source == scheduling_source_caller && !given(std::get<0>(row)); })
           | std::views::transform([](const auto& row) static { return std::pair{std::get<0>(row).role, std::get<1>(row)}; })
           | std::ranges::to<std::map>();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto erode(Recorder& recorder, const material_given& given, id<MTLTexture> relief, id<MTLTexture> _Nullable sky, const Relief_erosion& stated, const Erosion_ground& found) -> Erosion_maps {
    const auto raster = recorder.domain.raster;
    const auto mesh = borrowed(given.mesh);
    const auto openness = [&] {
        constexpr MTLTextureSwizzleChannels channels{.alpha = MTLTextureSwizzleBlue};
        return required(levels_of(mesh, 0U, 1U, channels), nil, "the mesh has no view of sky openness");
    };
    const auto bit = [](std::uint32_t role) static { return std::uint64_t{1U} << role; };
    std::map<std::uint32_t, id<MTLTexture>> planes{
        {imaging_erosion_role_levels, relief},
        {imaging_erosion_role_sky, sky == nil && mesh != nil ? recorder.storing.kept(openness) : sky},
        {imaging_erosion_role_supply, borrowed(given.supply)},
        {imaging_erosion_role_hardness, found.hardness != nil ? found.hardness : borrowed(given.hardness)},
        {imaging_erosion_role_pores, found.pores},
        {imaging_erosion_role_damp, found.moisture},
        {imaging_erosion_role_loose, found.loose},
        {imaging_erosion_role_grains, found.matter},
        {imaging_erosion_role_bed, found.base},
        {imaging_erosion_role_sources, found.sources}
    };
    std::erase_if(planes, [](const auto& plane) static { return plane.second == nil; });
    const imaging_erosion asked{.domain = recorder.domain.relief, .process = stated};
    const scheduling_request request{
        .width = static_cast<std::uint32_t>(raster.width),
        .height = static_cast<std::uint32_t>(raster.height),
        .held = std::ranges::fold_left(planes | std::views::keys | std::views::transform(bit), std::uint64_t{}, std::bit_or{}),
        .wanted = bit(imaging_erosion_role_ground) | bit(imaging_erosion_role_runoff) | bit(imaging_erosion_role_soil) | (found.sources != nil ? bit(imaging_erosion_role_crust) : 0U)
    };
    std::vector<std::max_align_t> storage(imaging_erosion_plan(&asked, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    const auto size = imaging_erosion_plan(&asked, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr);
    recorder.storing.outcome =
        recorder.storing.outcome.and_then([&] { return valid({{.holds = size > 0U, .reason = "a storm needs a count of 0 or more and a distance above 0 for its water to run"}}); });
    const auto formed = [&] { return run(recorder, *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan))), planes); };
    const auto made = size > 0U ? formed() : std::map<std::uint32_t, id<MTLTexture>>{};
    const auto plane = [&](std::uint32_t role) -> id<MTLTexture> {
        const auto held = made.find(role);
        return held != made.end() ? held->second : nil;
    };
    return {.ground = plane(imaging_erosion_role_ground), .runoff = plane(imaging_erosion_role_runoff), .matter = plane(imaging_erosion_role_soil), .crust = plane(imaging_erosion_role_crust)};
}

auto erosion_bytes(const Domain& domain, const Relief_erosion& stated) -> Held_bytes {
    constexpr auto pyramid_share = 4.0 / 3.0;
    constexpr auto half4 = 4.0 * sizeof(std::uint16_t);
    const imaging_erosion asked{.domain = domain.relief, .process = stated};
    const auto levels = imaging_erosion_levels_of(&asked, static_cast<std::uint32_t>(domain.raster.width), static_cast<std::uint32_t>(domain.raster.height));
    const auto coarse = std::ldexp(1.0, -2 * static_cast<int>(levels.finest));
    const auto crust = simd_reduce_max(simd_make_float2(stated.ground.dissolving.x, stated.ground.dissolving.y)) > 0.0F ? 1.0 : 0.0;
    return {
        .kept = sizeof(simd_float4) + coarse * (half4 + sizeof(std::uint32_t) + crust * sizeof(simd_float2)),
        .working = pyramid_share * (half4 + coarse * (2.0 * (sizeof(simd_float4) + half4 + crust * sizeof(simd_float4)) + half4))
    };
}

auto transport(Recorder& recorder, id<MTLTexture> relief, id<MTLTexture> taken, const material_wash& wash, const Relief_domain& measured) -> id<MTLTexture> {
    constexpr auto sources = std::size_t{relief_planes};
    const auto extent = MTLSizeMake(relief.width, relief.height, 1U);
    const id<MTLTexture> flow = recorder.relief("relief_downslope", {recorder.image(MTLPixelFormatRG16Float, extent), relief}, wash.slope, measured);
    std::vector<id<MTLTexture> _Nullable> textures(2U * sources + 1U, nil);
    textures[0] = recorder.image(taken.pixelFormat, extent);
    textures[sources] = taken;
    textures[2U * sources] = flow;
    auto path = wash.path;
    path.channel = wash.lane;
    path.steps = path.steps > 0U ? path.steps : relief_directions;
    return recorder.relief("relief_transport", std::move(textures), path, measured);
}

}
