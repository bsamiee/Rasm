#include "graphics/effects/simulation/combustion.h"
#include "graphics/effects/simulation/fluids.h"
#include "graphics/effects/simulation/particles.h"
#include "graphics/shading/numerics/reservation.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto born(constant particle_step& step, constant fluid_source& source, const uint index) -> particle {
    constexpr uint attempts = 32U;
    const uint seed = pcg(uint3(index, as_type<uint>(step.time), step.seed)).x;
    const float3 center(source.shape.center);
    const float3 extent(source.shape.extent);
    const float width = metal::max(16.0F * FLT_EPSILON * (metal::length(extent) + metal::length(center)), FLT_MIN);

    struct Trial {
        float3 point;
        bool inside;
    };

    const Trial trial = fold(
        Steps<attempts>(),
        Trial{center, false},
        [&](const uint attempt, const Trial) {
            const float4 draw = unit_draws(int4(int(attempt), 0, 0, 0), seed);
            const float3 point = center + rotated(source.shape.turn, (2.0F * draw.xyz - 1.0F) * extent);
            return Trial{point, occupied(source.shape, point, width) > draw.w};
        },
        [](const Trial held) { return !held.inside; });
    const float4 spread = normal_draws(int4(0, 1, 0, 0), seed);
    const float4 push = normal_draws(int4(0, 2, 0, 0), seed);
    const particle_birth birth = step.birth;
    return {
        .position = trial.point,
        .age = 0.0F,
        .velocity = float3(source.velocity) + birth.scatter * push.xyz,
        .life = trial.inside ? birth.life * metal::exp(birth.life_spread * spread.x) : 0.0F,
        .diameter = birth.diameter * metal::exp(birth.diameter_spread * spread.y),
        .temperature = birth.temperature,
        .seed = seed,
        .reserved = 0U
    };
}

inline auto carried(constant particle_step& step, const Flow flow, const Grid sides, const particle grain) -> particle {
    constexpr float air_heat_capacity = 1005.0F;
    constexpr float prandtl = 0.71F;
    constexpr float stokes_drag = 24.0F;
    constexpr float blunt_drag = 0.44F;
    constexpr float inertial_drag = 0.15F;
    constexpr float inertial_power = 0.687F;
    constexpr float still_nusselt = 2.0F;
    constexpr float forced_nusselt = 0.6F;
    const particle_material material = step.material;
    const float3 spacing = flow.grid.spacing;
    const float3 size(step.domain.size);
    const float3 start(grain.position);
    const float3 current(grain.velocity);
    const float3 air = metal::is_null_texture(flow.velocity) ? float3(step.wind) : flow(start / spacing);
    const float reynolds = safe_div(step.air_density * metal::length(air - current) * grain.diameter, step.air_viscosity);
    const float drag = metal::max(1.0F + inertial_drag * metal::powr(reynolds, inertial_power), blunt_drag / stokes_drag * reynolds);
    const float inertia = material.density * grain.diameter * grain.diameter;
    const float grip = 0.75F * stokes_drag * step.air_viscosity * drag * step.interval;
    const float3 velocity = (inertia * (current + step.interval * float3(step.gravity)) + grip * air) / metal::max(inertia + grip, FLT_MIN);
    const float3 free = start + step.interval * velocity;
    const float3 moved = metal::select(free, free - size * metal::floor(free / size), sides.joined);
    const float3 touched = moved / spacing;
    const float3 inward = metal::select(float3(0.0F), float3(1.0F), (moved < 0.0F) & !sides.open_below) - metal::select(float3(0.0F), float3(1.0F), (moved > size) & !sides.open_above);
    const bool solid = flow.open(touched) < 0.5F;
    const bool blocked = solid || metal::any(inward != 0.0F);
    const auto rise = [&] { return volume_slope(spacing, [&](const int3 beside) { return flow.open(touched + float3(beside)); }); };
    const float3 normal = blocked ? safe_normalize(solid ? rise() : inward) : float3(0.0F);
    const float into = metal::min(metal::dot(velocity, normal), 0.0F);
    const float3 rebound = blocked ? (velocity - into * normal) * (1.0F - material.grip) - material.bounce * into * normal : velocity;
    const float buried = metal::max(0.5F - flow.open(start / spacing), 0.0F);
    const float3 landed = solid ? start + buried * flow.grid.narrowest() * normal : metal::select(moved, metal::clamp(moved, 0.0F, size), inward != 0.0F);
    const float nusselt = still_nusselt + forced_nusselt * metal::sqrt(reynolds) * metal::powr(prandtl, 1.0F / 3.0F);
    const float conducted = 6.0F * nusselt * step.air_viscosity * air_heat_capacity / prandtl * step.interval / metal::max(inertia * material.heat_capacity, FLT_MIN);
    const float glowing = 18.0F * stefan_boltzmann * material.emissivity * step.interval / metal::max(material.density * grain.diameter * material.heat_capacity, FLT_MIN);
    return {
        .position = landed,
        .age = grain.age + step.interval,
        .velocity = rebound,
        .life = grain.life,
        .diameter = grain.diameter,
        .temperature = metal::mix(step.air_temperature, radiated(grain.temperature, glowing, step.air_temperature), metal::exp(-conducted)),
        .seed = grain.seed,
        .reserved = 0U
    };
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
    const Grid sides = Grid::of(step.domain, int3(2));
    const Flow flow{metal::is_null_texture(velocity) ? sides : Grid::of(step.domain, velocity), velocity, faces, float3(step.wind)};
    const particle held = particles[index];
    const bool starts = (index + step.capacity - step.first) % step.capacity < step.born;
    const particle next = starts ? born(step, source, index) : held.life > 0.0F ? carried(step, flow, sides, held) : held;
    const float3 point(next.position);
    const bool left = metal::any(((point < 0.0F) & sides.open_below) | ((point > float3(step.domain.size)) & sides.open_above));
    const bool living = next.life > next.age && !left;
    const uint slot = reserved(count, uint(living));
    particles[index] = living ? next : particle{};
    living ? void(alive[slot] = index) : void();
}
