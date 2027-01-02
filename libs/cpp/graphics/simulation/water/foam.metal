#include "graphics/effects/water/surface.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "graphics/simulation/particles/forces.h"

#include "spectra.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Crest {
    float4 flow;
    float2 mark;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto strength(const float2 range, const float value) -> float {
    return range.y > range.x ? metal::smoothstep(range.x, range.y, value) : range.x > range.y ? 1.0F - metal::smoothstep(range.y, range.x, value) : 0.0F;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SURFACE]

[[kernel]] void simulation_foam_surface(metal::texture2d_array<float, metal::access::write> field [[texture(0)]],
    metal::texture2d_array<float, metal::access::write> marks [[texture(1)]],
    metal::texture2d_array<float> waves [[texture(2)]],
    metal::texture2d_array<float> motion [[texture(3)]],
    metal::texture3d<float> shallow [[texture(4)]],
    metal::texture3d<float> liquid [[texture(5)]],
    constant simulation_foam_step& step [[buffer(0)]]) {
    const uint3 at = grid_index();
    const uint side = field.get_width();
    const Water_window window{step.window, step.bands.tile};
    const float2 place = window.place(at.xy, at.z, side);
    const float width = window.size(at.z) / float(side);
    const auto sea = [&] {
        const Water_surface water{waves, step.bands};
        const Water_relief shape = water.relief(place, width);
        const float4 speed = water.over(width, float4(0.0F), [&](const float4 held, const uint band, const float share) {
            return metal::is_null_texture(motion) ? held : held + share * motion.sample(tile_linear, place / step.bands.sizes[band], band);
        });
        return Crest{float4(speed.xyz, shape.displacement().y), float2(shape.squeeze(), -speed.w / shading_standard_gravity)};
    };
    const auto sheet = [&] {
        const float2 uv = (place - float3(step.domain.origin).xy) / float3(step.domain.size).xy;
        const float4 here = shallow.sample(tile_linear, float3(uv, 0.5F));
        return metal::all(uv >= 0.0F && uv <= 1.0F) && here.w > 0.0F ? Crest{float4(here.y, 0.0F, here.z, here.x), float2(0.0F)} : Crest{};
    };
    const auto pour = [&] {
        const float3 size(step.domain.size);
        const float3 origin(step.domain.origin);
        const float2 uv = (place - origin.xz) / size.xz;
        const uint count = liquid.get_height();
        const auto highest = [&](const uint index, const Crest held) {
            const float y = 1.0F - (float(index) + 0.5F) / float(count);
            const float4 here = liquid.sample(tile_linear, float3(uv.x, y, uv.y));
            const float height = origin.y + size.y * (y + (here.w - 0.5F) / float(count));
            return here.w >= 0.5F ? Crest{float4(here.xyz, height), float2(metal::max(here.w - 1.0F, 0.0F), 1.0F)} : held;
        };
        const Crest top = fold(Steps<simulation_most_side>(count), Crest{}, highest, [&](const Crest held) { return held.mark.y <= 0.0F; });
        return metal::all(uv >= 0.0F && uv <= 1.0F) ? Crest{top.flow, float2(top.mark.x, 0.0F)} : Crest{};
    };
    const Crest crest = !metal::is_null_texture(shallow) ? sheet() : !metal::is_null_texture(liquid) ? pour() : sea();
    field.write(crest.flow, at.xy, at.z);
    marks.write(float4(crest.mark, 0.0F, 0.0F), at.xy, at.z);
}

// --- [FOAM]

