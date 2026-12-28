#include "domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void simulation_clear(Grid_output output [[texture(0)]]) { output.write(float4(0.0F), grid_index()); }

[[kernel]] void simulation_walls(Grid_output faces [[texture(0)]],
    Grid_output walls [[texture(1)]],
    Grid_output skins [[texture(2)]],
    constant simulation_standing& standing [[buffer(0)]],
    const device simulation_body* bodies [[buffer(1)]]) {
    constexpr float skin_cells = 3.0F;

    struct Met {
        float4 closed;
        float3 covered;
        float3 velocity;
        float3 skin;
        float resistance;
    };

    const uint3 index = grid_index();
    const Grid grid = Grid::of(standing.domain, faces);
    const float width = grid.narrowest();
    const float3 middle = grid.center(int3(index));
    const auto below = [&](const uint axis) { return middle - 0.5F * float3(axis_unit(axis)) * grid.spacing; };
    const Met met = fold(Steps<simulation_most_bodies>(standing.bodies), Met{float4(0.0F), float3(0.0F), float3(0.0F), float3(0.0F), 0.0F}, [&](const uint at, const Met held) {
        const simulation_body stated = bodies[at];
        const simulation_body body = stated.openness > 0.0F ? stated : with<&simulation_body::shape>(stated, resolved_shape(stated.shape, grid));
        const float4 share(along_axes([&](const uint axis) { return occupied(body.shape, below(axis), width); }), occupied(body.shape, middle, width));
        const auto passing = [&](const uint axis) { return (float3(body.velocity) + metal::cross(float3(body.spin), below(axis) - float3(body.shape.center)))[axis]; };
        const float3 deep = metal::select(float3(INFINITY), 2.0F * float3(body.shape.extent), grid.cells > 1);
        const float resistance = body.openness > 0.0F ? -metal::log(metal::min(body.openness, 1.0F)) / metal::min3(deep.x, deep.y, deep.z) : 0.0F;
        const float contact = body.warming > 0.0F ? metal::saturate(2.0F * occupied(body.shape, middle, skin_cells * width)) : 0.0F;
        return Met{
            body.openness > 0.0F ? held.closed : metal::max(held.closed, share),
            metal::max(held.covered, share.xyz),
            metal::select(held.velocity, along_axes(passing), share.xyz > held.covered),
            contact > held.skin.y ? contact * float3(body.temperature - standing.rest, 1.0F, body.warming) : held.skin,
            metal::max(held.resistance, share.w * resistance)
        };
    });
    faces.write(1.0F - met.closed, index);
    metal::is_null_texture(walls) ? void() : walls.write(float4(met.velocity, met.resistance), index);
    metal::is_null_texture(skins) ? void() : skins.write(float4(met.skin, 0.0F), index);
}
