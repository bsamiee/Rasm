#include <metal_stdlib>

#include "graphics/imaging/procedural/particles.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/scatter.h"
#include "graphics/shading/varying.h"

#pragma METAL fp math_mode(relaxed)

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Mote {
    Scattered element;
    float2 velocity;
    float2 reach;
    float depth;
    float scale;
    float core;
    float optical;
};

struct Mote_sample {
    float3 emit;
    float3 coat;
    float alpha;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOTES]

inline auto mote_lattice(const metal_table_texture lattices, const uint index) -> metal::float3x4 {
    const uint first = 3U * index;
    return metal::float3x4(lattices.read(uint2(first, 0U)), lattices.read(uint2(first + 1U, 0U)), lattices.read(uint2(first + 2U, 0U)));
}

inline auto mote_halo_scale(constant Particle_layer& particles) -> float { return particles.incandescence > 0.0F && particles.radiance > 0.0F ? 2.6F : 1.0F; }

inline auto mote_core_reach(constant Particle_layer& particles) -> float2 {
    const float grown = particles.disc.circumradius + particles.softness / 2.0F;
    return float2(grown / particles.disc.squeeze, grown);
}

inline auto mote_reach(constant Particle_layer& particles) -> float2 { return mote_core_reach(particles) * mote_halo_scale(particles); }

inline auto mote_at(constant Particle_layer& particles, const float2 extent) {
    const float4 emitter = float4(particles.emitter);
    const float drop_tail = 1.0F - metal::precise::exp(-particles.drop_range);
    return [emitter, &particles, read = varied_across(extent), unit = mote_reach(particles), drop_tail, side = metal::min(extent.x, extent.y)](const float3 site, const metal::float3x4 lattice)
               __attribute__((always_inline)) -> Mote {
                   const float4 travel = lattice[1];
                   const float4 slice = lattice[2];
                   const Scattered element = scatter_element(particles.elements, Scatter_lattice{travel.zw, int2(travel.xy), lattice[0].x, 0.0F, 0.0F, 1.0F, int(site.z)}, int2(site.xy), 0.0F, read);
                   const auto placed = [&]() __attribute__((always_inline)) -> Mote {
                       const float depth = slice.y + slice.z * element.draw.y;
                       const float scale = metal::fast::powr(particles.depth, -depth);
                       const float drop = drop_tail > 0.0F ? metal::min(particles.drop_range, -metal::precise::log(metal::max(1.0F - drop_tail * element.draw.w, FLT_MIN))) : 1.0F;
                       const float core = side * scale * element.size * drop;
                       const float optical = core + side * particles.defocus * metal::abs(scale - particles.focal);
                       const float2 velocity = scale * float2(particles.velocity);
                       const auto launched = [&]() __attribute__((always_inline)) {
                           const float angle = particles.launch * (element.draw.z - 0.5F) / M_PI_F;
                           const float2 turn = metal::cospi(float2(angle, 0.5F - angle));
                           return float2(metal::dot(velocity, float2(turn.x, -turn.y)), metal::dot(velocity, turn.yx));
                       };
                       const float2 travel_velocity = emitter.z > 0.0F && particles.launch != 0.0F ? launched() : velocity;
                       const auto advected = [&] {
                           const float age = emitter.z > 0.0F ? element.age * particles.elements.lifetime : 0.0F;
                           const float duration = emitter.z > 0.0F ? metal::min(particles.shutter, age) : particles.shutter;
                           const uint field = seeded(particles.elements.seed);
                           const auto gust = [&](const float delay) {
                               const float elapsed = age + delay;
                               const float2 path = element.site + elapsed * travel_velocity + float2(0.0F, 0.5F * particles.gravity * scale * elapsed * elapsed);
                               const float4 sample = float4(path / (scale * particles.eddy), particles.evolution * (particles.elements.time + delay), 0.0F);
                               const auto wind = [&](const uint lane) { return noise_sample(particles.wind, sample, branch(field, lane)).value; };
                               return particles.turbulence * scale * metal::clamp(2.0F * float2(wind(2U), wind(3U)) - 1.0F, -1.0F, 1.0F);
                           };
                           const float2 end = gust(0.0F);
                           const float2 drift = duration > 0.0F ? (end - gust(-duration)) / duration : float2(0.0F);
                           const Scattered carried{element.draw, element.site + end - age * drift, element.size, element.gain, element.magnitude, element.share, element.age, element.key};
                           return Mote{carried, travel_velocity + drift, optical * unit, depth, scale, core, optical};
                       };
                       return particles.turbulence != 0.0F && particles.eddy > 0.0F ? advected() : Mote{element, travel_velocity, optical * unit, depth, scale, core, optical};
                   };
                   return element.share > 0.0F && (emitter.z <= 0.0F || metal::length_squared(element.site - emitter.xy) <= emitter.z * emitter.z) ? placed() : Mote{};
               };
}

