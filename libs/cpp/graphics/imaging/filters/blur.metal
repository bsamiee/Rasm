#include <metal_stdlib>

#include "blur.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr metal::sampler clamped_levels(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
constexpr metal::sampler bounded_levels(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_zero);

}

// --- [TYPES] ---------------------------------------------------------------------------

struct Blur_levels {
    metal::texture2d<float> picture;
    float2 extent;

    auto texel() const -> float2 { return extent / float2(texture_extent(picture)); }

    auto top() const -> float { return float(picture.get_num_mip_levels() - 1U); }

    auto size(const float level) const -> float2 { return float2(texture_extent(picture, metal::min(uint(level), picture.get_num_mip_levels() - 1U))); }

    auto operator()(const float2 at, const float level) const -> float4 { return picture.sample(clamped_levels, at / extent, metal::level(level)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto blur_site(const uint2 position, const uint2 extent, const Imaging_blur_frame frame) -> blurs::Site {
    return {float4(float2(0.0F), float2(extent) * frame.pixel), shading::sample_position(position) * frame.pixel, frame.pixel, frame.reads};
}

static inline auto blur_share(const metal::texture2d<float> shares, const blurs::Site site) -> float {
    return metal::is_null_texture(shares) ? 1.0F : shares.sample(clamped_levels, site.position / site.bounds.zw).r;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_blur(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> picture [[texture(1)]],
    const metal::texture2d<float> shares [[texture(2)]],
    const metal::texture2d<float> opening [[texture(3)]],
    constant Imaging_blur_frame& frame [[buffer(0)]],
    constant Imaging_blur& settings [[buffer(1)]]) {
    const uint2 position = grid_position();
    const blurs::Site site = blur_site(position, texture_extent(output), frame);
    const Blur_levels levels{picture, site.bounds.zw};
    const Imaging_blur whole = settings;
    const Imaging_blur record = whole.reached(blur_share(shares, site));
    const auto shape = [&](const float2 uv) {
        const float texels = float(metal::max(opening.get_width(), opening.get_height()));
        return opening.sample(bounded_levels, uv, metal::level(metal::log2(metal::max(texels / metal::sqrt(float(frame.reads)), 1.0F)))).a;
    };
    output.write(imaging_blur_round(whole) ? blurs::leveled(record, site, levels) : blurs::spread(record, site, levels, shape), position);
}

[[kernel]] void imaging_path_blur(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> picture [[texture(1)]],
    const metal::texture2d<float> shares [[texture(2)]],
    const metal::texture2d<float> motion [[texture(3)]],
    constant Imaging_blur_frame& frame [[buffer(0)]],
    constant Imaging_path_blur& settings [[buffer(1)]],
    constant motion_field* field [[buffer(2)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(output);
    const blurs::Site site = blur_site(position, extent, frame);
    const Imaging_path_blur whole = settings;
    const auto moved = [&](const float2 at, const float seconds) {
        const auto read = [&] { return shading::Motion_reader::over(motion, *field, float2(extent))(at / frame.pixel, seconds).offset * frame.pixel; };
        return metal::is_null_texture(motion) ? float2(0.0F) : read();
    };
    output.write(blurs::path(whole.reached(blur_share(shares, site)), site, Blur_levels{picture, site.bounds.zw}, moved), position);
}
