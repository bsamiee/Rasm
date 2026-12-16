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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOTES]

inline auto mote_lattice(const metal_table_texture lattices, const uint index) -> metal::float3x4 {
    const uint first = 3U * index;
    return metal::float3x4(lattices.read(uint2(first, 0U)), lattices.read(uint2(first + 1U, 0U)), lattices.read(uint2(first + 2U, 0U)));
}

inline auto mote_reach(constant Particle_layer& particles) -> float2 {
    const float grown = particles.disc.circumradius + particles.softness / 2.0F;
    return float2(grown / particles.disc.squeeze, grown);
}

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
                       return Mote{element, emitter.z > 0.0F && particles.launch != 0.0F ? launched() : velocity, optical * unit, depth, scale, core, optical};
                   };
                   return element.share > 0.0F && (emitter.z <= 0.0F || metal::length_squared(element.site - emitter.xy) <= emitter.z * emitter.z) ? placed() : Mote{};
               };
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
    const float2 slack = mote.reach + metal::abs(particles.turbulence) * mote.scale * side;
    const float2 center = extent / 2.0F;
    return center.xyxy + side * float4(low.x, bottom, high.x, top) + float4(-slack, slack);
}

inline auto mote_exposure(constant Particle_layer& particles, const Mote mote, const float4 pixel, const float2 extent) -> float2 {
    const float age = mote_age(particles, mote);
    const float oldest = particles.emitter.z > 0.0F ? metal::min(particles.shutter, age) : particles.shutter;
    const auto visible = [&]() __attribute__((always_inline)) {
        const float side = metal::min(extent.x, extent.y);
        const float2 slack = mote.reach + metal::abs(particles.turbulence) * mote.scale * side;
        const float2 center = extent / 2.0F + side * mote_carried(particles, mote, 0.0F);
        const float2 speed = side * mote.velocity;
        const float2 early = safe_div(pixel.xy - center - slack, speed);
        const float2 late = safe_div(pixel.zw - center + slack, speed);
        const float2 near = metal::select(metal::min(early, late), float2(-oldest), speed == 0.0F);
        const float2 far = metal::select(metal::max(early, late), float2(0.0F), speed == 0.0F);
        return float2(metal::max(-oldest, metal::max(near.x, near.y)), metal::min(0.0F, metal::min(far.x, far.y)));
    };
    return particles.gravity != 0.0F || (particles.emitter.z > 0.0F && metal::isfinite(particles.emitter.w)) ? float2(-oldest, 0.0F) : visible();
}

// --- [COVERAGE]

inline auto mote_covered(constant Particle_layer& particles, const float radius, const float softness, const float4 box, const metal_table_texture quadrature) -> float3 {
    const float3 radii = iris_radii(radius, particles.fringe);
    const auto mass = [&](const auto edge) __attribute__((always_inline)) { return iris_mass(particles.disc, edge, softness * radius, box, quadrature); };
    return particles.fringe == 0.0F ? float3(mass(radii.x)) : mass(radii);
}

