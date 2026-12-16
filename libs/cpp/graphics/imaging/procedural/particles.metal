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

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint held_candidates = 32U;

// --- [MODELS] --------------------------------------------------------------------------

struct Mote_lattice {
    float4 window;
    float4 travel;
    float4 slice;
};

struct Mote {
    Scattered element;
    float2 reach;
    float depth;
    float scale;
    float core;
    float optical;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOTES]

inline auto mote_lattice(const rasm_metal_table_texture lattices, const uint index) -> Mote_lattice {
    return {lattices.read(uint2(3U * index, 0U)), lattices.read(uint2(3U * index + 1U, 0U)), lattices.read(uint2(3U * index + 2U, 0U))};
}

inline auto mote_reach(constant Particle_layer& particles) -> float2 {
    const float grown = particles.disc.circumradius + particles.softness / 2.0F;
    return float2(grown / particles.disc.squeeze, grown);
}

inline auto mote_at(constant Particle_layer& particles, const rasm_metal_table_texture lattices, const float2 extent) {
    return [lattices, &particles, read = varied_across(extent), side = metal::min(extent.x, extent.y), unit = mote_reach(particles)](const float3 site) __attribute__((always_inline)) -> Mote {
        const auto [window, travel, slice] = mote_lattice(lattices, uint(site.z));
        const Scattered element = scatter_element(particles.elements, Scatter_lattice{travel.zw, int2(travel.xy), window.x, 0.0F, 0.0F, 1.0F, int(site.z)}, int2(site.xy), 0.0F, read);
        const float depth = slice.y + slice.z * element.draw.y;
        const float scale = metal::fast::powr(particles.depth, -depth);
        const float core = side * scale * element.size;
        const float optical = core + side * particles.defocus * metal::abs(scale - particles.focal);
        return Mote{element, optical * unit, depth, scale, core, optical};
    };
}

inline auto mote_carried(constant Particle_layer& particles, const Mote mote, const float delay) -> float2 { return mote.element.site + float2(particles.velocity) * mote.scale * delay; }

inline auto mote_swept(constant Particle_layer& particles, const Mote mote, const float2 extent) -> float4 {
    const float side = metal::min(extent.x, extent.y);
    const float2 early = extent / 2.0F + mote_carried(particles, mote, -particles.shutter) * side;
    const float2 late = extent / 2.0F + mote.element.site * side;
    const float2 slack = mote.reach + particles.turbulence * mote.scale * side;
    return float4(metal::min(early, late) - slack, metal::max(early, late) + slack);
}

inline auto mote_placed(const rasm_metal_table_texture lattices, const uint index) -> uint2 {
    const auto placed = [=](const auto& self, const uint lattice, const uint local) -> uint2 {
        const float4 window = lattices.read(uint2(3U * lattice, 0U));
        const uint count = uint(window.z * window.w);
        return local >= count && lattice + 1U < lattices.get_width() / 3U ? self(self, lattice + 1U, local - count) : uint2(lattice, local);
    };
    return placed(placed, 0U, index);
}

// --- [COVERAGE]

inline auto mote_covered(constant Particle_layer& particles, const float radius, const float4 box, const rasm_metal_table_texture quadrature) -> float3 {
    const float3 radii = iris_radii(radius, particles.fringe);
    const auto mass = [&](const auto edge) __attribute__((always_inline)) { return iris_mass(particles.disc, edge, particles.softness * radius, box, quadrature); };
    return particles.fringe == 0.0F ? float3(mass(radii.x)) : mass(radii);
}

[[gnu::always_inline]] inline auto mote_folded(
    constant Particle_layer& particles, const rasm_metal_table_texture table, const rasm_metal_table_texture quadrature, const float4 pixel, const float2 extent) {
    const float2 unit = mote_reach(particles);
    const float3 plane = mote_covered(particles, 1.0F, float4(-unit, unit), quadrature);
    const uint field = seeded(particles.elements.seed);
    const auto painted = [pixel, plane, &particles, table, quadrature, glint = branch(field, 4U)](const float4 folded, const Mote mote, const float delay, const float2 point)
                             __attribute__((always_inline)) -> float4 {
        const auto ramp = [&](const uint first, const uint count, const float at) __attribute__((always_inline)) { return ramp_sample(table, first, count, 0.0F, at); };
        const float4 spectrum = ramp(0U, particles.colors_count, mote.element.draw.x);
        const float4 coat = particles.covering != 0U ? ramp(particles.colors_count, particles.coating_count, mote.element.draw.x) : float4(0.0F);
        const float heat = metal::mix(mote.element.draw.x, 1.0F - mote.element.age, particles.cooling);
        const float3 tint = metal::mix(float3(1.0F), ramp(particles.colors_count + particles.coating_count, particles.glow_count, heat).rgb, particles.incandescence);
        const float3 area = mote.optical * mote.optical * plane;
        const float gain = mote.element.gain * mote.element.share;
        const float energy = particles.radiance * spectrum.a * gain * M_PI_F * mote.core * mote.core;
        const float3 light = metal::select(float3(0.0F), spectrum.rgb * tint * energy / area, area != 0.0F);
        const float3 covered = mote_covered(particles, mote.optical, pixel - float4(point, point), quadrature);
        const float4 spark = float4(1024.0F * mote.element.draw.zw, 0.0F, particles.twinkle_rate * (particles.elements.time + delay));
        const float twinkle = particles.twinkle == 0.0F ? 1.0F : 1.0F - particles.twinkle * noise_sample(particles.glint, spark, glint).value;
        const float thin = safe_div(mote.core * mote.core, mote.optical * mote.optical, 1.0F);
        const float opacity = metal::saturate((covered.x + covered.y + covered.z) / 3.0F * gain * coat.a * thin);
        return metal::mix(folded, float4(coat.rgb, 1.0F), opacity) + float4(covered * light * twinkle, 0.0F);
    };
    return [pixel, painted, centre = extent / 2.0F, winds = uint2(branch(field, 2U), branch(field, 3U)), &particles, side = metal::min(extent.x, extent.y)](
               const float4 folded, const Mote mote, const float delay) __attribute__((always_inline)) -> float4 {
        const float2 at = mote_carried(particles, mote, delay);
        const float sway = particles.turbulence * mote.scale;
        const auto apart = [&](const float2 low, const float2 high) { return metal::any(centre + high * side + mote.reach <= pixel.xy || centre + low * side - mote.reach >= pixel.zw); };
        const auto blown = [&]() __attribute__((always_inline)) {
            const float4 sample = float4(at / (mote.scale * particles.eddy), particles.evolution * (particles.elements.time + delay), 0.0F);
            return float2(noise_sample(particles.wind, sample, winds.x).value, noise_sample(particles.wind, sample, winds.y).value);
        };
        const float2 wind = particles.turbulence == 0.0F || apart(at - metal::abs(sway), at + metal::abs(sway)) ? float2(0.5F) : blown();
        const float2 moved = at + sway * metal::clamp(2.0F * wind - 1.0F, -1.0F, 1.0F);
        return apart(moved, moved) ? folded : painted(folded, mote, delay, centre + moved * side);
    };
}

