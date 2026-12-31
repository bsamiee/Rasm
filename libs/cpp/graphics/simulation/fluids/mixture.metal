#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/grid.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "graphics/simulation/domain.h"

#include "flow.h"
#include "frame.h"
#include "transport.hxx"

// --- [VALUES] --------------------------------------------------------------------------

constant uint mixture_followed [[function_constant(simulation_constant_followed)]];

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thickness(const Grid grid) -> float { return 0.35F * grid.narrowest(); }

auto phase(const Grid grid, const float share) -> float4 {
    const float inside = metal::clamp(share, FLT_EPSILON, 1.0F - FLT_EPSILON);
    return float4(share, thickness(grid) * metal::log(inside / (1.0F - inside)), 0.0F, 0.0F);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SOURCES]

[[kernel]] void simulation_mixture_feed(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    const metal::texture3d<float, metal::access::read> mixture [[texture(1)]],
    const metal::texture3d<float> faces [[texture(2)]],
    constant simulation_fluid_frame& step [[buffer(0)]],
    const device uchar* const rows [[buffer(1)]]) {
    const uint3 index = grid_index();
    const Grid grid = grid_over(step.domain, output);
    const float3 point = grid.center(int3(index));
    const float own = metal::is_null_texture(mixture) ? 0.0F : mixture.read(index).r;
    const auto supplied = [](const Fed& fed, const float held) {
        const float replaced = -expm1(-fed.share * fed.feed.active * metal::max(0.0F, fed.feed.source.replacement));
        return metal::mix(held, metal::saturate(fed.feed.source.fraction), replaced);
    };
    const bool open = metal::is_null_texture(faces) || faces.sample(tile_linear, grid.coordinate(float3(index) + 0.5F)).w > 0.0F;
    const float given = open && step.mixture.density > 0.0F ? fold_feeds(step, rows, grid, point, mixture_followed != 0U, own, supplied) : 0.0F;
    output.write(phase(grid, given), index);
}

// --- [TENSION]

[[kernel]] void simulation_mixture_skin(metal::texture3d<float, metal::access::write> skin [[texture(0)]],
    const metal::texture3d<float, metal::access::read> loads [[texture(1)]],
    const metal::texture3d<float> faces [[texture(2)]],
    const metal::texture3d<float, metal::access::read> matter [[texture(3)]],
    constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const int3 cell = int3(index);
    const Grid grid = grid_over(step.domain, loads);
    const float own = loads.read(index).w;
    const auto beside = [&](const int3 offset) {
        const int3 near = grid.around(cell + offset);
        const bool inside = grid.holds(near);
        const bool open = metal::any((offset < 0 && grid.open_below) || (offset > 0 && grid.open_above));
        const bool wet = inside ? metal::is_null_texture(faces) || faces.read(uint3(near)).w > 0.0F : open;
        return float2(inside && wet ? loads.read(uint3(near)).w : own, float(wet));
    };
    const auto deltas = collected<3U>([&](const uint axis) { return beside(axis_unit(axis)) - beside(-axis_unit(axis)); });
    const auto direction = [&](const uint lane) { return safe_normalize(along_axes([&](const uint axis) { return deltas[axis][lane]; }) / (2.0F * grid.spacing)); };
    const float3 normal = direction(0U);
    const float3 wall = direction(1U);
    const float3 tangent = safe_normalize(normal - metal::dot(normal, wall) * wall);
    const float angle = step.mixture.angle;
    const float3 tilted = metal::sin(angle) * tangent - metal::cos(angle) * wall;
    const auto dye = [&] { return block_mean<simulation_most_refinement>(Blocks::between(matter, loads), index, [&](const uint3 at) { return matter.read(at).z; }); };
    const float tension = step.mixture.tension / (1.0F + (step.mixture.saturation > 0.0F ? dye() / step.mixture.saturation : 0.0F));
    skin.write(float4(metal::length_squared(wall) > 0.0F && metal::length_squared(tangent) > 0.0F ? tilted : normal, tension), index);
}

// --- [TRANSPORT]

