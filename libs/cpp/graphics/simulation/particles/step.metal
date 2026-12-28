#include "graphics/effects/particles/flight.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/fluids/combustion.h"
#include "graphics/simulation/fluids/flow.h"
#include "system.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto born(constant particle_step& step, constant simulation_fluid_source& source, const uint index) -> particle {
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

inline auto confined(const Particle_motion<float3> motion, const Grid sides, const float3 size, const float diameter, const particle_material material) -> Particle_motion<float3> {
    const float3 radius = 0.5F * metal::min(size, diameter);
    const float3 lower = metal::select(radius, float3(-INFINITY), sides.open_below | sides.joined);
    const float3 upper = metal::select(size - radius, float3(INFINITY), sides.open_above | sides.joined);
    const float3 contact = metal::clamp(motion.position, lower, upper);
    const bool3 hit = ((motion.position <= lower) & (motion.velocity < 0.0F)) | ((motion.position >= upper) & (motion.velocity > 0.0F));
    const float3 bounce = metal::select(float3(0.0F), material.bounce * (contact - motion.position), hit);
    const float3 landed = metal::clamp(contact + bounce, lower, upper);
    const float glide = metal::any(hit) ? 1.0F - material.grip : 1.0F;
    return {metal::select(landed, landed - size * metal::floor(landed / size), sides.joined), motion.velocity * metal::select(float3(glide), float3(-material.bounce), hit)};
}

inline auto carried(constant particle_step& step, const Flow flow, const Grid_field walls, const Grid sides, const particle grain) -> particle {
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
    const float momentum = step.air_density * metal::length(air - current) * grain.diameter;
    const float reynolds = safe_div(momentum, step.air_viscosity);
    const float viscous = stokes_drag * step.air_viscosity * (1.0F + inertial_drag * metal::powr(reynolds, inertial_power));
    const float inertia = material.density * grain.diameter * grain.diameter;
    const float drag = 0.75F * metal::max(viscous, blunt_drag * momentum) / metal::max(inertia, FLT_MIN);
    const auto motion = Particle_motion<float3>{start, current}.after(step.interval, float3(step.gravity), drag, air);
    const float open = flow.open(motion.position / spacing);
    const auto struck = [&] {
        const float before = flow.open(start / spacing);
        const float share = metal::saturate(safe_div(metal::max(before - 0.5F, 0.0F), before - open));
        const float3 contact = metal::mix(start, motion.position, share);
        const float3 place = contact / spacing;
        const float3 slope = volume_slope(spacing, [&](const int3 beside) { return flow.open(place + float3(beside)); });
        const float3 normal = safe_normalize(metal::any(slope != 0.0F) ? slope : start - motion.position);
        const float3 wall = Flow{flow.grid, walls, flow.faces, float3(0.0F)}(place);
        const float3 relative = motion.velocity - wall;
        const float speed = metal::dot(relative, normal);
        const float3 rebound = wall + (relative - speed * normal) * (1.0F - material.grip) - material.bounce * speed * normal;
        const float3 velocity = speed < 0.0F ? rebound : motion.velocity;
        const float lift = 0.5F * grain.diameter + metal::max(0.5F - before, 0.0F) * flow.grid.narrowest();
        return Particle_motion<float3>{contact + lift * normal + (1.0F - share) * step.interval * velocity, velocity};
    };
    const auto next = confined(open < 0.5F ? struck() : motion, sides, size, grain.diameter, material);
    const float nusselt = still_nusselt + forced_nusselt * metal::sqrt(reynolds) * metal::powr(prandtl, 1.0F / 3.0F);
    const float conducted = 6.0F * nusselt * step.air_viscosity * air_heat_capacity / prandtl * step.interval / metal::max(inertia * material.heat_capacity, FLT_MIN);
    const float glowing = 18.0F * stefan_boltzmann * material.emissivity * step.interval / metal::max(material.density * grain.diameter * material.heat_capacity, FLT_MIN);
    return {
        .position = next.position,
        .age = grain.age + step.interval,
        .velocity = next.velocity,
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
    constant simulation_fluid_source& source [[buffer(2)]],
    device uint* alive [[buffer(3)]],
    device metal::atomic_uint& count [[buffer(4)]],
    const device particle* previous [[buffer(5)]],
    constant uint& ready [[buffer(6)]],
    const Grid_field velocity [[texture(0)]],
    const Grid_field faces [[texture(1)]],
    const Grid_field walls [[texture(2)]]) {
    const uint index = grid_index().x;
    const Grid sides = Grid::of(step.domain, int3(2));
    const Flow flow{metal::is_null_texture(velocity) ? sides : Grid::of(step.domain, velocity), velocity, faces, float3(step.wind)};
    const particle held = ready != 0U ? previous[index] : particle{};
    const bool starts = (index >= step.first ? index - step.first : step.capacity - step.first + index) < step.born;
    const particle next = starts ? born(step, source, index) : held.life > 0.0F ? carried(step, flow, walls, sides, held) : held;
    const float3 point(next.position);
    const bool left = metal::any(((point < 0.0F) & sides.open_below) | ((point > float3(step.domain.size)) & sides.open_above));
    const bool living = next.life > next.age && !left;
    const uint slot = reserved(count, uint(living));
    particles[index] = living ? next : particle{};
    living ? void(alive[slot] = index) : void();
}