inline auto band_mote(constant Particle_layer& particles, const float2 extent, const metal_table_texture lattices, const uint2 position) -> Mote {
    const float2 rows = float2(uint2(position.y, position.y + 1U) * particles.band);
    const auto placed = [&](const auto& self, const uint level, const uint remaining) -> uint2 {
        const float4 window = lattices.read(uint2(3U * level, 0U));
        const uint count = uint(window.z) * uint(window.w);
        return remaining >= count && level + 1U < lattices.get_width() / 3U ? self(self, level + 1U, remaining - count) : uint2(level, remaining);
    };
    const auto [index, local] = placed(placed, 0U, position.x);
    const metal::float3x4 lattice = mote_lattice(lattices, index);
    const float4 window = lattice[0];
    const float first = particles.emitter.z > 0.0F ? particles.emitter.y - particles.emitter.z : (rows.x - extent.y / 2.0F) / metal::min(extent.x, extent.y) - lattice[2].x;
    const float top = metal::floor(first / window.x) - 1.0F;
    const float3 site = float3(window.y + float(local % uint(window.z)), top + float(local / uint(window.z)), float(index));
    return mote_at(particles, extent)(site, lattice);
}

inline auto mote_age(constant Particle_layer& particles, const Mote mote) -> float { return particles.emitter.z > 0.0F ? mote.element.age * particles.elements.lifetime : 0.0F; }

inline auto mote_carried(constant Particle_layer& particles, const Mote mote, const float delay) -> float2 {
    const float elapsed = mote_age(particles, mote) + delay;
    return mote.element.site + elapsed * mote.velocity + float2(0.0F, 0.5F * particles.gravity * mote.scale * elapsed * elapsed);
}

inline auto mote_swept(constant Particle_layer& particles, const Mote mote, const float2 extent) -> float4 {
    const float side = metal::min(extent.x, extent.y);
    const float age = mote_age(particles, mote);
    const float oldest = particles.emitter.z > 0.0F ? metal::min(particles.shutter, age) : particles.shutter;
    const float2 early = mote_carried(particles, mote, -oldest);
    const float2 late = mote_carried(particles, mote, 0.0F);
    const float accel = particles.gravity * mote.scale;
    const float2 apex = accel != 0.0F ? mote_carried(particles, mote, metal::clamp(-mote.velocity.y / accel - age, -oldest, 0.0F)) : late;
    const float2 low = metal::min(metal::min(early, late), apex);
    const float2 high = metal::max(metal::max(early, late), apex);
    const float floor = particles.emitter.w;
    const float bottom = particles.emitter.z > 0.0F ? metal::min(low.y, 2.0F * floor - high.y) : low.y;
    const float top = particles.emitter.z <= 0.0F || high.y <= floor ? high.y : low.y >= floor ? 2.0F * floor - low.y : floor;
    const float2 slack = mote.reach;
    const float2 center = extent / 2.0F;
    return center.xyxy + side * float4(low.x, bottom, high.x, top) + float4(-slack, slack);
}

