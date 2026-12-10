#include "metal/shaders/compute/procedural/particles.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant uint held_candidates = 32U;

}

// --- [MODELS] --------------------------------------------------------------------------

struct Mote_lattice {
    float4 window;
    float4 travel;
    float4 slice;
};

struct Mote {
    float4 point;
    float4 draw;
    float2 rest;
    float presence;
    float depth;
    float scale;
    float core;
    float optical;
    float gain;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOTES]

inline auto mote_lattice(const rasm_metal_table_texture lattices, const uint index) -> Mote_lattice {
    return {lattices.read(uint2(3U * index, 0U)), lattices.read(uint2(3U * index + 1U, 0U)), lattices.read(uint2(3U * index + 2U, 0U))};
}

inline auto mote_at(constant Particle_parameters& particles, const rasm_metal_table_texture lattices, const float2 extent) {
    return [=, &particles, side = metal::min(extent.x, extent.y), field = seeded(particles.seed)](const float3 site) -> Mote {
        const auto [window, travel, slice] = mote_lattice(lattices, uint(site.z));
        const float4 point = float4(site.xy - travel.xy, site.z, 0.0F);
        const float4 position = white(4, point, branch(field, 0U));
        const float4 draw = white(4, point, branch(field, 1U));
        const float depth = slice.y + slice.z * position.w;
        const float scale = metal::pow(particles.depth, -depth);
        const float2 drawn = cell_draw(particles.cells, draw);
        const float core = side * particles.cells.spacing * scale * drawn.x;
        return Mote{point, draw, (site.xy + position.yz) * window.x + travel.zw, position.x, depth, scale, core, core + side * particles.defocus * metal::abs(scale - particles.focal), drawn.y};
    };
}

inline auto mote_reach(constant Particle_parameters& particles, const float optical) -> float2 {
    const float grown = optical * (particles.iris.circumradius + particles.cells.softness / 2.0F);
    return float2(grown / particles.iris.squeeze, grown);
}

inline auto mote_carried(constant Particle_parameters& particles, const Mote mote, const float delay) -> float2 { return mote.rest + float2(particles.velocity) * mote.scale * delay; }

inline auto mote_swept(constant Particle_parameters& particles, const Mote mote, const float2 extent) -> float4 {
    const float side = metal::min(extent.x, extent.y);
    const float2 early = extent / 2.0F + mote_carried(particles, mote, -particles.shutter) * side;
    const float2 late = extent / 2.0F + mote.rest * side;
    const float2 slack = mote_reach(particles, mote.optical) + particles.turbulence * mote.scale * side;
    return float4(metal::min(early, late) - slack, metal::max(early, late) + slack);
}