[[kernel]] void simulation_foam_advance(metal::texture2d_array<uint, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::write> current [[texture(1)]],
    metal::texture3d<float, metal::access::write> emission [[texture(2)]],
    metal::texture2d_array<uint, metal::access::read> before [[texture(3)]],
    metal::texture2d_array<float, metal::access::read> field [[texture(4)]],
    metal::texture2d_array<float, metal::access::read> marks [[texture(5)]],
    metal::texture3d<float, metal::access::read> contacts [[texture(6)]],
    metal::texture3d<float> earlier [[texture(7)]],
    constant simulation_foam_step& step [[buffer(0)]]) {
    const uint3 at = grid_index();
    const uint side = output.get_width();
    const Water_window window{step.window, step.bands.tile};
    const Water_window previous{step.before, step.bands.tile};
    const float2 place = window.place(at.xy, at.z, side);
    const float pitch = window.size(at.z) / float(side);
    const float4 here = field.read(at.xy, at.z);
    const auto next = [&](const int2 way) {
        const int2 cell = int2(at.xy) + way;
        const int count = int(side);
        return field.read(uint2(window.tile > 0.0F ? (cell + count) % count : metal::clamp(cell, 0, count - 1)), at.z);
    };
    const float4 west = next(int2(-1, 0));
    const float4 east = next(int2(1, 0));
    const float4 south = next(int2(0, -1));
    const float4 north = next(int2(0, 1));
    const float4 dx = (east - west) / (2.0F * pitch);
    const float4 dz = (north - south) / (2.0F * pitch);
    const float2 mark = marks.read(at.xy, at.z).xy;
    const float2 left = previous.folded(place - float2(step.drifted) - step.interval * (step.bands.count == 0U ? here.xz : float2(0.0F)));
    const auto falling = [&] {
        const float2 uv = (left - float2(previous.held.center)) / previous.held.size + 0.5F;
        const float4 last = earlier.sample(tile_linear, float3(uv, 0.5F));
        return metal::all(uv >= 0.0F && uv <= 1.0F) ? safe_div(last.y - here.y, shading_standard_gravity * step.interval) : 0.0F;
    };
    const float fall = metal::is_null_texture(earlier) ? mark.y : metal::max(mark.y, falling());
    const float curl = metal::length(float3(-dz.y, dz.x - dx.z, dx.y));
    const float impact = pitch * metal::max(-dx.x - dz.z, 0.0F);
    const float curvature = metal::max(4.0F * here.w - west.w - east.w - south.w - north.w, 0.0F) / (pitch * pitch);
    const simulation_foam foam = step.foam;
    const float speed = metal::abs(foam.speed.x - foam.speed.y) > 0.0F ? strength(foam.speed, metal::length(here.xyz)) : 1.0F;
    const float forming = speed
                          * metal::max(metal::max3(strength(foam.breaking, mark.x), strength(foam.fall, fall), strength(foam.curl, curl)),
                              metal::max(strength(foam.impact, impact), strength(foam.curvature, curvature)));
    const float landed = at.z == 0U && !metal::is_null_texture(contacts) ? contacts.read(at).z : 0.0F;
    const float fresh = metal::saturate(landed + (foam.rate > 0.0F && foam.half_life > 0.0F ? 1.0F - metal::exp(-forming * foam.rate * step.interval) : forming));
    const auto kept = [&] {
        const float2 direction = float2(foam.drift) + here.xz;
        const float2 along = metal::length(direction) > 0.0F ? safe_normalize(direction) : float2(1.0F, 0.0F);
        const float2 across(-along.y, along.x);
        const float spread = metal::sqrt(4.0F * foam.spreading * step.interval);
        const auto sample = [&](const float2 offset) { return previous.foam(before, left + spread * offset); };
        const float mixed = spread > 0.0F ? 0.25F * (sample(along) + sample(-along) + sample(across * (1.0F - foam.streaking)) + sample(-across * (1.0F - foam.streaking))) : sample(float2(0.0F));
        return effect_water_foam_share(metal::min(uint(effect_water_foam_gone), effect_water_foam_age(mixed) + step.aged));
    };
    const float old = metal::is_null_texture(before) ? 0.0F : kept();
    const float made = fresh * (1.0F - old);
    output.write(uint4(effect_water_foam_age(metal::saturate(old + made))), at.xy, at.z);
    const auto release = [&] {
        current.write(here, at);
        emission.write(float4(made * foam.spray, made * foam.bubbles, foam.bubble, made), at);
    };
    at.z == 0U ? release() : void();
}

// --- [SPRAY_AND_BUBBLES]

