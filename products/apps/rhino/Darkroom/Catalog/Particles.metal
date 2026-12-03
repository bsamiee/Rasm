#include <Hash.h>
#include <Iris.h>
#include <Noise.h>
#include <Sampling.h>
#include <ShaderTypes.h>

#include "Particles.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant uint held_candidates = 32U;

}

// --- [MODELS] --------------------------------------------------------------------------

struct MoteLattice {
    float4 Window;
    float4 Travel;
    float4 Slice;
};

struct Mote {
    float4 Point;
    float Presence;
    float4 Draw;
    float2 Rest;
    float Depth;
    float Scale;
    float Core;
    float Optical;
    float Gain;
};

struct Placed {
    uint Lattice;
    uint First;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOTES]

inline auto mote_lattice(const metal::texture2d<float, metal::access::read> lattices, const uint index) -> MoteLattice {
    return MoteLattice{lattices.read(uint2(3U * index, 0U)), lattices.read(uint2(3U * index + 1U, 0U)), lattices.read(uint2(3U * index + 2U, 0U))};
}

inline auto mote_at(constant ParticleParameters& particles, const MoteLattice lattice, const float3 site, const float side, const uint field) -> Mote {
    const float4 point = float4(site.xy - lattice.Travel.xy, site.z, 0.0F);
    const float4 position = white(4, point, branch(field, 0U));
    const float4 draw = white(4, point, branch(field, 1U));
    const float depth = lattice.Slice.y + lattice.Slice.z * position.w;
    const float scale = metal::pow(particles.Depth, -depth);
    const float2 drawn = cell_draw(particles.Cells, draw);
    const float core = side * particles.Cells.Spacing * scale * drawn.x;
    return Mote{
        point, position.x, draw, (site.xy + position.yz) * lattice.Window.x + lattice.Travel.zw, depth, scale, core, core + side * particles.Defocus * metal::abs(scale - particles.Focal), drawn.y};
}

inline auto mote_reach(constant ParticleParameters& particles, const float optical) -> float2 {
    const float grown = optical * (particles.Iris.Circumradius + particles.Cells.Softness / 2.0F);
    return float2(grown / particles.Iris.Squeeze, grown);
}

inline auto mote_carried(constant ParticleParameters& particles, const Mote mote, const float delay) -> float2 { return mote.Rest + float2(particles.Velocity) * mote.Scale * delay; }

inline auto mote_swept(constant ParticleParameters& particles, const Mote mote, const float2 middle, const float side) -> float4 {
    const float2 early = middle + mote_carried(particles, mote, -particles.Shutter) * side;
    const float2 late = middle + mote_carried(particles, mote, 0.0F) * side;
    const float2 slack = mote_reach(particles, mote.Optical) + particles.Turbulence * mote.Scale * side;
    return float4(metal::min(early, late) - slack, metal::max(early, late) + slack);
}

