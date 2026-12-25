#include <metal_stdlib>

#include "graphics/imaging/painting/region_mask.h"
#include "graphics/imaging/painting/watercolor.h"
#include "graphics/shading/color.h"
#include "graphics/shading/gradient_noise.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float densest_light = 0.02F;
constexpr constant float least_density = 0.2F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Sheet {
    float3 density;
    float height;

    static auto of(const float4 stored) -> Sheet { return {stored.rgb, stored.w}; }

    auto level() const -> float { return metal::dot(density, float3(1.0F / 3.0F)); }
};

struct Wash {
    float3 pigment;
    float water;

    static auto of(const float4 stored) -> Wash { return {stored.rgb, stored.w}; }

    auto strength() const -> float3 { return safe_div(pigment, float3(water)); }

    friend auto operator+(const Wash a, const Wash b) -> Wash { return {a.pigment + b.pigment, a.water + b.water}; }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void watercolor_laid(metal::texture2d<float, metal::access::write> wash [[texture(0)]],
    metal::texture2d<float, metal::access::write> settled [[texture(1)]],
    metal::texture2d<float, metal::access::write> sheet [[texture(2)]],
    metal::texture2d<float, metal::access::read> picture [[texture(3)]],
    metal::texture2d<float> paper [[texture(4)]],
    const constant Watercolor& record [[buffer(0)]]) {
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const uint2 id = grid_position();
    const float2 at = shading::sample_position(id);
    const float2 extent = float2(texture_extent(picture));
    const float2 place = rotation(record.paper_angle) * (at - 0.5F * extent) / extent + 0.5F;
    const Sheet laid{-metal::log(metal::clamp(unpremultiply(picture.read(id)).rgb, densest_light, 1.0F)), paper.sample(tiled, place * record.paper_repeat).r};
    const bool painted = laid.level() > record.bare;
    const float pooled = metal::max(1.0F + record.unevenness * gradient_noise(at / record.wavelength, record.seed), 0.0F);
    const float3 floating = painted ? (1.0F - record.staining) * laid.density : float3(0.0F);
    wash.write(float4(floating, painted ? record.water * pooled : 0.0F), id);
    settled.write(float4(laid.density - floating, 1.0F), id);
    sheet.write(float4(laid.density, laid.height), id);
}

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
    const uint owner = regions(id);
    const Sheet sheet = Sheet::of(sheets.read(uint2(id)));
    const Wash held = Wash::of(washes.read(uint2(id)));
    const float most = 0.25F - record.spreading;

    struct Exchange {
        Wash gained;
        float closed;
    };

    const Exchange exchange = fold(Steps<4U>(), Exchange{{float3(0.0F), 0.0F}, 0.0F}, [&](const uint side, const Exchange sum) {
        const int ahead = int(side & 2U) - 1;
        const int2 beside = id + ((side & 1U) != 0U ? int2(ahead, 0) : int2(0, ahead));
        const Sheet other = Sheet::of(clamped(sheets, beside));
        const Wash near = Wash::of(clamped(washes, beside));
        const float differing = metal::length_squared(other.density - sheet.density);
        const float ending = record.ending * (least_density + 0.5F * (sheet.level() + other.level()));
        const bool joined = metal::min(sheet.level(), other.level()) > record.bare && regions(beside) == owner;
        const float open = joined ? 1.0F / (1.0F + differing / (ending * ending)) : 0.0F;
        const float fall = near.water - held.water + record.relief * (other.height - sheet.height);
        const float inward = metal::clamp(record.flow * open * fall, -most * held.water, most * near.water);
        const float3 carried = inward * (inward > 0.0F ? near : held).strength();
        const float3 evened = record.spreading * open * metal::min(held.water, near.water) * (near.strength() - held.strength());
        return Exchange{sum.gained + Wash{carried + evened, inward}, sum.closed + 0.25F * (1.0F - open)};
    });
    const Wash moved = held + exchange.gained;
    const float water = metal::max(moved.water - record.drying - record.rim * exchange.closed, 0.0F);
    const float share = water > 0.0F ? metal::saturate(record.settling * (1.0F + record.granulation * (1.0F - 2.0F * sheet.height))) : 1.0F;
    const float3 pigment = metal::max(moved.pigment, 0.0F);
    wash.write(float4((1.0F - share) * pigment, water), uint2(id));
    settled.write(deposits.read(uint2(id)) + float4(share * pigment, 0.0F), uint2(id));
}

[[kernel]] void watercolor_dried(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> wash [[texture(2)]],
    metal::texture2d<float, metal::access::read> settled [[texture(3)]]) {
    const uint2 id = grid_position();
    const float4 color = unpremultiply(picture.read(id));
    const float3 light = metal::exp(-(wash.read(id).rgb + settled.read(id).rgb)) + metal::max(color.rgb - 1.0F, 0.0F);
    output.write(float4(light * color.a, color.a), id);
}
