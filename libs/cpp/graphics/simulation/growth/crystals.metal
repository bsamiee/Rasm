#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"

#include "crystals.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float pitch = 0.8F;
constexpr constant float anisotropy = 0.01F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Front {
    Grid grid;
    metal::texture3d<float, metal::access::read> state;
    metal::texture3d<float, metal::access::read> walls;
    int3 cell;
    float rotation;

    auto read(const int2 offset) const -> float4 {
        const int3 at = grid.around(cell + int3(offset, 0));
        const float4 value = state.read(uint3(grid.holds(at) && is_open(walls, uint3(at)) ? at : cell));
        return float4(2.0F * value.x - 1.0F, value.yzw);
    }

    auto flux(const float2 slope) const -> float2 {
        const float angle = 6.0F * (metal::precise::atan2(slope.y, slope.x) - rotation);
        const float energy = 1.0F + anisotropy * metal::cos(angle);
        const float change = -6.0F * anisotropy * metal::sin(angle);
        return (energy * energy - 1.0F) * slope + energy * change * float2(-slope.y, slope.x);
    }

    auto advance(const float2 held, const float sticking, const float rough) const -> float2 {
        constexpr float diffusion = 3.0F;
        constexpr float coupling = diffusion / 0.6267F;
        const float2 center(2.0F * held.x - 1.0F, held.y);
        const float2 west = read(int2(-1, 0)).xy;
        const float2 east = read(int2(1, 0)).xy;
        const float2 south = read(int2(0, -1)).xy;
        const float2 north = read(int2(0, 1)).xy;
        const float3 corners = fold(Steps<4U>(), float3(0.0F), [&](const uint index, const float3 sum) {
            const int2 side = 2 * int2(uint2(index & 1U, index >> 1U)) - 1;
            const float2 corner = read(side).xy;
            const float difference = (side.x > 0 ? east.x : west.x) - (side.y > 0 ? north.x : south.x);
            const float2 slope = float2(side) * (corner.x - center.x + float2(difference, -difference)) / (2.0F * pitch);
            return sum + float3(corner, metal::dot(float2(side), flux(slope)));
        });
        const float2 laplace = (4.0F * (north + south + east + west) + corners.xy - 20.0F * center) / (6.0F * pitch * pitch);
        const float angle = metal::precise::atan2(north.x - south.x, east.x - west.x) - rotation;
        const float away = metal::min(1.0F, metal::length(float2(metal::cos(3.0F * angle), 0.02F)));
        const float barrier = 0.145F / diffusion * (1.0F / metal::mix(sticking, 1.0F, away) - 1.0F);
        const float energy = 1.0F + anisotropy * metal::cos(6.0F * angle);
        const float time = energy * energy + coupling / 0.8839F * barrier;
        const float edge = 1.0F - center.x * center.x;
        const float change = (laplace.x + corners.z / (2.0F * pitch) + edge * (center.x + coupling * (held.y + rough) * edge)) / time;
        return float2(0.5F * change, diffusion * laplace.y);
    }

    auto reached() const -> float {
        const float distance = fold(Steps<8U>(), INFINITY, [&](const uint side, const float least) {
            const int2 offset = surrounding_step(side);
            const float before = read(offset).w;
            return before >= 0.0F ? metal::min(least, before + metal::length(float2(offset) * grid.spacing.xy)) : least;
        });
        return metal::isfinite(distance) ? distance : 0.0F;
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void simulation_crystal_seed(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::write> height [[texture(1)]],
    metal::texture3d<float> seeds [[texture(2)]],
    metal::texture3d<float, metal::access::read> walls [[texture(3)]],
    constant simulation_crystal_step& step [[buffer(0)]]) {
    const uint3 at = grid_index();
    const Grid grid = grid_over(step.domain, output);
    const float3 point = float3(at) + 0.5F;
    const float distance = pitch * metal::length(point.xy - 0.5F * float2(grid.cells.xy));
    const float nucleus = 0.5F + 0.5F * metal::precise::tanh((5.0F - distance) * M_SQRT1_2_F);
    const float ice = is_open(walls, at) ? metal::saturate(pictured(seeds, grid, point, float4(nucleus)).x) : 0.0F;
    output.write(float4(ice, ice > 0.5F ? 0.0F : step.parameters.drive, step.time - step.interval, ice > 0.5F ? 0.0F : -1.0F), at);
    height.write(float4(ice * grid.narrowest()), at);
}

[[kernel]] void simulation_crystal_grow(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::write> height [[texture(1)]],
    metal::texture3d<float, metal::access::read> state [[texture(2)]],
    metal::texture3d<float, metal::access::read> thickness [[texture(3)]],
    metal::texture3d<float> vapor [[texture(4)]],
    metal::texture3d<float, metal::access::read> walls [[texture(5)]],
    constant simulation_crystal_growth& growth [[buffer(0)]]) {
    const uint3 at = grid_index();
    const Grid grid = grid_over(growth.step.domain, output);
    const simulation_crystal_parameters ice = growth.step.parameters;
    const Front front{grid, state, walls, int3(at), ice.rotation};
    const float4 here = state.read(at);
    const float feed = metal::max(0.0F, pictured(vapor, grid, float3(at) + 0.5F, float4(1.0F)).x);
    const float saturation = ice.vapor * feed * metal::clamp(here.y / ice.drive, 0.004F, 1.0F);
    const float2 kinetics = metal::exp(-metal::min(float2(growth.barriers) / metal::max(saturation, FLT_EPSILON), float2(9.0F, 20.0F)));
    const float time = growth.step.time;
    const uint draw = branch(ice.seed, uint(metal::floor(metal::max(time, 0.0F) * ice.pace / 3.0F)));
    const float variation = ice.noise > 0.0F ? ice.noise * gradient_noise(float2(at.xy) * (pitch / 4.0F), draw) : 0.0F;
    const bool open = is_open(walls, at);
    const float dt = open ? growth.step.interval * ice.pace : 0.0F;
    const float2 rate = dt > 0.0F ? front.advance(here.xy, kinetics.x, variation) : float2(0.0F);
    const float solid = open ? metal::saturate(here.x + (saturation > 0.0F ? dt * rate.x : 0.0F)) : 0.0F;
    const float aspect = metal::max(1.0F, kinetics.y / metal::max(kinetics.x, FLT_EPSILON));
    const float basal = saturation > 0.0F ? metal::min(1.0F, 0.02F * kinetics.y * aspect) * metal::max(here.y, 0.0F) * here.x : 0.0F;
    const float left = here.y + dt * (rate.y - basal) - (solid - here.x);
    const float supplied = metal::mix(ice.drive * feed, left, metal::exp(-ice.supply * growth.step.interval));
    const bool border = metal::any((at.xy == 0U || at.xy + 1U == uint2(grid.cells.xy)) && !grid.joined.xy);
    const float distance = here.w >= 0.0F ? here.w : solid > 0.5F ? front.reached() : -1.0F;
    output.write(float4(solid, border ? ice.drive * feed : supplied, here.w >= 0.0F ? here.z : time, distance), at);
    const float width = grid.narrowest() / pitch;
    height.write(float4(open ? thickness.read(at).x + width * dt * basal : 0.0F), at);
}
