#include <metal_stdlib>

#include "blur.hpp"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr metal::sampler shares_linear(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
constexpr metal::sampler opening_linear(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_zero);

}

// --- [TYPES] ---------------------------------------------------------------------------

struct Path_stages {
    metal::array<metal::texture2d<float>, 3U> pictures;
    float2 extent;
    imaging_blur_edge edge;

    auto operator()(const float2 at, const uint stage) const -> float4 { return blurs::read_wrapped(pictures[stage], at / extent, 0.0F, edge); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto blur_site(const uint2 position, const uint2 size, const imaging_blur_pass pass) -> blurs::Site {
    const float2 pixel = float2(pass.extent) / float2(size);
    return {float4(float2(0.0F), float2(pass.extent)), shading::sample_position(position) * pixel, metal::max(pixel.x, pixel.y), pass.reads};
}

static inline auto blur_share(const metal::texture2d<float> shares, const blurs::Site site) -> float {
    const auto read = [&] {
        const float share = shares.sample(shares_linear, site.position / site.bounds.zw).r;
        return metal::isfinite(share) ? metal::saturate(share) : 0.0F;
    };
    return metal::is_null_texture(shares) ? 1.0F : read();
}

static inline auto blur_ended(const imaging_blur_pass pass, const float4 mean, const metal::texture2d<float> layer, const uint2 position) -> float4 {
    const float4 restored = blurs::left(mean, pass.steadiness, pass.highlights);
    return metal::is_null_texture(layer) ? restored : blurs::kept(restored, layer.read(position).a);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_blur_source(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    constant imaging_blur_pass& pass [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(blurs::entered(picture.read(position), pass.steadiness, pass.highlights), position);
}

[[kernel]] void imaging_blur_softened(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> picture [[texture(1)]],
    const metal::texture2d<float> shares [[texture(2)]],
    const metal::texture2d<float> layer [[texture(3)]],
    constant imaging_blur_pass& pass [[buffer(0)]],
    constant packed_float3& spread [[buffer(1)]]) {
    const uint2 position = grid_position();
    const imaging_blur_pass held = pass;
    const blurs::Site site = blur_site(position, texture_extent(output), held);
    const float share = blur_share(shares, site);
    const blurs::Overlapping_levels levels{picture, site.bounds.zw, held.edge};
    output.write(blur_ended(held, blurs::softened(levels, site.position, share * share * float3(spread), site.reads, held.edge), layer, position), position);
}

[[kernel]] void imaging_blur_opened(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> picture [[texture(1)]],
    const metal::texture2d<float> shares [[texture(2)]],
    const metal::texture2d<float> layer [[texture(3)]],
    const metal::texture2d<float> opening [[texture(4)]],
    constant imaging_blur_pass& pass [[buffer(0)]],
    constant imaging_blur& blur [[buffer(1)]]) {
    const uint2 position = grid_position();
    const imaging_blur_pass held = pass;
    const imaging_blur record = blur;
    const blurs::Site site = blur_site(position, texture_extent(output), held);
    const blurs::Overlapping_levels levels{picture, site.bounds.zw, held.edge};
    const auto shape = [&](const float2 uv, const float footprint) {
        const float texels = footprint * float(metal::max(opening.get_width(), opening.get_height()));
        return opening.sample(opening_linear, uv, metal::level(metal::log2(metal::max(texels, 1.0F)))).a;
    };
    output.write(blur_ended(held, blurs::opened(record, site, levels, shape, blur_share(shares, site)), layer, position), position);
}

[[kernel]] void imaging_blur_along(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::array<metal::texture2d<float>, 3U> pictures [[texture(1)]],
    const metal::texture2d<float> shares [[texture(4)]],
    const metal::texture2d<float> layer [[texture(5)]],
    const metal::texture2d<float> motion [[texture(6)]],
    constant imaging_blur_pass& pass [[buffer(0)]],
    constant imaging_path_blur& blur [[buffer(1)]],
    constant imaging_blur_walk& walk [[buffer(2)]],
    constant motion_field& field [[buffer(3)]]) {
    const uint2 position = grid_position();
    const imaging_blur_pass held = pass;
    const imaging_path_blur record = blur;
    const blurs::Site site = blur_site(position, texture_extent(output), held);
    const auto reader = shading::Motion_reader::over(motion, field, site.bounds.zw);
    const auto flow = blurs::flow_of(record, site, [&](const float2 at, const float seconds) { return reader(at, seconds).offset; });
    const float4 mean = blurs::along(record, site, Path_stages{pictures, site.bounds.zw, held.edge}, flow, walk, blur_share(shares, site), gamut_of({held.primaries, shading_color_transfer_linear}));
    output.write(blur_ended(held, mean, layer, position), position);
}
