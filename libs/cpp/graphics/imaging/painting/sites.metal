#include <metal_stdlib>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "sites.hpp"

// --- [VALUES] --------------------------------------------------------------------------

constant bool summing_moments [[function_constant(sites_constant_moments)]];

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PLACES]

[[kernel]] void imaging_sites_along_rows(metal::texture2d<uint, metal::access::write> sites [[texture(0)]],
    metal::texture2d<float, metal::access::read> stripes [[texture(1)]],
    metal::texture2d<float, metal::access::read> waves [[texture(2)]],
    constant Site_layout& layout [[buffer(0)]]) {
    struct Claim {
        float2 place;
        float2 across;
        float along;
        float rank;
    };

    constexpr uint window = 5U;
    constexpr float overlap = 0.25F;
    const Site_table table(texture_extent(sites), layout.extent);
    const int2 position = int2(grid_position());
    const auto claimed = [&](const int2 cell) {
        const auto found = [&] {
            const float4 held = waves.read(uint2(cell));
            const Stripe_wave wave = Stripe_wave::of(held, layout.stagger);
            const float2 phases = stripes.read(uint2(cell)).xy;
            const float2 away = metal::rint(phases) - phases;
            const float2 offset = safe_div(away.x * float2(wave.along.y, -wave.along.x) + away.y * float2(-wave.across.y, wave.across.x), float2(wedge(wave.across, wave.along)), float2(INFINITY));
            const float outside = 0.5F * safe_div(1.0F, metal::length(wave.across));
            const float2 least = -0.5F - metal::select(float2(overlap), float2(outside), cell == 0);
            const float2 most = 0.5F + metal::select(float2(overlap), float2(outside), cell == table.texels - 1);
            const bool owns = held.z > 0.0F && metal::all(offset >= least && offset <= most);
            return Claim{float2(cell) + 0.5F + offset, held.xy, held.z, owns ? metal::max(metal::abs(offset.x), metal::abs(offset.y)) : INFINITY};
        };
        return table.holds(cell) ? found() : Claim{float2(0.0F), float2(0.0F), 0.0F, INFINITY};
    };
    const Claim own = claimed(position);
    const float room = 0.5F * safe_div(1.0F, metal::max(metal::length(own.across), own.along));
    const auto alone = [&] {
        return fold(
            Steps<window * window>(),
            true,
            [&](const uint index, const bool) {
                const Claim other = claimed(position + int2(uint2(index % window, index / window)) - int(window / 2U));
                const bool earlier = other.rank < own.rank || (other.rank == own.rank && index < window * window / 2U);
                return !(earlier && metal::distance(other.place, own.place) < room);
            },
            [](const bool held) { return held; });
    };
    const auto laid = [&] {
        const float2 across = own.across / table.scale;
        const float2 course = metal::normalize(float2(own.across.y, -own.across.x));
        const float2 half_extent = 0.5F * float2(metal::length(course * table.scale) / own.along, 1.0F / metal::length(across));
        const uint2 mark = as_type<uint2>(int2(metal::rint(stripes.read(uint2(position)).xy)));
        return table.stored({own.place * table.scale, half_extent, metal::normalize(float2(across.y, -across.x)), pcg(uint3(mark, 0U)).x >> 16U});
    };
    sites.write(own.rank < INFINITY && alone() ? laid() : uint4(0U), uint2(position));
}

[[kernel]] void imaging_site_owners(metal::texture2d<uint, metal::access::write> owners [[texture(0)]],
    metal::texture2d<uint, metal::access::read> sites [[texture(1)]],
    metal::texture2d<uint, metal::access::read> found [[texture(2)]],
    metal::texture2d<float, metal::access::read> contours [[texture(3)]],
    constant Site_layout& layout [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Site_table table(texture_extent(sites), layout.extent);
    const auto owner = [&](const int2 at) {
        const auto own = [&] { return sites.read(uint2(at)).z != 0U ? table.number(at) : 0U; };
        return metal::is_null_texture(found) ? own() : found.read(uint2(at)).x;
    };
    owners.write(uint4(table.nearest(sites, Contours::over(contours, table.extent), table.middle(int2(position)), int(layout.stride), owner)), position);
}

// --- [SUMS]

[[kernel]] void imaging_numbered_sums(metal::texture2d<float, metal::access::read> values [[texture(0)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(1)]],
    device Numbered_sum* sums [[buffer(0)]],
    constant uint& count [[buffer(1)]]) {
    struct Run {
        uint number;
        long4 total;
    };

    constexpr float brightest = HALF_MAX;
    const uint2 at = grid_position();
    const uint first = at.x * uint(sites_strip);
    const auto value = [&](const uint2 pixel) {
        const float4 held = metal::is_null_texture(values) ? float4(1.0F) : values.read(pixel);
        const float4 found = summing_moments ? float4(held.r * shading::sample_position(pixel), held.rg) : held;
        return present(found) ? long4(metal::rint(metal::clamp(found, -brightest, brightest) / numbered_step)) : long4(0);
    };
    const auto closed = [&](const Run run) {
        return run.number - 1U < count ? each(Steps<uint(sites_lanes)>(), [&](const uint lane) { return add_wide(sums[run.number - 1U].lanes[lane], run.total[lane]); }) : 0U;
    };
    const Run last = fold(Steps<uint(sites_strip)>(metal::subsat(numbers.get_width(), first)), Run{0U, long4(0)}, [&](const uint step, const Run run) {
        const uint2 pixel(first + step, at.y);
        const uint number = numbers.read(pixel).x;
        return number == run.number ? Run{number, run.total + value(pixel)} : (closed(run), Run{number, value(pixel)});
    });
    closed(last);
}