[[gnu::always_inline]] inline auto mote_folded(constant Particle_layer& particles, const metal_table_texture table, const metal_table_texture quadrature, const float4 pixel, const float2 extent) {
    const auto normalization = [&] {
        const auto iris = particles.disc;
        const float width = particles.softness;
        const float3 radius = iris.circumradius * iris_radii(1.0F, particles.fringe);
        const bool circular = iris.roundness == 1.0F && iris.obstruction == 0.0F && metal::all(radius >= width / 2.0F);
        const float2 unit = mote_reach(particles);
        const float3 area = circular ? (M_PI_F / iris.squeeze) * (radius * radius + width * width / 12.0F) : mote_covered(particles, 1.0F, width, float4(-unit, unit), quadrature);
        return safe_div(float3(particles.radiance * M_PI_F), area);
    };
    const float3 flux = metal::simd_broadcast_first(particles.radiance > 0.0F && metal::simd_is_first() ? normalization() : float3(0.0F));
    const uint field = seeded(particles.elements.seed);
    return [pixel, flux, &particles, table, quadrature, extent, center = extent / 2.0F, side = metal::min(extent.x, extent.y), field](const Mote mote) __attribute__((always_inline)) {
        const float gain = mote.element.gain * mote.element.share;
        const float spread = safe_div(mote.core * mote.core, mote.optical * mote.optical);
        const float4 coat = particles.covering != 0U ? ramp_sample(table, particles.colors_count, particles.coating_count, 0.0F, mote.element.draw.x) : float4(0.0F);
        const auto emission = [&]() __attribute__((always_inline)) {
            const float4 spectrum = ramp_sample(table, 0U, particles.colors_count, 0.0F, mote.element.draw.x);
            const auto heated = [&]() __attribute__((always_inline)) {
                const float heat = metal::mix(mote.element.draw.x, 1.0F - mote.element.age, particles.cooling);
                const float3 glow = ramp_sample(table, particles.colors_count + particles.coating_count, particles.glow_count, 0.0F, heat).rgb;
                return metal::mix(float3(1.0F), glow, particles.incandescence);
            };
            const float3 tint = particles.incandescence != 0.0F ? heated() : float3(1.0F);
            return spectrum.rgb * tint * flux * (spectrum.a * gain * spread);
        };
        const float3 light = particles.radiance > 0.0F ? emission() : float3(0.0F);
        return [pixel, coat, light, mote, &particles, quadrature, extent, center, side, field, gain, spread](const float4 folded, const float delay) __attribute__((always_inline)) -> float4 {
            const float2 path = mote_carried(particles, mote, delay);
            const float2 at = particles.emitter.z > 0.0F ? float2(path.x, metal::min(path.y, 2.0F * particles.emitter.w - path.y)) : path;
            const float sway = particles.turbulence * mote.scale;
            const auto apart = [&](const float2 place, const float slack) __attribute__((always_inline)) {
                const float2 point = center + place * side;
                const float2 reach = mote.reach + slack * side;
                return metal::any(point + reach <= pixel.xy || point - reach >= pixel.zw);
            };
            const auto blown = [&]() __attribute__((always_inline)) {
                const float4 sample = float4(at / (mote.scale * particles.eddy), particles.evolution * (particles.elements.time + delay), 0.0F);
                const auto wind = [&](const uint lane) __attribute__((always_inline)) { return noise_sample(particles.wind, sample, branch(field, lane)).value; };
                return at + sway * metal::clamp(2.0F * float2(wind(2U), wind(3U)) - 1.0F, -1.0F, 1.0F);
            };
            const float2 moved = sway == 0.0F || particles.eddy <= 0.0F || apart(at, metal::abs(sway)) ? at : blown();
            const auto painted = [&]() __attribute__((always_inline)) {
                const float2 point = center + moved * side;
                const float4 box = pixel - point.xyxy;
                const float2 oblique = 2.0F * (side * moved) / extent * (particles.cat_eye * mote.optical);
                const auto opening = [&](const float radius, const float softness) __attribute__((always_inline)) {
                    const float3 front = mote_covered(particles, radius, softness, box, quadrature);
                    return particles.cat_eye > 0.0F && metal::any(front > 0.0F) ? metal::min(front, mote_covered(particles, radius, softness, box - oblique.xyxy, quadrature)) : front;
                };
                const float3 covered = opening(mote.optical, particles.softness);
                const float3 rim = particles.rim > 0.0F && metal::any(covered > 0.0F) ? covered - opening(mote.optical * 0.78F, metal::max(particles.softness, 0.34F)) : float3(0.0F);
                const float opacity = metal::saturate(metal::dot(covered, float3(1.0F / 3.0F)) * gain * coat.a * spread);
                const float4 spark = float4(1024.0F * mote.element.draw.zw, 0.0F, particles.twinkle_rate * (particles.elements.time + delay));
                const float twinkle = particles.twinkle == 0.0F || particles.radiance == 0.0F ? 1.0F : 1.0F - particles.twinkle * noise_sample(particles.glint, spark, branch(field, 4U)).value;
                return metal::mix(folded, float4(coat.rgb, 1.0F), opacity) + float4((covered + particles.rim * metal::max(rim, 0.0F)) * light * twinkle, 0.0F);
            };
            return (particles.emitter.z > 0.0F && delay < -mote_age(particles, mote)) || apart(moved, 0.0F) ? folded : painted();
        };
    };
}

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
    const Mote mote = mote_at(particles, extent)(site, lattice);
    const float4 swept = mote_swept(particles, mote, extent);
    const bool shown = mote.element.share > 0.0F && swept.w > rows.x && swept.y < rows.y;
    output.write(float4(metal::select(-INFINITY, mote.depth, shown), site), position);
}