inline auto mote_moved(constant Particle_parameters& particles, const Mote mote, const float delay) -> float2 {
    const float2 at = mote_carried(particles, mote, delay);
    const float4 sample = float4(at / (mote.scale * particles.eddy), particles.evolution * (particles.time + delay), 0.0F);
    const uint2 fields = uint2(branch(seeded(particles.seed), 2U), branch(seeded(particles.seed), 3U));
    const float2 wind = particles.turbulence == 0.0F ? float2(0.0F) : float2(noise_sample(particles.wind, sample, fields.x).value, noise_sample(particles.wind, sample, fields.y).value);
    return at + particles.turbulence * mote.scale * metal::clamp(2.0F * wind - 1.0F, -1.0F, 1.0F);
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

inline auto mote_covered(constant Particle_parameters& particles, const float radius, const float4 box, const rasm_metal_table_texture quadrature) -> float3 {
    const float3 radii = iris_radii(radius, particles.fringe);
    const auto mass = [&](const float edge) { return iris_mass(particles.iris, edge, particles.cells.softness * radius, box, quadrature); };
    return particles.fringe == 0.0F ? float3(mass(radii.x)) : float3(mass(radii.x), mass(radii.y), mass(radii.z));
}

inline auto mote_folded(constant Particle_parameters& particles, const rasm_metal_table_texture table, const rasm_metal_table_texture quadrature, const float4 pixel, const float2 extent) {
    const float2 unit = mote_reach(particles, 1.0F);
    const float3 plane = mote_covered(particles, 1.0F, float4(-unit, unit), quadrature);
    const auto painted = [&particles, table, quadrature, pixel, plane](const float4 folded, const Mote mote, const float delay, const float2 point) -> float4 {
        const auto ramp = [&](const uint first, const uint count) { return ramp_sample(table, first, count, 0.0F, mote.draw.x); };
        const float4 spectrum = ramp(0U, particles.colors_count);
        const float4 coat = particles.covering != 0U ? ramp(particles.colors_count, particles.coating_count) : float4(0.0F);
        const float3 tint = metal::mix(float3(1.0F), ramp(particles.colors_count + particles.coating_count, particles.glow_count).rgb, particles.incandescence);
        const float3 area = mote.optical * mote.optical * plane;
        const float energy = particles.radiance * spectrum.a * mote.gain * M_PI_F * mote.core * mote.core;
        const float3 light = metal::select(float3(0.0F), spectrum.rgb * tint * energy / area, area != 0.0F);
        const float3 covered = mote_covered(particles, mote.optical, pixel - float4(point, point), quadrature);
        const float4 spark = float4(mote.point.xyz, particles.twinkle_rate * (particles.time + delay));
        const float twinkle = particles.twinkle == 0.0F ? 1.0F : 1.0F - particles.twinkle * noise_sample(particles.glint, spark, branch(seeded(particles.seed), 4U)).value;
        const float opacity = (covered.x + covered.y + covered.z) / 3.0F * mote.gain * coat.a;
        return (1.0F - opacity) * folded + opacity * float4(coat.rgb, 1.0F) + float4(covered * light * twinkle, 0.0F);
    };
    return [&particles, extent, pixel, painted](const float4 folded, const Mote mote, const float delay) -> float4 {
        const float2 point = extent / 2.0F + mote_moved(particles, mote, delay) * metal::min(extent.x, extent.y);
        const float2 reach = mote_reach(particles, mote.optical);
        return metal::any(point + reach <= pixel.xy || point - reach >= pixel.zw) ? folded : painted(folded, mote, delay, point);
    };
}

inline auto mote_near(constant Particle_parameters& particles, const Mote mote, const float4 pixel, const float2 extent) -> bool {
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
    constant Particle_parameters& particles = parameters.particles;
    const float2 extent = float2(parameters.width, parameters.height);
    const float2 rows = float2(uint2(position.y, position.y + 1U) * particles.band);
    const auto [index, local] = mote_placed(lattices, position.x);
    const auto [window, travel, slice] = mote_lattice(lattices, index);
    const float top = metal::floor(((rows.x - extent.y / 2.0F) / metal::min(extent.x, extent.y) - slice.x) / window.x) - 1.0F;
    const float3 site = float3(window.y + float(local % uint(window.z)), top + float(local / uint(window.z)), float(index));
    const Mote mote = mote_at(particles, lattices, extent)(site);
    const float4 swept = mote_swept(particles, mote, extent);
    const bool shown = mote.presence < particles.cells.density && metal::ceil(swept.w) >= rows.x && metal::floor(swept.y) < rows.y;
    output.write(float4(metal::select(-INFINITY, mote.depth, shown), site), position);
}

[[kernel]] void particle_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                               metal::texture2d<float, metal::access::read> motes [[texture(1)]],
                               metal::texture2d<float, metal::access::read> table [[texture(2)]],
                               metal::texture2d<float, metal::access::read> lattices [[texture(3)]],
                               metal::texture2d<float, metal::access::read> rule [[texture(4)]],
                               metal::texture2d<float, metal::access::read> quadrature [[texture(5)]],
                               constant Particle_layer& parameters [[buffer(0)]],
                               constant rasm_metal_grid_origin& origin [[buffer(1)]],
                               const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    constant Particle_parameters& particles = parameters.particles;
    const float2 extent = float2(output.get_width(), output.get_height());
    const float4 pixel = float4(float2(position), float2(position) + 1.0F);
    const auto mote_of = mote_at(particles, lattices, extent);
    const auto texel_at = [&](const uint index) { return index < motes.get_width() ? motes.read(uint2(index, position.y / particles.band)) : float4(-INFINITY); };
    uint held[held_candidates + 1U]; // Last slot written keeps the row end, or the first mote a full list leaves out
    const auto gathered = [&](const auto& self, const uint count, const uint index) -> uint {
        held[count] = index;
        const float4 texel = texel_at(index);
        const uint next = metal::isfinite(texel.x) ? count + uint(mote_near(particles, mote_of(texel.yzw), pixel, extent)) : ~0U;
        return next <= held_candidates ? self(self, next, index + 1U) : count;
    };
    const auto exposed = [&] {
        const auto painted = mote_folded(particles, table, quadrature, pixel, extent);
        const auto layered = [&](const float4 folded, const Mote mote, const uint slot, const float delay) {
            return slot < held_candidates || mote_near(particles, mote, pixel, extent) ? painted(folded, mote, delay) : folded;
        };
        const auto stacked = [&](const auto& self, const float4 folded, const uint slot, const float delay) -> float4 {
            const float4 texel = texel_at(held[metal::min(slot, held_candidates)] + metal::subsat(slot, held_candidates));
            return metal::isfinite(texel.x) ? self(self, layered(folded, mote_of(texel.yzw), slot, delay), slot + 1U, delay) : folded;
        };
        const auto summed = [&](const auto& self, const float4 sum, const uint node) -> float4 {
            const float4 sample = rule.read(uint2(node, 0U));
            const float4 folded = stacked(stacked, float4(0.0F), 0U, -particles.shutter * (1.0F - sample.x));
            const float4 next = sum + folded * sample.y * metal::mix(1.0F, sample.x, particles.fade) / (1.0F - particles.fade / 2.0F);
            return node + 1U < rule.get_width() ? self(self, next, node + 1U) : next;
        };
        return summed(summed, float4(0.0F), 0U);
    };
    output.write(gathered(gathered, 0U, 0U) > 0U ? exposed() : float4(0.0F), position);
}
