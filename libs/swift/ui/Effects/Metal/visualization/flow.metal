#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/visualization.h"
#include "simulation/particle_flow.h"
#include "visualization/visualization.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Flow_emitter {
    shader_scatter placement;
    metal::texture2d<half> picture;
    shader_flow_emission spray;

    auto particle(const uint index, const uint generation) const -> shader_flow_particle {
        const int4 key(as_type<int>(index), as_type<int>(generation), 0, 0);
        const float4 random = unit_draws(key, spray.seed);
        const float life = metal::mix(spray.lifetime.x, spray.lifetime.y, random.w);
        const float age = generation == 0U ? random.z * life : 0.0F;
        const auto placed = [&] {
            const metal_scatter_parameters scatter = placement.elements;
            const float short_side = metal::min(spray.extent.x, spray.extent.y);
            const float2 point = (random.xy - 0.5F) * spray.extent / short_side;
            const float draw = unit_draws(key, seeded(scatter.seed)).w;
            const int level = metal::min(int(-0.5F * metal::fast::log2(1.0F - draw)), int(scatter.levels) - 1);
            const Scatter_lattice lattice = scatter_lattice(scatter, level);
            const int2 cell = int2(metal::floor((point - lattice.origin) / lattice.cell));
            const auto color = [&](const float2 position) {
                constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
                return picture.sample(linear, position / spray.extent);
            };
            const auto read = scatter_reader(placement, Coverage_place{float4(0.0F, 0.0F, spray.extent), float2(0.0F), 1.0F, spray.encoding, picture}, color);
            const Scattered element = scatter_element(scatter, lattice, cell, 0.5F / short_side, read);
            const float2 site = 0.5F + element.site * short_side / spray.extent;
            const float gain = metal::all(site >= 0.0F) && metal::all(site <= 1.0F) ? element.gain * element.share : 0.0F;
            return shader_flow_particle{site, age, life, element.size * short_side, gain, generation, 0U};
        };
        return placement.elements.levels > 0U ? placed() : shader_flow_particle{random.xy, age, life, 0.0F, 1.0F, generation, 0U};
    }
};

struct Trail_vertex {
    float4 position [[position]];
    float4 color [[flat]];
    float2 local;
    float3 shape [[flat]];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] auto flow_trails_seed(device shader_flow_particle* const particles [[buffer(0)]],
    const constant shader_flow_emission& spray [[buffer(1)]],
    const constant shader_scatter& placement [[buffer(2)]],
    const metal::texture2d<half> picture [[texture(0)]],
    const uint index [[thread_position_in_grid]]) -> void {
    particles[index] = Flow_emitter{placement, picture, spray}.particle(index, 0U);
}

[[kernel]] auto flow_trails_step(const device shader_flow_particle* const previous [[buffer(0)]],
    device shader_flow_particle* const next [[buffer(1)]],
    const constant float2& step [[buffer(2)]],
    const constant shader_flow_emission& spray [[buffer(3)]],
    const constant shader_scatter& placement [[buffer(4)]],
    const metal::texture2d<float> vectors [[texture(0)]],
    const metal::texture2d<half> picture [[texture(1)]],
    const uint index [[thread_position_in_grid]]) -> void {
#pragma METAL fp math_mode(safe)
    const shader_flow_particle state = previous[index];
    const float age = state.age + step.y;
    const auto velocity = [&](const float2 at) {
        const float2 sample = particle_flow_sample(vectors, at).xy;
        return metal::select(float2(0.0F), sample, metal::isfinite(sample));
    };
    const float2 position = state.gain > 0.0F && age < state.lifetime ? particle_flow_step(state.position, step.x, velocity) : state.position;
    const bool alive = age < state.lifetime && (state.gain <= 0.0F || (metal::all(position >= 0.0F) && metal::all(position <= 1.0F)));
    next[index] =
        alive ? shader_flow_particle{position, age, state.lifetime, state.radius, state.gain, state.generation, 0U} : Flow_emitter{placement, picture, spray}.particle(index, state.generation + 1U);
}

