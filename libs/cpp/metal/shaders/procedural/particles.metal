#include "metal/shaders/procedural/particles.h"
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

struct Placed {
    uint lattice;
    uint first;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOTES]

inline auto mote_lattice(const metal::texture2d<float, metal::access::read> lattices, const uint index) -> Mote_lattice {
    return Mote_lattice{lattices.read(uint2(3U * index, 0U)), lattices.read(uint2(3U * index + 1U, 0U)), lattices.read(uint2(3U * index + 2U, 0U))};
}

inline auto mote_at(constant Particle_parameters& particles, const Mote_lattice lattice, const float3 site, const float side, const uint field) -> Mote {
    const float4 point = float4(site.xy - lattice.travel.xy, site.z, 0.0F);
    const float4 position = white(4, point, branch(field, 0U));
    const float4 draw = white(4, point, branch(field, 1U));
    const float depth = lattice.slice.y + lattice.slice.z * position.w;
    const float scale = metal::pow(particles.depth, -depth);
    const float2 drawn = cell_draw(particles.cells, draw);
    const float core = side * particles.cells.spacing * scale * drawn.x;
    return Mote{
        point, draw, (site.xy + position.yz) * lattice.window.x + lattice.travel.zw, position.x, depth, scale, core, core + side * particles.defocus * metal::abs(scale - particles.focal), drawn.y};
}

inline auto mote_reach(constant Particle_parameters& particles, const float optical) -> float2 {
    const float grown = optical * (particles.iris.circumradius + particles.cells.softness / 2.0F);
    return float2(grown / particles.iris.squeeze, grown);
}

inline auto mote_carried(constant Particle_parameters& particles, const Mote mote, const float delay) -> float2 { return mote.rest + float2(particles.velocity) * mote.scale * delay; }

inline auto mote_swept(constant Particle_parameters& particles, const Mote mote, const float2 middle, const float side) -> float4 {
    const float2 early = middle + mote_carried(particles, mote, -particles.shutter) * side;
    const float2 late = middle + mote_carried(particles, mote, 0.0F) * side;
    const float2 slack = mote_reach(particles, mote.optical) + particles.turbulence * mote.scale * side;
    return float4(metal::min(early, late) - slack, metal::max(early, late) + slack);
}

inline auto mote_moved(constant Particle_parameters& particles, const Mote mote, const float delay, const float2 middle, const float side, const uint field) -> float2 {
    const float2 at = mote_carried(particles, mote, delay);
    const float4 sample = float4(at / (mote.scale * particles.eddy), particles.evolution * (particles.time + delay), 0.0F);
    const float2 wind =
        particles.turbulence == 0.0F
            ? float2(0.0F)
            : metal::clamp(2.0F * float2(noise_sample(particles.wind, sample, branch(field, 2U)).value, noise_sample(particles.wind, sample, branch(field, 3U)).value) - 1.0F, -1.0F, 1.0F);
    return middle + (at + particles.turbulence * mote.scale * wind) * side;
}

inline auto mote_placed(const metal::texture2d<float, metal::access::read> lattices, const uint index) -> Placed {
    uint first = 0U;
    uint lattice = 0U;
    for (; lattice < lattices.get_width() / 3U; ++lattice) {
        const float4 window = lattices.read(uint2(3U * lattice, 0U));
        const uint count = uint(window.z * window.w);
        if (index < first + count) {
            break;
        }
        first += count;
    }
    return Placed{lattice, first};
}

// --- [COVERAGE]

inline auto mote_covered(constant Particle_parameters& particles, const float radius, const float4 box, const rasm_metal_table_texture quadrature) -> float3 {
    const float3 radii = iris_radii(radius, particles.fringe);
    const float ramp = particles.cells.softness * radius;
    const float red = iris_mass(particles.iris, radii.x, ramp, box, quadrature);
    const float green = radii.y == radii.x ? red : iris_mass(particles.iris, radii.y, ramp, box, quadrature);
    const float blue = radii.z == radii.x ? red : radii.z == radii.y ? green : iris_mass(particles.iris, radii.z, ramp, box, quadrature);
    return float3(red, green, blue);
}

inline auto mote_plane(constant Particle_parameters& particles, const rasm_metal_table_texture quadrature) -> float3 {
    const float3 radii = iris_radii(1.0F, particles.fringe);
    const float3 halves = radii * particles.iris.circumradius + particles.cells.softness;
    const float ramp = particles.cells.softness;
    const float red = iris_mass(particles.iris, radii.x, ramp, float4(-halves.x / particles.iris.squeeze, -halves.x, halves.x / particles.iris.squeeze, halves.x), quadrature);
    if (particles.fringe == 0.0F) {
        return float3(red);
    }
    return float3(red,
                  iris_mass(particles.iris, radii.y, ramp, float4(-halves.y / particles.iris.squeeze, -halves.y, halves.y / particles.iris.squeeze, halves.y), quadrature),
                  iris_mass(particles.iris, radii.z, ramp, float4(-halves.z / particles.iris.squeeze, -halves.z, halves.z / particles.iris.squeeze, halves.z), quadrature));
}