inline auto mote_moved(constant ParticleParameters& particles, const Mote mote, const float delay, const float2 middle, const float side, const uint field) -> float2 {
    const float2 at = mote_carried(particles, mote, delay);
    const float4 sample = float4(at / (mote.Scale * particles.Eddy), particles.Evolution * (particles.Time + delay), 0.0F);
    const float2 wind =
        particles.Turbulence == 0.0F
            ? float2(0.0F)
            : metal::clamp(2.0F * float2(noise_sample(particles.Wind, sample, branch(field, 2U)).Value, noise_sample(particles.Wind, sample, branch(field, 3U)).Value) - 1.0F, -1.0F, 1.0F);
    return middle + (at + particles.Turbulence * mote.Scale * wind) * side;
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

inline auto mote_covered(constant ParticleParameters& particles, const float radius, const float4 box, const TableTexture quadrature) -> float3 {
    const float3 radii = iris_radii(radius, particles.Fringe);
    const float ramp = particles.Cells.Softness * radius;
    const float red = iris_mass(particles.Iris, radii.x, ramp, box, quadrature);
    const float green = radii.y == radii.x ? red : iris_mass(particles.Iris, radii.y, ramp, box, quadrature);
    const float blue = radii.z == radii.x ? red : radii.z == radii.y ? green : iris_mass(particles.Iris, radii.z, ramp, box, quadrature);
    return float3(red, green, blue);
}

inline auto mote_plane(constant ParticleParameters& particles, const TableTexture quadrature) -> float3 {
    const float3 radii = iris_radii(1.0F, particles.Fringe);
    const float3 halves = radii * particles.Iris.Circumradius + particles.Cells.Softness;
    const float ramp = particles.Cells.Softness;
    return float3(iris_mass(particles.Iris, radii.x, ramp, float4(-halves.x / particles.Iris.Squeeze, -halves.x, halves.x / particles.Iris.Squeeze, halves.x), quadrature),
                  iris_mass(particles.Iris, radii.y, ramp, float4(-halves.y / particles.Iris.Squeeze, -halves.y, halves.y / particles.Iris.Squeeze, halves.y), quadrature),
                  iris_mass(particles.Iris, radii.z, ramp, float4(-halves.z / particles.Iris.Squeeze, -halves.z, halves.z / particles.Iris.Squeeze, halves.z), quadrature));
}

inline auto mote_folded(constant ParticleParameters& particles,
                        const float4 folded,
                        const float4 texel,
                        const metal::texture2d<float, metal::access::read> lattices,
                        const metal::texture2d<float, metal::access::read> table,
                        const TableTexture quadrature,
                        const float3 plane,
                        const float4 pixel,
                        const float2 middle,
                        const float side,
                        const float delay,
                        const uint field) -> float4 {
    const Mote mote = mote_at(particles, mote_lattice(lattices, uint(texel.w)), texel.yzw, side, field);
    const float2 point = mote_moved(particles, mote, delay, middle, side, field);
    const float2 reach = mote_reach(particles, mote.Optical);
    if (point.x + reach.x <= pixel.x || point.x - reach.x >= pixel.z || point.y + reach.y <= pixel.y || point.y - reach.y >= pixel.w) {
        return folded;
    }
    const uint count = table.get_width() / 3U;
    const float4 spectrum = ramp_sample(table, 0U, count, 0.0F, mote.Draw.x);
    const float4 coat = particles.Covering != 0U ? ramp_sample(table, count, count, 0.0F, mote.Draw.x) : float4(0.0F);
    const float3 tint = metal::mix(float3(1.0F), ramp_sample(table, 2U * count, count, 0.0F, mote.Draw.x).rgb, particles.Incandescence);
    const float3 area = mote.Optical * mote.Optical * plane;
    const float energy = particles.Radiance * spectrum.a * mote.Gain * M_PI_F * mote.Core * mote.Core;
    const float3 light = metal::select(float3(0.0F), spectrum.rgb * tint * energy / area, area != 0.0F);
    const float3 covered = mote_covered(particles, mote.Optical, pixel - float4(point, point), quadrature);
    const float twinkle =
        particles.Twinkle == 0.0F ? 1.0F : 1.0F - particles.Twinkle * noise_sample(particles.Glint, float4(mote.Point.xyz, particles.TwinkleRate * (particles.Time + delay)), branch(field, 4U)).Value;
    const float opacity = (covered.x + covered.y + covered.z) / 3.0F * mote.Gain * coat.a;
    return (1.0F - opacity) * folded + opacity * float4(coat.rgb, 1.0F) + float4(covered * light * twinkle, 0.0F);
}

inline auto mote_near(constant ParticleParameters& particles,
                      const float4 texel,
                      const metal::texture2d<float, metal::access::read> lattices,
                      const float4 pixel,
                      const float2 middle,
                      const float side,
                      const uint field) -> bool {
    const float4 swept = mote_swept(particles, mote_at(particles, mote_lattice(lattices, uint(texel.w)), texel.yzw, side, field), middle, side);
    return swept.x < pixel.z && swept.z > pixel.x && swept.y < pixel.w && swept.w > pixel.y;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void dust_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> lattices [[texture(1)]],
                           constant DustField& parameters [[buffer(0)]],
                           constant GridOrigin& origin [[buffer(1)]],
                           const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float2 middle = float2(parameters.Width, parameters.Height) / 2.0F;
    const float side = float(metal::min(parameters.Width, parameters.Height));
    const Placed placed = mote_placed(lattices, position.x);
    const uint index = metal::min(placed.Lattice, lattices.get_width() / 3U - 1U);
    const MoteLattice lattice = mote_lattice(lattices, index);
    const float top = metal::floor(((float(position.y * parameters.Particles.Band) - middle.y) / side - lattice.Slice.x) / lattice.Window.x) - 1.0F;
    const uint local = position.x - placed.First;
    const float3 site = float3(lattice.Window.y + float(local % uint(lattice.Window.z)), top + float(local / uint(lattice.Window.z)), float(index));
    const Mote mote = mote_at(parameters.Particles, lattice, site, side, seeded(parameters.Particles.Seed));
    const float4 swept = mote_swept(parameters.Particles, mote, middle, side);
    const bool shown = placed.Lattice == index && mote.Presence < parameters.Particles.Cells.Density && metal::ceil(swept.w) >= float(position.y * parameters.Particles.Band)
                       && metal::floor(swept.y) < float((position.y + 1U) * parameters.Particles.Band);
    output.write(float4(shown ? mote.Depth - metal::ldexp(float(position.x), -23) : -INFINITY, site), position);
}

[[kernel]] void particle_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                               metal::texture2d<float, metal::access::read> motes [[texture(1)]],
                               metal::texture2d<float, metal::access::read> table [[texture(2)]],
                               metal::texture2d<float, metal::access::read> lattices [[texture(3)]],
                               metal::texture2d<float, metal::access::read> rule [[texture(4)]],
                               metal::texture2d<float, metal::access::read> quadrature [[texture(5)]],
                               constant ParticleLayer& parameters [[buffer(0)]],
                               constant GridOrigin& origin [[buffer(1)]],
                               const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    constant ParticleParameters& particles = parameters.Particles;
    const float2 middle = float2(output.get_width(), output.get_height()) / 2.0F;
    const float side = float(metal::min(output.get_width(), output.get_height()));
    const float4 pixel = float4(float2(position), float2(position) + 1.0F);
    const uint band = position.y / particles.Band;
    const uint field = seeded(particles.Seed);
    uint held[held_candidates];
    uint count = 0U;
    uint resume = motes.get_width();
    for (uint index = 0U; index < motes.get_width(); ++index) {
        const float4 texel = motes.read(uint2(index, band));
        if (!metal::isfinite(texel.x)) {
            break;
        }
        if (mote_near(particles, texel, lattices, pixel, middle, side, field)) {
            if (count == held_candidates) {
                resume = index;
                break;
            }
            held[count++] = index;
        }
    }
    const float3 plane = count > 0U ? mote_plane(particles, quadrature) : float3(0.0F);
    float4 sum = float4(0.0F);
    for (uint node = 0U; count > 0U && node < rule.get_width(); ++node) {
        const float4 sample = rule.read(uint2(node, 0U));
        const float delay = -particles.Shutter * (1.0F - sample.x);
        float4 folded = float4(0.0F);
        for (uint index = 0U; index < count; ++index) {
            folded = mote_folded(particles, folded, motes.read(uint2(held[index], band)), lattices, table, quadrature, plane, pixel, middle, side, delay, field);
        }
        for (uint index = resume; index < motes.get_width(); ++index) {
            const float4 texel = motes.read(uint2(index, band));
            if (!metal::isfinite(texel.x)) {
                break;
            }
            folded = mote_near(particles, texel, lattices, pixel, middle, side, field) ? mote_folded(particles, folded, texel, lattices, table, quadrature, plane, pixel, middle, side, delay, field)
                                                                                       : folded;
        }
        sum += folded * sample.y * (1.0F - particles.Fade + particles.Fade * sample.x) / (1.0F - particles.Fade / 2.0F);
    }
    output.write(sum, position);
}
