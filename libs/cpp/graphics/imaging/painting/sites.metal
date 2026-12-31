#include <metal_stdlib>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

#include "sites.hxx"

// --- [VALUES] --------------------------------------------------------------------------

constant bool summing_moments [[function_constant(sites_constant_moments)]];

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PLACES]

[[kernel]] void imaging_sites_along_rows(metal::texture2d<uint, metal::access::write> sites [[texture(0)]],
    metal::texture2d<float, metal::access::read> stripes [[texture(1)]],
    metal::texture2d<float, metal::access::read> waves [[texture(2)]],
    constant Stripe_pass& pass [[buffer(0)]]) {
    struct Claim {
        float2 place;
        float2 across;
        float along;
        float rank;
    };

    constexpr uint window = 5U;
    constexpr float overlap = 0.25F;
    const Rectilinear_axes axes = pass.axes;
    const Site_table table{texture_extent(sites), float2(axes.whole)};
    const uint2 position = grid_position();
    const int2 last = int2(table.texels) - 1;
    const auto claimed = [&](const int2 cell) {
        const auto found = [&] {
            const float4 held = waves.read(uint2(cell));
            const Stripe_wave wave = Stripe_wave::of(held, pass.rows.stagger, axes.aspect(float2(cell) + 0.5F));
            const float2 phases = stripes.read(uint2(cell)).xy;
            const float2 away = metal::rint(phases) - phases;
            const float2 offset = safe_div(away.x * float2(wave.along.y, -wave.along.x) + away.y * float2(-wave.across.y, wave.across.x), float2(wedge(wave.across, wave.along)), float2(INFINITY));
            const float outside = 0.5F * safe_div(1.0F, metal::length(wave.across));
            const float2 least = -0.5F - metal::select(float2(overlap), float2(outside), cell == 0);
            const float2 most = 0.5F + metal::select(float2(overlap), float2(outside), cell == last);
            const bool owns = held.z > 0.0F && metal::all(offset >= least && offset <= most);
            return Claim{float2(cell) + 0.5F + offset, held.xy, held.z, owns ? metal::max(metal::abs(offset.x), metal::abs(offset.y)) : INFINITY};
        };
        return metal::all(cell >= 0 && cell <= last) ? found() : Claim{float2(0.0F), float2(0.0F), 0.0F, INFINITY};
    };
    const Claim own = claimed(int2(position));
    const float room = 0.5F * safe_div(1.0F, metal::max(metal::length(own.across), own.along));
    const auto alone = [&] {
        constexpr uint center = window * window / 2U;
        return fold(
            Steps<window * window>(),
            true,
            [&](const uint index, const bool) {
                const Claim other = index == center ? own : claimed(int2(position) + int2(uint2(index % window, index / window)) - int(window / 2U));
                return !((other.rank < own.rank || (other.rank == own.rank && index < center)) && metal::distance(other.place, own.place) < room);
            },
            [](const bool held) { return held; });
    };
    const auto laid = [&] {
        const float2 scale = axes.scale(graphics::shading::sample_position(position));
        const float2 across = own.across / scale;
        const float2 half_extent = 0.5F * float2(metal::sqrt(scale.x * scale.y) / own.along, 1.0F / metal::length(across));
        const uint2 mark = as_type<uint2>(int2(metal::rint(stripes.read(position).xy)));
        return table.stored({axes.place(own.place), half_extent, metal::normalize(float2(across.y, -across.x)), pcg(uint3(mark, 0U)).x >> 16U});
    };
    sites.write(own.rank < INFINITY && alone() ? laid() : uint4(0U), position);
}

[[kernel]] void imaging_site_claims(
    metal::texture2d<uint, metal::access::read> sites [[texture(0)]], device metal::atomic_uint* const claims [[buffer(0)]], constant Site_ground& stated [[buffer(1)]]) {
    const Site_ground ground = stated;
    const uint2 position = grid_position();
    const Site_table table{texture_extent(sites), float2(ground.axes.whole)};
    const Laid_site own = table.read(sites, position);
    const int2 cell = ground.cell(own.middle);
    const auto claim = [&] { return metal::atomic_fetch_max_explicit(claims + uint(cell.y) * ground.extent().x + uint(cell.x), table.number(position), metal::memory_order_relaxed); };
    static_cast<void>(own.laid() && ground.holds(cell) ? claim() : 0U);
}

[[kernel]] void imaging_site_owners(metal::texture2d<uint, metal::access::write> owners [[texture(0)]],
    metal::texture2d<uint, metal::access::read> sites [[texture(1)]],
    metal::texture2d<uint, metal::access::read> found [[texture(2)]],
    metal::texture2d<float, metal::access::read> contours [[texture(3)]],
    const device uint* const claims [[buffer(0)]],
    constant Site_ground& stated [[buffer(1)]]) {
    const Site_ground ground = stated;
    const uint2 position = grid_position();
    const Site_table table{texture_extent(sites), float2(ground.axes.whole)};
    const auto owner = [&](const uint2 at) { return metal::is_null_texture(found) ? claims[at.y * ground.extent().x + at.x] : found.read(at).x; };
    owners.write(uint4(table.nearest(sites, Contours::over(contours, table.whole), ground, ground.middle(position), owner)), position);
}

// --- [SUMS]

[[kernel]] void imaging_numbered_sums(metal::texture2d<float, metal::access::read> values [[texture(0)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(1)]],
    device Numbered_sum* sums [[buffer(0)]],
    constant Site_ground& stated [[buffer(1)]]) {
    struct Run {
        uint number;
        long4 total;
    };

    constexpr float brightest = float(HALF_MAX);
    const Site_ground ground = stated;
    const uint2 at = grid_position();
    const uint first = at.x * sites_strip;
    const auto value = [&](const uint2 pixel) {
        const float4 held = read_or(values, pixel, float4(1.0F));
        const float4 found = summing_moments ? ground.moments(pixel, held.rg) : held;
        return present(found) ? long4(metal::rint(metal::clamp(found, -brightest, brightest) / numbered_step)) : long4(0);
    };
    const auto closed = [&](const Run run) {
        return run.number != 0U ? each(Steps<sites_lanes>(), [&](const uint lane) { return add_wide(sums[run.number - 1U].lanes[lane], run.total[lane]); }) : 0U;
    };
    const Run last = fold(Steps<sites_strip>(metal::subsat(ground.columns, first)), Run{0U, long4(0)}, [&](const uint step, const Run run) {
        const uint2 pixel(first + step, at.y);
        const uint raw = numbers.read(pixel + ground.margin).x;
        const uint number = raw - 1U < ground.count ? raw : 0U;
        const long4 own = number != 0U ? value(pixel) : long4(0);
        const auto next = [&] {
            closed(run);
            return Run{number, own};
        };
        return number == run.number ? Run{number, run.total + own} : next();
    });
    closed(last);
}