inline auto mote_exposure(constant Particle_layer& particles, const Mote mote, const float4 pixel, const float2 extent) -> float2 {
    const float age = mote_age(particles, mote);
    const float oldest = particles.emitter.z > 0.0F ? metal::min(particles.shutter, age) : particles.shutter;
    const float side = metal::min(extent.x, extent.y);
    const float2 early_pos = mote_carried(particles, mote, -oldest);
    const float2 late_pos = mote_carried(particles, mote, 0.0F);
    const float sagitta = 0.125F * metal::abs(particles.gravity * mote.scale) * oldest * oldest * side;
    const float2 slack = mote.reach + float2(0.0F, sagitta);
    const float2 center = extent / 2.0F + side * late_pos;
    const float2 speed = oldest > 0.0F ? side * (late_pos - early_pos) / oldest : float2(0.0F);
    const auto visible = [&](const float4 box) {
        const float2 start = box.xy - center - slack;
        const float2 end = box.zw - center + slack;
        const float2 early = safe_div(start, speed);
        const float2 late = safe_div(end, speed);
        const float2 near = metal::select(metal::min(early, late), metal::select(float2(-oldest), float2(INFINITY), start > 0.0F || end < 0.0F), speed == 0.0F);
        const float2 far = metal::select(metal::max(early, late), float2(0.0F), speed == 0.0F);
        return float2(metal::max(-oldest, metal::max(near.x, near.y)), metal::min(0.0F, metal::min(far.x, far.y)));
    };
    const float2 direct = visible(pixel);
    const float floor = particles.emitter.w;
    const auto bounced = [&] {
        const float mirror = extent.y + 2.0F * side * floor;
        const float2 reflected = visible(float4(pixel.x, mirror - pixel.w, pixel.z, mirror - pixel.y));
        return direct.x >= direct.y ? reflected : reflected.x >= reflected.y ? direct : float2(metal::min(direct.x, reflected.x), metal::max(direct.y, reflected.y));
    };
    return particles.emitter.z > 0.0F && metal::max(early_pos.y, late_pos.y) * side + sagitta > floor * side ? bounced() : direct;
}

// --- [COVERAGE]

inline auto mote_covered(constant Particle_layer& particles, const float radius, const float softness, const float4 box, const float3 area) -> float3 {
    const float2 center = 0.5F * (box.xy + box.zw);
    const auto resolved = [&] {
        const float2 outline = iris_outline(particles.disc)(center);
        return iris_weights(particles.disc, particles.fringe)(outline, radius, metal::max(softness * radius, 1.0F)).rgb;
    };
    const float2 tent = metal::saturate(1.0F - metal::abs(center));
    return radius >= 0.5F ? resolved() : metal::saturate(area * (radius * radius * tent.x * tent.y));
}

inline auto mote_composite(const float4 held, const Mote_sample sample) -> float4 { return metal::mix(held, float4(sample.coat, 1.0F), sample.alpha) + float4(sample.emit, 0.0F); }

