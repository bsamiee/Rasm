#include <Grading.h>
#include <Hash.h>
#include <Iris.h>
#include <Noise.h>
#include <ShaderTypes.h>

#include "Particles.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant uint held_candidates = 32u;

}

// --- [MODELS] --------------------------------------------------------------------------

struct Mote {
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
    uint Layer;
    uint First;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOTES]

inline auto mote_at(constant ParticleTerms& particles, const float cell, const float3 site, const uint layers, const float side, const uint field) -> Mote {
    const float4 point = float4(site, 0.0f);
    const float4 position = white(4, point, branch(field, 0u));
    const float4 draw = white(4, point, branch(field, 1u));
    const float depth = (site.z + 0.5f) / float(layers) + (position.w - 0.5f) * particles.DepthVariation / float(layers);
    const float scale = metal::pow(particles.Depth, -depth);
    const float2 drawn = cell_draw(particles.Cells, draw);
    const float core = side * particles.Cells.Spacing * scale * drawn.x;
    return Mote{position.x, draw, (site.xy + position.yz) * cell, depth, scale, core, core + side * particles.Defocus * metal::abs(scale - particles.Focal), drawn.y};
}

inline auto mote_reach(constant ParticleTerms& particles, const float optical) -> float2 {
    const float grown = optical * (particles.Iris.Circumradius + particles.Cells.Softness / 2.0f);
    return float2(grown / particles.Iris.Squeeze, grown);
}

inline auto mote_carried(constant ParticleTerms& particles, const Mote mote, const float tau) -> float2 { return mote.Rest + float2(particles.Velocity) * mote.Scale * tau; }

inline auto mote_swept(constant ParticleTerms& particles, const Mote mote, const float2 middle, const float side) -> float4 {
    const float2 early = middle + mote_carried(particles, mote, particles.Time - particles.Shutter) * side;
    const float2 late = middle + mote_carried(particles, mote, particles.Time) * side;
    const float2 slack = mote_reach(particles, mote.Optical) + particles.Turbulence * mote.Scale * side;
    return float4(metal::min(early, late) - slack, metal::max(early, late) + slack);
}

inline auto mote_moved(constant ParticleTerms& particles, const Mote mote, const float tau, const float2 middle, const float side, const uint field) -> float2 {
    const float2 at = mote_carried(particles, mote, tau);
    const float4 sample = float4(at / (mote.Scale * particles.Eddy), particles.Evolution * tau, 0.0f);
    const float2 wind =
        particles.Turbulence == 0.0f
            ? float2(0.0f)
            : metal::clamp(2.0f * float2(noise_sample(particles.Wind, sample, branch(field, 2u)).Value, noise_sample(particles.Wind, sample, branch(field, 3u)).Value) - 1.0f, -1.0f, 1.0f);
    return middle + (at + particles.Turbulence * mote.Scale * wind) * side;
}

inline auto layer_placed(const metal::texture2d<float, metal::access::read> lattice, const uint index) -> Placed {
    uint first = 0u;
    uint layer = 0u;
    for (; layer < lattice.get_width() / 2u; ++layer) {
        const float4 cells = lattice.read(uint2(2u * layer, 0u));
        const uint count = uint(cells.z * cells.w);
        if (index < first + count) {
            break;
        }
        first += count;
    }
    return Placed{layer, first};
}

// --- [COVERAGE]

inline auto mote_covered(constant ParticleTerms& particles, const float radius, const float4 box, const TableTexture quadrature) -> float3 {
    const float3 radii = iris_radii(radius, particles.Fringe);
    const float ramp = particles.Cells.Softness * radius;
    const float red = iris_mass(particles.Iris, radii.x, ramp, box, quadrature);
    const float green = radii.y == radii.x ? red : iris_mass(particles.Iris, radii.y, ramp, box, quadrature);
    const float blue = radii.z == radii.x ? red : radii.z == radii.y ? green : iris_mass(particles.Iris, radii.z, ramp, box, quadrature);
    return float3(red, green, blue);
}