[[kernel]] void particle_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> motes [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    metal::texture2d<float, metal::access::read> lattices [[texture(3)]],
    metal::texture2d<float, metal::access::read> rule [[texture(4)]],
    metal::texture2d<float, metal::access::read> quadrature [[texture(5)]],
    constant Particle_layer& particles [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float2 extent = float2(texture_extent(output));
    const float4 pixel = float4(float2(position), float2(position) + 1.0F);
    const auto mote_of = mote_at(particles, extent);
    const float scene = metal::is_null_texture(particles.scene) ? INFINITY : particles.scene.read(uint2((float2(position) + 0.5F) / extent * float2(texture_extent(particles.scene)))).r;
    const float4 behind = particles.haze > 0.0F ? float4(ramp_sample(table, particles.colors_count, particles.coating_count, 0.0F, 0.5F).rgb, 1.0F) * particles.haze : float4(0.0F);
    const auto paint = mote_folded(particles, table, quadrature, pixel, extent);
    const auto site = [&, row = position.y / particles.band](const uint index) __attribute__((always_inline)) { return index < motes.get_width() ? motes.read(uint2(index, row)) : float4(-INFINITY); };
    const auto particle = [&](const float4 texel) __attribute__((always_inline)) { return mote_of(texel.yzw, mote_lattice(lattices, uint(texel.w))); };
    const auto reaches = [&](const Mote mote) __attribute__((always_inline)) {
        const float4 swept = mote_swept(particles, mote, extent);
        return particles.nearest < scene * mote.scale && metal::all(swept.xy < pixel.zw && swept.zw > pixel.xy);
    };
    const auto stack = [&](const auto at, const uint known, const auto add) __attribute__((always_inline)) {
        const auto layer = [&](const auto& self, const uint index, const float4 held) __attribute__((always_inline)) -> float4 {
            const float4 texel = site(at(index));
            const auto deposited = [&]() __attribute__((always_inline)) {
                const Mote mote = particle(texel);
                return index < known || reaches(mote) ? add(held, mote, paint(mote)) : held;
            };
            if (!metal::isfinite(texel.x)) {
                return held;
            }
            [[clang::musttail]] return self(self, index + 1U, deposited());
        };
        return layer(layer, 0U, behind);
    };
    const auto integrated = [&](const float2 interval, const auto sample) __attribute__((always_inline)) {
        const float portion = (interval.y - interval.x) / particles.shutter;
        const auto summed = [&](const auto& self, const float4 sum, const uint node) __attribute__((always_inline)) -> float4 {
            const float2 term = rule.read(uint2(node, 0U)).xy;
            const float delay = metal::mix(interval.x, interval.y, term.x);
            const float weight = term.y * metal::fma(particles.fade, delay / particles.shutter, 1.0F);
            const float4 next = sum + weight * sample(delay);
            if (node + 1U == rule.get_width()) {
                return next * (portion / (1.0F - particles.fade / 2.0F));
            }
            [[clang::musttail]] return self(self, next, node + 1U);
        };
        return portion > 0.0F ? summed(summed, float4(0.0F), 0U) : float4(0.0F);
    };
    const auto exposed = [&] {
        return stack([](const uint index) { return index; },
            0U,
            [&](const float4 held, const Mote mote, const auto painted) __attribute__((always_inline)) {
                return particles.shutter == 0.0F
                           ? painted(held, 0.0F)
                           : held + integrated(mote_exposure(particles, mote, pixel, extent), [&](const float delay) __attribute__((always_inline)) { return painted(float4(0.0F), delay); });
            });
    };
    const auto coated = [&] {
        metal::array<uint, 32U> visible;
        const auto culled = [&](const auto& self, const uint index, const uint count) __attribute__((always_inline)) -> uint2 {
            const float4 texel = site(index);
            const auto retained = [&] {
                visible[count] = index;
                return count + 1U;
            };
            return count == visible.size() || !metal::isfinite(texel.x) ? uint2(count, index) : self(self, index + 1U, reaches(particle(texel)) ? retained() : count);
        };
        const uint2 span = culled(culled, 0U, 0U);
        const auto at = [&](const uint slot) __attribute__((always_inline)) { return slot < span.x ? visible[slot] : span.y + (slot - span.x); };
        const auto sample = [&](const float delay) __attribute__((always_inline)) {
            return stack(at, span.x, [&](const float4 held, const Mote, const auto painted) __attribute__((always_inline)) { return painted(held, delay); });
        };
        return span.x == 0U ? behind : integrated(float2(-particles.shutter, 0.0F), sample);
    };
    output.write(particles.covering == 0U && particles.radiance <= 0.0F ? behind : particles.covering == 0U || particles.shutter == 0.0F ? exposed() : coated(), position);
}