[[gnu::always_inline]] inline auto mote_folded(constant Particle_layer& particles, const metal_table_texture table, const metal_table_texture quadrature, const float4 pixel, const float2 extent) {
    const auto normalization = [&] {
        const auto iris = particles.disc;
        const float width = particles.softness;
        const float3 radii = iris_radii(1.0F, particles.fringe);
        const float3 radius = iris.circumradius * radii;
        const bool circular = iris.roundness == 1.0F && iris.obstruction == 0.0F && metal::all(radius >= width / 2.0F);
        const float2 unit = mote_core_reach(particles);
        const auto mass = [&](const auto edge) { return iris_mass(iris, edge, width, float4(-unit, unit), quadrature); };
        return circular ? (M_PI_F / iris.squeeze) * (radius * radius + width * width / 12.0F) : particles.fringe == 0.0F ? float3(mass(radii.x)) : mass(radii);
    };
    const float3 area = metal::simd_broadcast_first(metal::simd_is_first() ? normalization() : float3(0.0F));
    const float3 flux = safe_div(float3(particles.radiance * M_PI_F), area);
    const uint field = seeded(particles.elements.seed);
    return [pixel, flux, &particles, table, area, extent, center = extent / 2.0F, side = metal::min(extent.x, extent.y), field](const Mote mote) __attribute__((always_inline)) {
        const float gain = mote.element.gain * mote.element.share;
        const float spread = safe_div(mote.core * mote.core, mote.optical * mote.optical);
        const float4 coat = particles.covering != 0U ? ramp_sample(table, particles.colors_count, particles.coating_count, 0.0F, mote.element.draw.x) : float4(0.0F);
        const float4 spectrum = particles.radiance > 0.0F ? ramp_sample(table, 0U, particles.colors_count, 0.0F, mote.element.draw.x) : float4(0.0F);
        const float base_heat = metal::mix(mote.element.draw.x, 1.0F - mote.element.age, particles.cooling);
        const float3 base_light = particles.radiance > 0.0F ? spectrum.rgb * flux * (spectrum.a * gain * spread) : float3(0.0F);
        const float char_blend = particles.covering != 0U && particles.incandescence > 0.0F ? metal::smoothstep(1.25F, 2.8F, mote.optical) : 0.0F;
        return [pixel, coat, spectrum, base_light, mote, area, &particles, table, extent, center, base_heat, char_blend, side, field, gain, spread](
                   const float delay) __attribute__((always_inline)) -> Mote_sample {
            const float2 path = mote_carried(particles, mote, delay);
            const float2 moved = particles.emitter.z > 0.0F ? float2(path.x, metal::min(path.y, 2.0F * particles.emitter.w - path.y)) : path;
            const float2 site = center + moved * side;
            const bool apart = metal::any(site + mote.reach <= pixel.xy || site - mote.reach >= pixel.zw);
            const auto painted = [&]() __attribute__((always_inline)) -> Mote_sample {
                const float2 point = center + moved * side;
                const float4 box = pixel - point.xyxy;
                const float2 oblique = 2.0F * (side * moved) / extent * (particles.cat_eye * mote.optical);
                const auto opening = [&](const float radius, const float softness) __attribute__((always_inline)) {
                    const float3 front = mote_covered(particles, radius, softness, box, area);
                    return particles.cat_eye > 0.0F && metal::any(front > 0.0F) ? metal::min(front, mote_covered(particles, radius, softness, box - oblique.xyxy, area)) : front;
                };
                const float3 covered = opening(mote.optical, particles.softness);
                const float3 rim = particles.rim > 0.0F && metal::any(covered > 0.0F) ? covered - opening(mote.optical * 0.78F, metal::max(particles.softness, 0.34F)) : float3(0.0F);
                const float body_spread = particles.incandescence > 0.0F ? metal::mix(spread, metal::fast::sqrt(spread), 0.72F) : spread;
                const float opacity = metal::saturate(metal::dot(covered, float3(1.0F / 3.0F)) * mote.element.share * coat.a * body_spread);
                const float4 spark = float4(1024.0F * mote.element.draw.zw, 0.0F, particles.twinkle_rate * (particles.elements.time + delay));
                const float twinkle = particles.twinkle == 0.0F || particles.radiance == 0.0F ? 1.0F : 1.0F - particles.twinkle * noise_sample(particles.glint, spark, branch(field, 4U)).value;
                const auto incandescent_emit = [&]() __attribute__((always_inline)) {
                    const float trail = particles.shutter > 0.0F ? metal::saturate(-delay / particles.shutter) : 0.0F;
                    const float heat_at = metal::saturate(base_heat * (1.0F - 0.55F * trail * particles.fade));
                    const float3 glow_at = ramp_sample(table, particles.colors_count + particles.coating_count, particles.glow_count, 0.0F, heat_at).rgb;
                    const float3 tint = metal::mix(float3(1.0F), glow_at, particles.incandescence);
                    const float radial = metal::fast::length((pixel.xy + 0.5F) - point) / metal::max(mote.optical, 0.5F);
                    const float core_profile = metal::mix(1.0F, 1.0F - metal::smoothstep(0.52F, 0.98F, radial), char_blend);
                    const float halo_edge = 1.0F - metal::smoothstep(1.55F, 2.55F, radial);
                    const float halo_weight = metal::fast::exp(-1.75F * radial * radial) * halo_edge * halo_edge;
                    const float3 halo_rgb = glow_at * spectrum.rgb * (0.22F * halo_weight * spectrum.a * gain * spread * particles.incandescence * particles.radiance * twinkle);
                    return (covered + particles.rim * metal::max(rim, 0.0F)) * (core_profile * base_light * tint * twinkle) + halo_rgb;
                };
                const float3 emit = particles.radiance <= 0.0F       ? float3(0.0F)
                                    : particles.incandescence > 0.0F ? incandescent_emit()
                                                                     : (covered + particles.rim * metal::max(rim, 0.0F)) * (base_light * twinkle);
                return Mote_sample{emit, coat.rgb, opacity};
            };
            return (particles.emitter.z > 0.0F && delay < -mote_age(particles, mote)) || apart ? Mote_sample{float3(0.0F), coat.rgb, 0.0F} : painted();
        };
    };
}

}