[[kernel]] void simulation_foam_flight(device simulation_particle* const points [[buffer(0)]],
    device uint2* const hits [[buffer(1)]],
    const device simulation_particle* const before [[buffer(2)]],
    constant simulation_foam_step& step [[buffer(3)]],
    metal::texture3d<float> current [[texture(0)]],
    metal::texture3d<float> emission [[texture(1)]]) {
    const uint index = grid_index().x;
    const simulation_particle prior = before[index];
    const float4 draw = unit_draws(index, step.turn);
    const uint side = metal::is_null_texture(current) ? 0U : current.get_width();
    const auto location = [&](const effect_water_window window, const float2 place) {
        const float2 relative = (place - float2(window.center)) / window.size + 0.5F;
        return step.bands.tile > 0.0F ? metal::fract(relative) : relative;
    };
    const auto move = [&] {
        const float2 origin = float2(step.before.center);
        const float width = step.before.size;
        const float2 uv = prior.ended() ? draw.xy : location(step.before, float3(prior.position).xz);
        const float4 flow = current.sample(tile_linear, float3(uv, 0.5F));
        const float4 birth = emission.sample(tile_linear, float3(uv, 0.5F));
        const float chance = (birth.x + birth.y) * width * width / float(step.foam.capacity);
        const auto born = [&] {
            const bool drop = draw.z * (birth.x + birth.y) < birth.x;
            const float radius = 0.5F * birth.z * metal::exp2(normal_draws(int4(int(index), 0, 0, 0), step.turn).x);
            const float2 where = origin + (uv - 0.5F) * width;
            const float up = drop ? 1.0F : -1.0F;
            const float3 point(where.x, flow.w + up * 2.0F * radius, where.y);
            const float jump = metal::sqrt(shading_standard_gravity * metal::max(radius, width / float(side)));
            return simulation_particle{
                .position = packed_float3(point),
                .radius = radius,
                .velocity = packed_float3(flow.xyz + float3(0.0F, up * jump, 0.0F)),
                .before = packed_float3(point),
                .life = metal::max(step.foam.half_life, 2.0F * jump / shading_standard_gravity),
                .density = drop ? simulation_medium_water.density : simulation_medium_air.density,
                .number = index
            };
        };
        const auto advance = [&] {
            const Particle_surroundings around{.medium = simulation_medium_air};
            const Particle_flight start{.particle = prior, .acceleration = float3(0.0F, -shading_standard_gravity, 0.0F), .interval = step.interval};
            const simulation_particle_water water{.level = flow.w, .velocity = packed_float3(flow.xyz), .density = simulation_medium_water.density, .viscosity = simulation_medium_water.viscosity};
            const Particle_flight air = simulation_particle_air{.strength = 1.0F}(start, around);
            simulation_particle next = simulation_particle_move{.pace = 1.0F}(water(air, around), around).particle;
            next.before = prior.position;
            next.age += step.interval;
            return next;
        };
        return prior.ended() ? draw.w < chance ? born() : simulation_particle{} : metal::all(uv >= 0.0F && uv <= 1.0F) ? advance() : simulation_particle{};
    };
    simulation_particle point = side > 0U && !metal::is_null_texture(emission) ? move() : simulation_particle{};
    const auto landed = [&] {
        const float2 place = float3(point.position).xz;
        const float2 earlier = location(step.before, place);
        const float2 uv = location(step.window, place);
        const float depth = current.sample(tile_linear, float3(earlier, 0.5F)).w - point.position.y;
        const bool inside = metal::all(earlier >= 0.0F && earlier < 1.0F && uv >= 0.0F && uv < 1.0F);
        const bool touches = point.density == simulation_medium_water.density ? depth >= -point.radius : depth <= point.radius;
        const uint2 cell = uint2(metal::saturate(uv) * float(side));
        return inside && touches ? cell.x + side * cell.y : side * side;
    };
    const uint hit = point.ended() ? side * side : landed();
    point.life = hit < side * side ? 0.0F : point.life;
    points[index] = point;
    hits[index] = uint2(side > 0U ? hit : 0xFFFFFFFFU, index);
}

[[kernel]] void simulation_foam_contacts(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    const device uint2* const hits [[buffer(0)]],
    const device uint* const starts [[buffer(1)]],
    const device simulation_particle* const points [[buffer(2)]],
    constant simulation_foam_step& step [[buffer(3)]]) {
    const uint3 at = grid_index();
    const uint cell = at.x + at.y * output.get_width();
    const uint first = starts[cell];
    const float pitch = step.window.size / float(output.get_width());
    const float4 total = fold(Steps<0x7FFFFFFFU>(starts[cell + 1U] - first), float4(0.0F), [&](const uint slot, const float4 held) {
        const simulation_particle point = points[hits[first + slot].y];
        const float area = M_PI_F * point.radius * point.radius / (pitch * pitch);
        const float height = (4.0F / 3.0F) * area * point.radius;
        const float pressure = safe_div(height * point.density * metal::max(-point.velocity.y, 0.0F), step.interval);
        return held + float4(pressure, height, area, 1.0F);
    });
    output.write(total, at);
}