inline auto mote_near(constant Particle_layer& particles, const Mote mote, const float4 pixel, const float2 extent) -> bool {
    const float4 swept = mote_swept(particles, mote, extent);
    return metal::all(swept.xy < pixel.zw && swept.zw > pixel.xy);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void dust_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> lattices [[texture(1)]],
    constant Dust_field& parameters [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    constant Particle_layer& particles = parameters.particles;
    const float2 extent = float2(parameters.width, parameters.height);
    const float2 rows = float2(uint2(position.y, position.y + 1U) * particles.band);
    const auto [index, local] = mote_placed(lattices, position.x);
    const auto [window, travel, slice] = mote_lattice(lattices, index);
    const float top = metal::floor(((rows.x - extent.y / 2.0F) / metal::min(extent.x, extent.y) - slice.x) / window.x) - 1.0F;
    const float3 site = float3(window.y + float(local % uint(window.z)), top + float(local / uint(window.z)), float(index));
    const Mote mote = mote_at(particles, lattices, extent)(site);
    const float4 swept = mote_swept(particles, mote, extent);
    const bool shown = mote.element.share > 0.0F && metal::ceil(swept.w) >= rows.x && metal::floor(swept.y) < rows.y;
    output.write(float4(metal::select(-INFINITY, mote.depth, shown), site), position);
}

[[kernel]] void particle_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> motes [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    metal::texture2d<float, metal::access::read> lattices [[texture(3)]],
    metal::texture2d<float, metal::access::read> rule [[texture(4)]],
    metal::texture2d<float, metal::access::read> quadrature [[texture(5)]],
    constant Particle_layer& particles [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float2 extent = float2(texture_extent(output));
    const float4 pixel = float4(float2(position), float2(position) + 1.0F);
    const auto mote_of = mote_at(particles, lattices, extent);
    const float scene =
        metal::is_null_texture(particles.scene) ? INFINITY : particles.scene.read(uint2((float2(position) + 0.5F) / extent * float2(texture_extent(particles.scene)))).r;
    const float4 behind =
        particles.haze > 0.0F ? float4(ramp_sample(table, particles.colors_count, particles.coating_count, 0.0F, 0.5F).rgb, 1.0F) * particles.haze : float4(0.0F);
    const auto texel_at = [&, row = position.y / particles.band, width = motes.get_width()](const uint index) { return index < width ? motes.read(uint2(index, row)) : float4(-INFINITY); };
    uint held[held_candidates + 1U];
    const auto gathered = [&](const auto& self, const uint count, const uint index) -> uint {
        held[count] = index;
        const float4 texel = texel_at(index);
        const uint next = metal::isfinite(texel.x) ? count + uint(mote_near(particles, mote_of(texel.yzw), pixel, extent)) : ~0U;
        return next <= held_candidates ? self(self, next, index + 1U) : count;
    };
    const auto exposed = [&] {
        const auto painted = mote_folded(particles, table, quadrature, pixel, extent);
        const auto layered = [&](const float4 folded, const Mote mote, const uint slot, const float delay) {
            return particles.nearest < scene * mote.scale && (slot < held_candidates || mote_near(particles, mote, pixel, extent)) ? painted(folded, mote, delay) : folded;
        };
        const auto stacked = [&](const auto& self, const float4 folded, const uint slot, const float delay) -> float4 {
            const float4 texel = texel_at(held[metal::min(slot, held_candidates)] + metal::subsat(slot, held_candidates));
            return metal::isfinite(texel.x) ? self(self, layered(folded, mote_of(texel.yzw), slot, delay), slot + 1U, delay) : folded;
        };
        const auto summed = [&](const auto& self, const float4 sum, const uint node) -> float4 {
            const float4 sample = rule.read(uint2(node, 0U));
            const float4 folded = stacked(stacked, behind, 0U, -particles.shutter * (1.0F - sample.x));
            const float4 next = sum + folded * (sample.y * metal::mix(1.0F, sample.x, particles.fade) / (1.0F - particles.fade / 2.0F));
            return node + 1U < rule.get_width() ? self(self, next, node + 1U) : next;
        };
        return summed(summed, float4(0.0F), 0U);
    };
    output.write(gathered(gathered, 0U, 0U) > 0U ? exposed() : behind, position);
}