template <typename Sampled>
inline auto mote_integrated(const Sampled sampled,
    const metal::texture2d<float, metal::access::read> rule,
    constant Particle_layer& particles,
    const float4 held,
    const float4 exposure,
    const uint count,
    const uint node,
    const float4 sum) -> float4 {
    const float2 term = count == rule.get_width() ? rule.read(uint2(node, 0U)).xy : float2(float(node) + 0.5F, 1.0F) / float(count);
    const float delay = metal::mix(exposure.x, exposure.y, term.x);
    const float fade = -particles.fade * delay / particles.shutter;
    const float weight = term.y * (1.0F - fade);
    const Mote_sample hit = sampled(delay);
    const bool incandescent = exposure.w > 0.0F;
    const float alpha = incandescent ? metal::max(sum.a, hit.alpha * (1.0F - 0.32F * fade)) : metal::fma(hit.alpha, weight, sum.a);
    const float4 next = float4(metal::fma(hit.emit, weight, sum.rgb), alpha);
    return node + 1U < count ? mote_integrated(sampled, rule, particles, held, exposure, count, node + 1U, next)
                             : mote_composite(held, Mote_sample{next.rgb * exposure.z, hit.coat, incandescent ? alpha : metal::saturate(alpha * exposure.z)});
}

template <typename Compose>
inline auto mote_masked(const Compose compose, const float4 entry, const uint remaining, const float4 held) -> float4 {
    return remaining != 0U ? mote_masked(compose, entry, remaining & (remaining - 1U), compose(held, metal::simd_broadcast(entry, ushort(metal::ctz(remaining))))) : held;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void dust_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> lattices [[texture(1)]],
    constant Dust_field& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    constant Particle_layer& particles = parameters.particles;
    const float2 extent = float2(parameters.width, parameters.height);
    const uint bands = (parameters.height - 1U) / particles.band + 1U;
    const float2 rows = float2(uint2(position.y, position.y + 1U) * particles.band);
    const Mote mote = band_mote(particles, extent, lattices, position);
    const float4 swept = mote_swept(particles, mote, extent);
    const bool shown = mote.element.share > 0.0F && swept.w > rows.x && swept.y < rows.y;
    output.write(float4(metal::select(-INFINITY, mote.depth, shown), swept.xz, float(position.x)), position);
    output.write(mote.element.draw, position + uint2(0U, bands));
    output.write(float4(mote.element.site, mote.element.gain, mote.element.age), position + uint2(0U, bands * 2U));
    output.write(float4(mote.velocity, mote.core, mote.element.share), position + uint2(0U, bands * 3U));
    output.write(float4(swept.yw, mote.scale, mote.optical), position + uint2(0U, bands * 4U));
}

