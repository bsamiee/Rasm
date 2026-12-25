#include "graphics/shading/gradient_noise.h"

#include "graphics/effects/simulation/combustion.h"
#include "graphics/effects/simulation/particles.h"
#include "graphics/shading/numerics/reservation.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto born(constant particle_step& step, constant fluid_source& source, const uint index) -> particle {
    constexpr uint attempts = 8U;
    const uint seed = pcg(uint3(index, as_type<uint>(step.time), step.seed)).x;
    const float3 extent(source.shape.extent);
    const float width = metal::length(extent) * FLT_EPSILON;
    struct Trial {
        float3 point;
        bool inside;
    };
    const Trial trial = fold(0U, attempts, 1U, Trial{float3(source.shape.center), false}, [&](const uint attempt, const Trial) {
        const float3 draw = unit_draws(int4(int(attempt), 0, 0, 0), seed).xyz;
        const float3 point = float3(source.shape.center) + turned(float4(source.shape.turn), (2.0F * draw - 1.0F) * extent);
        return Trial{point, occupied(source.shape, point, width) > 0.5F};
    }, [](const Trial held) { return !held.inside; });
    const float4 spread = normal_draws(int4(0, 1, 0, 0), seed);
    const float4 push = normal_draws(int4(0, 2, 0, 0), seed);
    const particle_birth birth = step.birth;
    return {.position = trial.point,
        .age = 0.0F,
        .velocity = float3(source.velocity) + birth.scatter * push.xyz,
        .life = birth.life * metal::exp(birth.life_spread * spread.x),
        .diameter = birth.diameter * metal::exp(birth.diameter_spread * spread.y),
        .temperature = birth.temperature,
        .seed = seed,
        .reserved = 0U};
}

inline auto carried(constant particle_step& step, const Flow flow, const particle grain) -> particle {
    const float3 place = float3(grain.position) / flow.grid.spacing;
    const float3 air = metal::is_null_texture(flow.velocity) ? float3(step.wind) : flow(place);
    const float3 current(grain.velocity);
    const particle_material material = step.material;
    const float mass_per_area = material.density * grain.diameter;
    const float reynolds = step.air_density * metal::length(air - current) * grain.diameter / step.air_viscosity;
    const float grip = 18.0F * step.air_viscosity * (1.0F + 0.15F * metal::powr(reynolds, 0.687F)) / (mass_per_area * grain.diameter);
    const float3 velocity = (current + step.interval * (float3(step.gravity) + grip * air)) / (1.0F + step.interval * grip);
    const float3 moved = float3(grain.position) + step.interval * velocity;
    const float3 touched = moved / flow.grid.spacing;
    const auto rise = [&](const uint axis) {
        const float3 along = float3(axis_unit(axis));
        return (flow.open(touched + along) - flow.open(touched - along)) / flow.grid.spacing[axis];
    };
    const float3 size(step.domain.size);
    const float3 leaving = metal::select(float3(0.0F), float3(1.0F), (moved < 0.0F) & !flow.grid.open_below) - metal::select(float3(0.0F), float3(1.0F), (moved > size) & !flow.grid.open_above);
    const bool solid = flow.open(touched) < 0.5F;
    const bool blocked = solid || metal::any(leaving != 0.0F);
    const float3 normal = blocked ? safe_normalize(solid ? along_axes(rise) : leaving) : float3(0.0F);
    const float into = metal::min(metal::dot(velocity, normal), 0.0F);
    const float3 rebound = blocked ? (velocity - into * normal) * (1.0F - material.grip) - material.bounce * into * normal : velocity;
    const float cooling = 18.0F * stefan_boltzmann * material.emissivity * step.interval / (mass_per_area * material.heat_capacity);
    const float hot = grain.temperature;
    const float cooled = metal::max(hot * metal::powr(metal::fma(cooling, hot * hot * hot, 1.0F), -1.0F / 3.0F), metal::min(hot, step.air_temperature));
    return {.position = blocked ? float3(grain.position) : moved,
        .age = grain.age + step.interval,
        .velocity = rebound,
        .life = grain.life,
        .diameter = grain.diameter,
        .temperature = cooled,
        .seed = grain.seed,
        .reserved = 0U};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void particle_motion(device particle* particles [[buffer(0)]],
    constant particle_step& step [[buffer(1)]],
    constant fluid_source& source [[buffer(2)]],
    device uint* alive [[buffer(3)]],
    device metal::atomic_uint& count [[buffer(4)]],
    const Grid_field velocity [[texture(0)]],
    const Grid_field faces [[texture(1)]]) {
    const uint index = grid_index().x;
    const Grid grid = metal::is_null_texture(velocity) ? Grid::of(step.domain, int3(1)) : Grid::of(step.domain, velocity);
    const Flow flow{grid, velocity, faces, float3(step.wind)};
    const particle held = particles[index];
    const bool starts = (index + step.capacity - step.first) % step.capacity < step.born;
    const particle next = starts ? born(step, source, index) : held.life > 0.0F ? carried(step, flow, held) : held;
    const float3 point(next.position);
    const float3 size(step.domain.size);
    const bool left = metal::any(((point < 0.0F) & grid.open_below) | ((point > size) & grid.open_above));
    const bool living = next.life > next.age && !left;
    const uint slot = reserved(count, uint(living));
    particles[index] = living ? next : particle{};
    living ? void(alive[slot] = index) : void();
}