[[kernel]] void simulation_mixture_flux(metal::texture3d<float, metal::access::write> limits [[texture(0)]],
    metal::texture3d<float, metal::access::write> corrections [[texture(1)]],
    const metal::texture3d<float, metal::access::read> mixture [[texture(2)]],
    const metal::texture3d<float> velocity [[texture(3)]],
    const metal::texture3d<float> faces [[texture(4)]],
    const metal::texture3d<float, metal::access::read> provisional [[texture(5)]],
    const metal::texture3d<float, metal::access::read> pressure [[texture(6)]],
    const metal::texture3d<float, metal::access::read> loads [[texture(7)]],
    const metal::texture3d<float, metal::access::read> drained [[texture(8)]],
    constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const int3 cell = int3(index);
    const Grid grid = grid_over(step.domain, mixture);
    const Transport transport = Transport::of(step, grid, velocity, faces, provisional, pressure, loads);
    const auto fraction = [&](const int3 at) { return grid.holds(at) ? mixture.read(uint3(at)).r : 0.0F; };
    const auto gradient = [&](const int3 at, const float own) { return volume_slope(grid.spacing, [&](const int3 offset) { return grid.beside(at, offset, own, fraction); }); };
    const auto across = [&](const int3 at, const uint axis) {
        const Exchange met = transport.boundary(at, axis);
        const int3 donor = met.carried > 0.0F ? met.lower : met.upper;
        const float amount = grid.holds(donor) ? met.carried / metal::max(1.0F, drained.read(uint3(donor)).r) : 0.0F;
        const float upwind = amount * fraction(donor);
        const auto corrected = [&] {
            const float spacing = grid.spacing[axis];
            const float upper = fraction(met.upper);
            const float lower = fraction(met.lower);
            const float mean = 0.5F * (lower + upper);
            const float slope = (upper - lower) / spacing;
            const float3 along = float3(axis_unit(axis));
            const float3 change = 0.5F * (gradient(met.lower, lower) + gradient(met.upper, upper));
            const float direction = safe_normalize(change + along * (slope - change[axis]))[axis];
            const float mobility = metal::max(metal::abs(amount), 1.0F / float(step.parts)) * grid.narrowest() / spacing;
            const float restoring = met.interior * mobility * (mean * (1.0F - mean) * direction - thickness(grid) * slope);
            return amount * mean - upwind + restoring;
        };
        return float2(upwind, met.interior > 0.0F ? corrected() : 0.0F);
    };
    const auto low = collected<3U>([&](const uint axis) { return across(cell, axis); });
    const auto budget = [](const float2 flux) { return float3(flux.x, metal::max(flux.y, 0.0F), metal::max(-flux.y, 0.0F)); };
    const float3 sums =
        fold(Steps<3U>(), float3(fraction(cell), 0.0F, 0.0F), [&](const uint axis, const float3 held) { return held + budget(low[axis]) + budget(-across(cell + axis_unit(axis), axis)); });
    const float2 space = metal::max(float2(1.0F - sums.x, sums.x), 0.0F);
    limits.write(float4(sums.x, metal::saturate(safe_div(space, sums.yz, float2(1.0F))), 0.0F), index);
    corrections.write(float4(along_axes([&](const uint axis) { return low[axis].y; }), 0.0F), index);
}

[[kernel]] void simulation_mixture_carry(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    const metal::texture3d<float, metal::access::read> limits [[texture(1)]],
    const metal::texture3d<float, metal::access::read> corrections [[texture(2)]],
    constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Grid grid = grid_over(step.domain, output);
    const int3 cell = int3(index);
    const auto accepted = [&](const int3 at, const uint axis) {
        const int3 upper = grid.around(at);
        const int3 lower = grid.around(at - axis_unit(axis));
        const auto inside = [&] {
            const float flux = corrections.read(uint3(upper))[axis];
            const float2 receive = limits.read(uint3(upper)).yz;
            const float2 give = limits.read(uint3(lower)).zy;
            return flux * metal::min(receive, give)[flux > 0.0F ? 0U : 1U];
        };
        return grid.holds(upper) && grid.holds(lower) ? inside() : 0.0F;
    };
    const float3 delta = along_axes([&](const uint axis) { return accepted(cell, axis) - accepted(cell + axis_unit(axis), axis); });
    output.write(phase(grid, limits.read(index).x + metal::dot(delta, 1.0F)), index);
}