inline auto mote_plane(constant ParticleTerms& particles, const TableTexture quadrature) -> float3 {
    const float3 radii = iris_radii(1.0f, particles.Fringe);
    const float3 halves = radii * particles.Iris.Circumradius + particles.Cells.Softness;
    const float ramp = particles.Cells.Softness;
    return float3(iris_mass(particles.Iris, radii.x, ramp, float4(-halves.x / particles.Iris.Squeeze, -halves.x, halves.x / particles.Iris.Squeeze, halves.x), quadrature),
                  iris_mass(particles.Iris, radii.y, ramp, float4(-halves.y / particles.Iris.Squeeze, -halves.y, halves.y / particles.Iris.Squeeze, halves.y), quadrature),
                  iris_mass(particles.Iris, radii.z, ramp, float4(-halves.z / particles.Iris.Squeeze, -halves.z, halves.z / particles.Iris.Squeeze, halves.z), quadrature));
}

inline auto mote_folded(constant ParticleTerms& particles,
                        const float4 folded,
                        const float4 texel,
                        const metal::texture2d<float, metal::access::read> lattice,
                        const metal::texture2d<float, metal::access::read> table,
                        const TableTexture quadrature,
                        const float3 plane,
                        const float4 pixel,
                        const float2 middle,
                        const float side,
                        const float tau,
                        const uint field) -> float4 {
    const uint layers = lattice.get_width() / 2u;
    const Mote mote = mote_at(particles, lattice.read(uint2(2u * uint(texel.w), 0u)).x, texel.yzw, layers, side, field);
    const float2 point = mote_moved(particles, mote, tau, middle, side, field);
    const float2 reach = mote_reach(particles, mote.Optical);
    if (point.x + reach.x <= pixel.x || point.x - reach.x >= pixel.z || point.y + reach.y <= pixel.y || point.y - reach.y >= pixel.w) {
        return folded;
    }
    const uint count = table.get_width() / 3u;
    const float4 spectrum = ramp_sample(table, 0u, count, 0.0f, mote.Draw.x);
    const float4 coat = particles.Covering != 0u ? ramp_sample(table, count, count, 0.0f, mote.Draw.x) : float4(0.0f);
    const float3 tint = metal::mix(float3(1.0f), ramp_sample(table, 2u * count, count, 0.0f, mote.Draw.x).rgb, particles.Incandescence);
    const float3 area = mote.Optical * mote.Optical * plane;
    const float energy = particles.Radiance * spectrum.a * mote.Gain * M_PI_F * mote.Core * mote.Core;
    const float3 light = metal::select(float3(0.0f), spectrum.rgb * tint * energy / area, area != 0.0f);
    const float3 covered = mote_covered(particles, mote.Optical, pixel - float4(point, point), quadrature);
    const float twinkle = particles.Twinkle == 0.0f ? 1.0f : 1.0f - particles.Twinkle * noise_sample(particles.Glint, float4(texel.yzw, particles.TwinkleRate * tau), branch(field, 4u)).Value;
    const float opacity = (covered.x + covered.y + covered.z) / 3.0f * mote.Gain * coat.a;
    return (1.0f - opacity) * folded + opacity * float4(coat.rgb, 1.0f) + float4(covered * light * twinkle, 0.0f);
}

