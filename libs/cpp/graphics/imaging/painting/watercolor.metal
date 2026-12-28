#include <metal_stdlib>

#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "region_mask.h"
#include "watercolor.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float boundary_density_floor = 0.2F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Paper_sample {
    float3 density;
    float height;

    static auto of(const float4 stored) -> Paper_sample { return {stored.rgb, stored.w}; }

    auto level() const -> float { return metal::dot(density, float3(1.0F / 3.0F)); }
};

struct Suspension {
    float3 pigment;
    float water;

    static auto of(const float4 stored) -> Suspension { return {stored.rgb, stored.w}; }

    friend auto operator+(const Suspension a, const Suspension b) -> Suspension { return {a.pigment + b.pigment, a.water + b.water}; }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [DEPOSITION]

[[kernel]] void watercolor_laid(metal::texture2d<float, metal::access::write> wash [[texture(0)]],
    metal::texture2d<float, metal::access::write> settled [[texture(1)]],
    metal::texture2d<float, metal::access::write> sheet [[texture(2)]],
    metal::texture2d<float, metal::access::read> picture [[texture(3)]],
    metal::texture2d<float> paper [[texture(4)]],
    const constant Watercolor& record [[buffer(0)]]) {
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear, metal::mip_filter::linear);
    const uint2 id = grid_position();
    const float2 at = shading::sample_position(id);
    const float2 extent = float2(texture_extent(picture));
    const float scale = float(paper.get_width()) * record.paper_repeat / extent.x;
    const float2 place = 0.5F * record.paper_repeat + rotation(record.paper_angle) * (at - 0.5F * extent) * scale / float2(texture_extent(paper));
    const float4 color = unpremultiply_translucent(picture.read(id));
    const Paper_sample laid{-color.a * metal::log(metal::clamp(color.rgb, FLT_MIN, 1.0F)), paper.sample(tiled, place, metal::level(metal::log2(metal::max(scale, 1.0F)))).r};
    const bool painted = laid.level() > record.bare;
    const auto pooled = [&] {
        const float variation = record.unevenness > 0.0F ? record.unevenness * gradient_noise(at / record.wavelength, record.seed) : 0.0F;
        return color.a * record.water * metal::max(1.0F + variation, 0.0F);
    };
    const float water = painted && record.water > 0.0F ? pooled() : 0.0F;
    const float3 floating = water > 0.0F ? (1.0F - record.staining) * laid.density : float3(0.0F);
    wash.write(float4(floating, water), id);
    settled.write(float4(laid.density - floating, 1.0F), id);
    sheet.write(float4(laid.density, laid.height), id);
}

// --- [TRANSPORT]

[[kernel]] void watercolor_spread(metal::texture2d<float, metal::access::write> wash [[texture(0)]],
    metal::texture2d<float, metal::access::write> settled [[texture(1)]],
    metal::texture2d<float, metal::access::read> washes [[texture(2)]],
    metal::texture2d<float, metal::access::read> deposits [[texture(3)]],
    metal::texture2d<float, metal::access::read> sheets [[texture(4)]],
    metal::texture2d<float, metal::access::read> numbers [[texture(5), function_constant(region_numbers)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(5), function_constant(region_labels)]],
    const constant Watercolor& record [[buffer(0)]]) {
    const int2 id = int2(grid_position());
    const Region_mask regions{numbers, labels};
    const uint region = regions(id);
    const Paper_sample sheet = Paper_sample::of(sheets.read(uint2(id)));
    const float level = sheet.level();
    const Suspension held = Suspension::of(washes.read(uint2(id)));
    const int2 size = int2(texture_extent(sheets));

    struct Wash_flux {
        Suspension net;
        float boundary_fraction;
    };

    const Wash_flux exchange = fold(Steps<4U>(), Wash_flux{{float3(0.0F), 0.0F}, 0.0F}, [&](const uint side, const Wash_flux sum) {
        const int ahead = int(side & 2U) - 1;
        const int2 beside = id + ((side & 1U) != 0U ? int2(ahead, 0) : int2(0, ahead));
        const bool same_region = level > record.bare && metal::all(beside >= 0 && beside < size) && regions(beside) == region;
        const Paper_sample other = same_region ? Paper_sample::of(sheets.read(uint2(beside))) : Paper_sample{};
        const auto neighbor_flux = [&] {
            const Suspension near = Suspension::of(washes.read(uint2(beside)));
            const float density_difference_squared = metal::length_squared(other.density - sheet.density);
            const float ending = record.ending * (boundary_density_floor + 0.5F * (level + other.level()));
            const float permeability = safe_div(ending * ending, ending * ending + density_difference_squared, 1.0F);
            const float hydraulic_gradient = near.water - held.water + record.relief * (other.height - sheet.height);
            const float2 water(held.water, near.water);
            const float water_flux = metal::clamp(record.flow * permeability * hydraulic_gradient, -0.25F * water.x, 0.25F * water.y);
            const float2 advection = metal::max(float2(-water_flux, water_flux), 0.0F);
            const float2 free = 0.25F * water - advection;
            const float diffusion = metal::min(record.spreading * permeability * metal::min(water.x, water.y), metal::min(free.x, free.y));
            const float2 share = safe_div(advection + diffusion, water);
            return Wash_flux{sum.net + Suspension{share.y * near.pigment - share.x * held.pigment, water_flux}, sum.boundary_fraction + 0.25F * (1.0F - permeability)};
        };
        return other.level() > record.bare ? neighbor_flux() : Wash_flux{sum.net, sum.boundary_fraction + 0.25F};
    });
    const Suspension moved = held + exchange.net;
    const float water = metal::max(moved.water - record.drying - record.rim * exchange.boundary_fraction, 0.0F);
    const float share = water > 0.0F ? metal::saturate(record.settling * (1.0F + record.granulation * (1.0F - 2.0F * sheet.height))) : 1.0F;
    const float3 pigment = metal::max(moved.pigment, 0.0F);
    wash.write(float4((1.0F - share) * pigment, water), uint2(id));
    settled.write(deposits.read(uint2(id)) + float4(share * pigment, 0.0F), uint2(id));
}

// --- [REFLECTANCE]

[[kernel]] void watercolor_dried(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> wash [[texture(2)]],
    metal::texture2d<float, metal::access::read> settled [[texture(3)]],
    const constant Watercolor& record [[buffer(0)]]) {
    const uint2 id = grid_position();
    const float4 source = picture.read(id);
    const auto painted = [&] {
        const float3 excess = source.rgb - metal::clamp(source.rgb, 0.0F, source.a);
        const float3 density = (wash.read(id).rgb + settled.read(id).rgb) / source.a;
        const float3 paper = float3(record.paper_white);
        const float scattering = record.scattering * metal::dot(density, float3(1.0F / 3.0F));
        const float3 reflected = scattering > 0.0F ? kubelka_munk_reflectance(0.5F * density, float3(scattering), paper) : paper * metal::exp(-density);
        return float4(source.a * reflected + excess, source.a);
    };
    output.write(source.a > 0.0F ? painted() : source, id);
}