inline auto mote_folded(constant Particle_parameters& particles,
                        const float4 folded,
                        const Mote mote,
                        const metal::texture2d<float, metal::access::read> table,
                        const rasm_metal_table_texture quadrature,
                        const float3 plane,
                        const float4 pixel,
                        const float2 middle,
                        const float side,
                        const float delay,
                        const uint field) -> float4 {
    const float2 point = mote_moved(particles, mote, delay, middle, side, field);
    const float2 reach = mote_reach(particles, mote.optical);
    if (metal::any(point + reach <= pixel.xy || point - reach >= pixel.zw)) {
        return folded;
    }
    const uint count = table.get_width() / 3U;
    const float4 spectrum = ramp_sample(table, 0U, count, 0.0F, mote.draw.x);
    const float4 coat = particles.covering != 0U ? ramp_sample(table, count, count, 0.0F, mote.draw.x) : float4(0.0F);
    const float3 tint = metal::mix(float3(1.0F), ramp_sample(table, 2U * count, count, 0.0F, mote.draw.x).rgb, particles.incandescence);
    const float3 area = mote.optical * mote.optical * plane;
    const float energy = particles.radiance * spectrum.a * mote.gain * M_PI_F * mote.core * mote.core;
    const float3 light = metal::select(float3(0.0F), spectrum.rgb * tint * energy / area, area != 0.0F);
    const float3 covered = mote_covered(particles, mote.optical, pixel - float4(point, point), quadrature);
    const float twinkle =
        particles.twinkle == 0.0F ? 1.0F : 1.0F - particles.twinkle * noise_sample(particles.glint, float4(mote.point.xyz, particles.twinkle_rate * (particles.time + delay)), branch(field, 4U)).value;
    const float opacity = (covered.x + covered.y + covered.z) / 3.0F * mote.gain * coat.a;
    return (1.0F - opacity) * folded + opacity * float4(coat.rgb, 1.0F) + float4(covered * light * twinkle, 0.0F);
}

inline auto mote_near(constant Particle_parameters& particles, const Mote mote, const float4 pixel, const float2 middle, const float side) -> bool {
    const float4 swept = mote_swept(particles, mote, middle, side);
    return metal::all(swept.xy < pixel.zw && swept.zw > pixel.xy);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void dust_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> lattices [[texture(1)]],
                           constant Dust_field& parameters [[buffer(0)]],
                           constant rasm_metal_grid_origin& origin [[buffer(1)]],
                           const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float2 middle = float2(parameters.width, parameters.height) / 2.0F;
    const float side = float(metal::min(parameters.width, parameters.height));
    const Placed placed = mote_placed(lattices, position.x);
    const uint index = metal::min(placed.lattice, lattices.get_width() / 3U - 1U);
    const Mote_lattice lattice = mote_lattice(lattices, index);
    const float top = metal::floor(((float(position.y * parameters.particles.band) - middle.y) / side - lattice.slice.x) / lattice.window.x) - 1.0F;
    const uint local = position.x - placed.first;
    const float3 site = float3(lattice.window.y + float(local % uint(lattice.window.z)), top + float(local / uint(lattice.window.z)), float(index));
    const Mote mote = mote_at(parameters.particles, lattice, site, side, seeded(parameters.particles.seed));
    const float4 swept = mote_swept(parameters.particles, mote, middle, side);
    const bool shown = placed.lattice == index && mote.presence < parameters.particles.cells.density && metal::ceil(swept.w) >= float(position.y * parameters.particles.band)
                       && metal::floor(swept.y) < float((position.y + 1U) * parameters.particles.band);
    output.write(float4(shown && metal::isfinite(mote.depth) ? mote.depth : -INFINITY, site), position);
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
    const float2 middle = float2(output.get_width(), output.get_height()) / 2.0F;
    const float side = float(metal::min(output.get_width(), output.get_height()));
    const float4 pixel = float4(float2(position), float2(position) + 1.0F);
    const uint band = position.y / particles.band;
    const uint field = seeded(particles.seed);
    uint held[held_candidates];
    uint count = 0U;
    uint resume = motes.get_width();
    for (uint index = 0U; index < motes.get_width(); ++index) {
        const float4 texel = motes.read(uint2(index, band));
        if (!metal::isfinite(texel.x)) {
            break;
        }
        const Mote mote = mote_at(particles, mote_lattice(lattices, uint(texel.w)), texel.yzw, side, field);
        if (!mote_near(particles, mote, pixel, middle, side)) {
            continue;
        }
        if (count == held_candidates) {
            resume = index;
            break;
        }
        held[count++] = index;
    }
    const float3 plane = count > 0U ? mote_plane(particles, quadrature) : float3(0.0F);
    float4 sum = float4(0.0F);
    for (uint node = 0U; count > 0U && node < rule.get_width(); ++node) {
        const float4 sample = rule.read(uint2(node, 0U));
        const float delay = -particles.shutter * (1.0F - sample.x);
        float4 folded = float4(0.0F);
        for (uint index = 0U; index < count; ++index) {
            const float4 texel = motes.read(uint2(held[index], band));
            const Mote mote = mote_at(particles, mote_lattice(lattices, uint(texel.w)), texel.yzw, side, field);
            folded = mote_folded(particles, folded, mote, table, quadrature, plane, pixel, middle, side, delay, field);
        }
        for (uint index = resume; index < motes.get_width(); ++index) {
            const float4 texel = motes.read(uint2(index, band));
            if (!metal::isfinite(texel.x)) {
                break;
            }
            const Mote mote = mote_at(particles, mote_lattice(lattices, uint(texel.w)), texel.yzw, side, field);
            folded = mote_near(particles, mote, pixel, middle, side) ? mote_folded(particles, folded, mote, table, quadrature, plane, pixel, middle, side, delay, field) : folded;
        }
        sum += folded * sample.y * (1.0F - particles.fade + particles.fade * sample.x) / (1.0F - particles.fade / 2.0F);
    }
    output.write(sum, position);
}