inline auto mote_near(
    constant ParticleTerms& particles, const float4 texel, const metal::texture2d<float, metal::access::read> lattice, const float4 pixel, const float2 middle, const float side, const uint field)
    -> bool {
    const Mote mote = mote_at(particles, lattice.read(uint2(2u * uint(texel.w), 0u)).x, texel.yzw, lattice.get_width() / 2u, side, field);
    const float4 swept = mote_swept(particles, mote, middle, side);
    return swept.x < pixel.z && swept.z > pixel.x && swept.y < pixel.w && swept.w > pixel.y;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void mote_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> lattice [[texture(1)]],
                           constant MoteField& terms [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    const float2 middle = float2(terms.Width, terms.Height) / 2.0f;
    const float side = float(metal::min(terms.Width, terms.Height));
    const uint layers = lattice.get_width() / 2u;
    const Placed placed = layer_placed(lattice, position.x);
    const uint layer = metal::min(placed.Layer, layers - 1u);
    const float4 cells = lattice.read(uint2(2u * layer, 0u));
    const float rise = lattice.read(uint2(2u * layer + 1u, 0u)).x;
    const float top = metal::floor(((float(position.y * terms.Particles.Band) - middle.y) / side - rise) / cells.x) - 1.0f;
    const uint local = position.x - placed.First;
    const float3 site = float3(cells.y + float(local % uint(cells.z)), top + float(local / uint(cells.z)), float(layer));
    const Mote mote = mote_at(terms.Particles, cells.x, site, layers, side, seeded(terms.Particles.Seed));
    const float4 swept = mote_swept(terms.Particles, mote, middle, side);
    const bool shown = placed.Layer < layers && mote.Presence < terms.Particles.Cells.Density && metal::ceil(swept.w) >= float(position.y * terms.Particles.Band)
                       && metal::floor(swept.y) < float((position.y + 1u) * terms.Particles.Band);
    output.write(float4(shown ? mote.Depth : -INFINITY, site), position);
}

[[kernel]] void particle_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                               metal::texture2d<float, metal::access::read> motes [[texture(1)]],
                               metal::texture2d<float, metal::access::read> lattice [[texture(2)]],
                               metal::texture2d<float, metal::access::read> table [[texture(3)]],
                               metal::texture2d<float, metal::access::read> rule [[texture(4)]],
                               metal::texture2d<float, metal::access::read> quadrature [[texture(5)]],
                               constant ParticleLayer& terms [[buffer(0)]],
                               const uint2 position [[thread_position_in_grid]]) {
    constant ParticleTerms& particles = terms.Particles;
    const float2 middle = float2(output.get_width(), output.get_height()) / 2.0f;
    const float side = float(metal::min(output.get_width(), output.get_height()));
    const float4 pixel = float4(float2(position), float2(position) + 1.0f);
    const uint band = position.y / particles.Band;
    const uint field = seeded(particles.Seed);
    uint held[held_candidates];
    uint count = 0u;
    uint resume = motes.get_width();
    for (uint index = 0u; index < motes.get_width(); ++index) {
        const float4 texel = motes.read(uint2(index, band));
        if (!metal::isfinite(texel.x)) {
            break;
        }
        if (mote_near(particles, texel, lattice, pixel, middle, side, field)) {
            if (count == held_candidates) {
                resume = index;
                break;
            }
            held[count++] = index;
        }
    }
    const float3 plane = count > 0u ? mote_plane(particles, quadrature) : float3(0.0f);
    float4 sum = float4(0.0f);
    for (uint node = 0u; count > 0u && node < rule.get_width(); ++node) {
        const float4 sample = rule.read(uint2(node, 0u));
        const float tau = particles.Time - particles.Shutter * (1.0f - sample.x);
        float4 folded = float4(0.0f);
        for (uint index = 0u; index < count; ++index) {
            folded = mote_folded(particles, folded, motes.read(uint2(held[index], band)), lattice, table, quadrature, plane, pixel, middle, side, tau, field);
        }
        for (uint index = resume; index < motes.get_width(); ++index) {
            const float4 texel = motes.read(uint2(index, band));
            if (!metal::isfinite(texel.x)) {
                break;
            }
            folded =
                mote_near(particles, texel, lattice, pixel, middle, side, field) ? mote_folded(particles, folded, texel, lattice, table, quadrature, plane, pixel, middle, side, tau, field) : folded;
        }
        sum += folded * sample.y * (1.0f - particles.Fade + particles.Fade * sample.x) / (1.0f - particles.Fade / 2.0f);
    }
    output.write(sum, position);
}
