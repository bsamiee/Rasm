#include "domain.h"
#include "followed_rows.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint walls_followed [[function_constant(simulation_constant_followed)]];

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void simulation_clear(metal::texture3d<float, metal::access::write> output [[texture(0)]]) { output.write(float4(0.0F), grid_index()); }

[[kernel]] void simulation_walls(metal::texture3d<float, metal::access::write> faces [[texture(0)]],
    metal::texture3d<float, metal::access::write> walls [[texture(1)]],
    metal::texture3d<float, metal::access::write> skins [[texture(2)]],
    constant simulation_standing& standing [[buffer(0)]],
    const device uchar* const rows [[buffer(1)]]) {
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
    const Met open{float4(0.0F), float3(0.0F), float3(0.0F), float3(0.0F), 0.0F};
    const Met met = fold_chain<simulation_most_bodies>(rows, standing.bodies, open, [&](const device uchar* const row, const Met held) {
        const simulation_body stated = row_record<simulation_body>(row);
        const auto taken = [&](const float3 point) {
            return walls_followed != 0U ? row_followed(row, stated, stated.shape, cell_site(grid, point, standing.time, standing.interval)) : Followed_row<simulation_body>{stated, float4(1.0F)};
        };
        const auto within = [&](const float3 point, const float reach) {
            const auto [body, followed] = taken(point);
            return occupied(body.openness > 0.0F ? body.shape : resolved_shape(body.shape, grid), point, reach, followed);
        };
        const simulation_body body = taken(middle).record;
        const float4 share(along_axes([&](const uint axis) { return within(below(axis), width); }), within(middle, width));
        const auto passing = [&](const uint axis) { return (float3(body.velocity) + metal::cross(float3(body.spin), below(axis) - float3(body.shape.center)))[axis]; };
        const float3 deep = metal::select(float3(INFINITY), 2.0F * float3(body.shape.extent), grid.cells > 1);
        const float resistance = body.openness > 0.0F ? -metal::log(metal::min(body.openness, 1.0F)) / metal::min3(deep.x, deep.y, deep.z) : 0.0F;
        const float contact = body.warming > 0.0F ? metal::saturate(2.0F * within(middle, skin_cells * width)) : 0.0F;
        return Met{
            body.openness > 0.0F ? held.closed : metal::max(held.closed, share),
            metal::max(held.covered, share.xyz),
            metal::select(held.velocity, along_axes(passing), share.xyz > held.covered),
            contact > held.skin.y ? contact * float3(body.temperature, 1.0F, body.warming) : held.skin,
            metal::max(held.resistance, share.w * resistance)
        };
    });
    faces.write(1.0F - met.closed, index);
    metal::is_null_texture(walls) ? void() : walls.write(float4(met.velocity, met.resistance), index);
    metal::is_null_texture(skins) ? void() : skins.write(float4(met.skin, 0.0F), index);
}