[[vertex]] auto flow_trails_screen(const uint index [[vertex_id]]) -> Visualization_vertex {
    const float2 cell = strip_corner(index);
    return {visualization_clip(cell, float2(1.0F)), cell, 0U};
}

[[fragment]] auto flow_trails_fade(const Visualization_vertex input [[stage_in]],
    const metal::texture2d<float, metal::access::read> history [[texture(0)]],
    const constant float& retention [[buffer(0)]],
    const constant uint& frame [[buffer(1)]]) -> float4 {
    const uint2 at = uint2(input.position.xy);
    const float4 old = retention > 0.0F ? history.read(at) : float4(0.0F);
    const float4 faded = old * retention;
    const half4 stored = half4(old);
    const bool4 stranded = (half4(faded) == stored) & (stored != 0.0H) & bool4(retention < 1.0F);
    const auto rounded = [&] {
        const float4 smaller = float4(metal::nextafter(stored, half4(0.0H)));
        const float4 chance = metal::abs(old - faded) / metal::max(metal::abs(old - smaller), FLT_MIN);
        const float draw = unit_draws(pcg(uint3(at, frame))).x;
        return metal::select(faded, smaller, stranded & (draw < chance));
    };
    return metal::any(stranded) ? rounded() : faded;
}

[[vertex]] auto flow_trails_vertex(const device shader_flow_particle* const previous [[buffer(0)]],
    const device shader_flow_particle* const current [[buffer(1)]],
    const constant float4& viewport [[buffer(2)]],
    const constant float4* const colors [[buffer(3)]],
    const constant uint& count [[buffer(4)]],
    const constant float2& appearance [[buffer(5)]],
    const uint corner [[vertex_id]],
    const uint index [[instance_id]]) -> Trail_vertex {
    const shader_flow_particle prior = previous[index];
    const shader_flow_particle next = current[index];
    const auto stroke = [&] {
        const float2 from = prior.position * viewport.xy;
        const float2 to = next.position * viewport.xy;
        const float travel = metal::fast::length(to - from);
        const float2 along = travel > 0.0F ? (to - from) / travel : float2(1.0F, 0.0F);
        const float2 side = strip_corner(corner) * 2.0F - 1.0F;
        const float radius = viewport.z > 0.0F ? viewport.z : next.radius;
        const float reach = radius + appearance.y;
        const float2 local = side * float2(0.5F * travel + reach, reach);
        const float2 at = 0.5F * (from + to) + along * local.x + float2(-along.y, along.x) * local.y;
        const float4 tint = visualization_ramp(colors, count, travel / metal::max(viewport.w, FLT_MIN));
        const float remaining = metal::saturate(1.0F - next.age / next.lifetime);
        const float lifetime = appearance.x == 1.0F ? remaining : appearance.x == 0.0F ? 1.0F : metal::precise::powr(remaining, appearance.x);
        return Trail_vertex{visualization_clip(at, viewport.xy), float4(tint.rgb * next.gain, tint.a * lifetime), local, float3(0.5F * travel, radius, appearance.y)};
    };
    return next.gain > 0.0F && prior.generation == next.generation ? stroke() : Trail_vertex{float4(2.0F, 2.0F, 0.0F, 1.0F), float4(0.0F), float2(0.0F), float3(0.0F)};
}

[[fragment]] auto flow_trails_fragment(const Trail_vertex input [[stage_in]], const constant float& deposits [[buffer(0)]]) -> float4 {
    const float2 offset(metal::max(metal::abs(input.local.x) - input.shape.x, 0.0F), input.local.y);
    const float distance = metal::fast::length(offset) - input.shape.y;
    const float deposit = input.color.a * (input.shape.z > 0.0F ? sdf_aa_fill(distance, input.shape.z) : float(distance < 0.0F));
    const float opacity = deposits == 1.0F ? deposit : 1.0F - metal::precise::powr(1.0F - deposit, deposits);
    return premultiply(float4(input.color.rgb, opacity));
}
