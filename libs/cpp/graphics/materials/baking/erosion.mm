#include "erosion.hpp"

#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <utility>
#include <vector>

#include "graphics/imaging/relief/transport.h"
#include "graphics/scheduling/operations.hpp"
#include "graphics/scheduling/plan.hpp"

using graphics::scheduling::Bound;
using graphics::scheduling::planner_of;
using graphics::scheduling::required;

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto erode(Recorder& recorder, const material_given& given, id<MTLTexture> relief, id<MTLTexture> _Nullable sky, const Relief_erosion& stated, const Erosion_ground& found) -> Erosion_maps {
    const auto raster = recorder.domain.raster;
    const auto mesh = borrowed(given.mesh);
    const auto openness = [&] {
        constexpr MTLTextureSwizzleChannels channels{.alpha = MTLTextureSwizzleBlue};
        return required(levels_of(mesh, 0U, 1U, channels), nil, "the mesh has no view of sky openness");
    };
    const auto bit = [](imaging_erosion_role role) static { return std::uint64_t{1U} << role; };
    const std::array<std::pair<imaging_erosion_role, id<MTLTexture> _Nullable>, 10U> supplied{
        {{imaging_erosion_role_levels, relief},
            {imaging_erosion_role_sky, sky == nil && mesh != nil ? recorder.storing.kept(openness) : sky},
            {imaging_erosion_role_supply, borrowed(given.supply)},
            {imaging_erosion_role_hardness, found.hardness != nil ? found.hardness : borrowed(given.hardness)},
            {imaging_erosion_role_pores, found.pores},
            {imaging_erosion_role_damp, found.moisture},
            {imaging_erosion_role_loose, found.loose},
            {imaging_erosion_role_grains, found.matter},
            {imaging_erosion_role_bed, found.base},
            {imaging_erosion_role_sources, found.sources}}
    };
    std::array<Bound, imaging_erosion_role_crust + 1U> planes{};
    std::ranges::for_each(supplied, [&](const auto& plane) { planes[plane.first].resource = plane.second; });
    const imaging_erosion asked{.domain = recorder.domain.relief, .process = stated};
    const auto taken = found.sources != nil ? bit(imaging_erosion_role_crust) : 0U;
    recorder.run(
        {.planner = planner_of(imaging_erosion_plan),
            .record = &asked,
            .request =
                {.width = static_cast<std::uint32_t>(raster.width),
                    .height = static_cast<std::uint32_t>(raster.height),
                    .wanted = bit(imaging_erosion_role_ground) | bit(imaging_erosion_role_runoff) | bit(imaging_erosion_role_soil) | taken},
            .resources = planes});
    const auto plane = [&](imaging_erosion_role role) { return static_cast<id<MTLTexture>>(planes[role].resource); };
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