[[kernel]] void dust_order(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> field [[texture(1)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    output.write(field.read(position), position);
}

[[kernel, max_total_threads_per_threadgroup(256)]] void particle_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> motes [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    metal::texture2d<float, metal::access::read> field [[texture(3)]],
    metal::texture2d<float, metal::access::read> rule [[texture(4)]],
    metal::texture2d<float, metal::access::read> quadrature [[texture(5)]],
    constant Particle_layer& particles [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint2 position = grid_position(within, origin);
    const uint2 out_extent = texture_extent(output);
    const float2 extent = float2(out_extent);
    const float4 pixel = float4(float2(position), float2(position) + 1.0F);
    const float scene = metal::is_null_texture(particles.scene) ? INFINITY : particles.scene.read(uint2((float2(position) + 0.5F) / extent * float2(texture_extent(particles.scene)))).r;
    const float4 behind = particles.haze > 0.0F ? float4(ramp_sample(table, particles.colors_count, particles.coating_count, 0.0F, 0.5F).rgb, 1.0F) * particles.haze : float4(0.0F);
    const auto paint = mote_folded(particles, table, quadrature, pixel, extent);
    const uint band_row = position.y / particles.band;
    const uint total_motes = motes.get_width();
    const auto site = [&](const uint index) __attribute__((always_inline)) { return index < total_motes ? motes.read(uint2(index, band_row)) : float4(-INFINITY); };
    const auto plane = [&](const float4 texel, const uint index) __attribute__((always_inline)) { return field.read(uint2(uint(texel.w), band_row + index * motes.get_height())); };
    const auto deposit = [&](const float4 held, const Mote mote) __attribute__((always_inline)) {
        const auto sampled = paint(mote);
        const auto moving = [&]() __attribute__((always_inline)) {
            const float2 interval = mote_exposure(particles, mote, pixel, extent);
            const float duration = interval.y - interval.x;
            const float2 displacement = mote_carried(particles, mote, interval.y) - mote_carried(particles, mote, interval.x);
            const float travel = metal::fast::length(displacement) * metal::min(extent.x, extent.y);
            const float pitch = metal::max(1.0F, particles.softness * mote.optical);
            const uint count = uint(metal::clamp(metal::ceil(travel / pitch), 1.0F, float(rule.get_width())));
            const bool incandescent = particles.covering != 0U && particles.incandescence > 0.0F;
            const float portion = duration / (particles.shutter * (1.0F - particles.fade / 2.0F));
            return duration > 0.0F ? mote_integrated(sampled, rule, particles, held, float4(interval, portion, float(incandescent)), count, 0U, float4(0.0F)) : held;
        };
        return particles.shutter > 0.0F ? moving() : mote_composite(held, sampled(0.0F));
    };
    const uint lanes = metal::simd_sum(1U);
    const uint left = metal::simd_min(position.x);
    const uint right = metal::simd_max(position.x) + 1U;
    const bool aligned = metal::simd_min(band_row) == metal::simd_max(band_row);
    const auto compose = [&](const float4 held, const float4 texel) __attribute__((always_inline)) {
        const auto spanned = [&]() __attribute__((always_inline)) {
            const float4 span = plane(texel, 4U);
            const auto draw = [&]() __attribute__((always_inline)) {
                const float4 seed = plane(texel, 1U);
                const float4 emitter = plane(texel, 2U);
                const float4 motion = plane(texel, 3U);
                const Scattered element{.draw = seed, .site = emitter.xy, .gain = emitter.z, .share = motion.w, .age = emitter.w};
                return deposit(held, Mote{element, motion.xy, span.w * mote_reach(particles), texel.x, span.z, motion.z, span.w});
            };
            return span.x < pixel.w && span.y > pixel.y && particles.nearest < scene * span.z ? draw() : held;
        };
        return texel.y < pixel.z && texel.z > pixel.x ? spanned() : held;
    };
    const auto sweep = [&](const auto& self, const uint base, const float4 held) -> float4 {
        const float4 entry = site(base + lane);
        const bool hit = metal::isfinite(entry.x) && entry.y < float(right) && entry.z > float(left);
        const uint mask = metal::simd_sum(uint(hit) << lane);
        const float4 result = mote_masked(compose, entry, mask, held);
        return base + lanes < total_motes && metal::simd_all(metal::isfinite(entry.x)) ? self(self, base + lanes, result) : result;
    };
    const auto direct = [&](const auto& self, const uint index, const float4 held) -> float4 {
        const float4 texel = site(index);
        return metal::isfinite(texel.x) ? self(self, index + 1U, compose(held, texel)) : held;
    };
    output.write(aligned ? sweep(sweep, 0U, behind) : direct(direct, 0U, behind), position);
}
