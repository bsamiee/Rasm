#include "exposure.h"
#include "fronts.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "scene.h"
#include "shatter.h"
#include "sheets.h"
#include "solids.h"
#include "wipe.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PICTURES]

[[gnu::noinline]] static auto decoded(const float4 texel, const shading_color_pixel stored) -> float4 { return display_decoded(texel, stored); }

static auto value(const metal::texture2d<float> image, const float2 uv, const bool smooth = true) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::nearest);
    return metal::is_null_texture(image) ? float4(0.0F) : smooth ? image.sample(linear, uv) : image.sample(nearest, uv);
}

struct Picture {
    metal::texture2d<float> image;
    shading_color_pixel stored;
    float4 surround;
    float2 scale;
    bool mirrored;
    bool windowed = false;

    static auto fitted(const metal::texture2d<float> image, const shading_color_pixel stored, const effect_transition_scene& scene, const float2 extent) -> Picture {
        const float2 size = metal::is_null_texture(image) ? extent : float2(texture_extent(image));
        return {
            image,
            stored,
            scene.frame.surround,
            float2(shading_picture_fitted_scale(scene.frame.fit, packed_float2(extent), packed_float2(size))),
            scene.frame.mirrored != 0U,
            scene.frame.window[2] > 0.0F && scene.frame.window[3] > 0.0F
        };
    }

    auto placed(const float2 uv) const -> float2 { return float2(mirrored ? 1.0F - uv.x : uv.x, uv.y); }

    auto mapped(const float2 uv) const -> float2 { return metal::fma(placed(uv) - 0.5F, scale, float2(0.5F)); }

    auto absent(const float2 uv) const -> bool { return metal::is_null_texture(image) || (windowed && metal::any(metal::saturate(uv) != uv)); }

    auto sampled(const float2 at, const metal::float2x2 steps) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(8));
        const bool software = stored.encoding.transfer != shading_color_transfer_linear || stored.alpha == shading_color_alpha_straight;
        const float2 size = float2(texture_extent(image));
        const auto decode = [&](const float4 texel) { return decoded(texel, stored); };
        const auto gathered = [&] { return anisotropic(image, at * size, metal::float2x2(steps[0] * size, steps[1] * size), shading_texture_wrap_clamp, shading_texture_wrap_clamp, decode); };
        return software ? gathered() : decode(image.sample(linear, at, metal::gradient2d(steps[0], steps[1])));
    }

    [[gnu::noinline]] auto operator()(const float2 uv, const metal::float2x2 steps = metal::float2x2(0.0F)) const -> float4 {
        const float2 at = mapped(metal::saturate(uv));
        const float2 gradient = scale * float2(mirrored ? -1.0F : 1.0F, 1.0F);
        const bool inside = present(uv) && metal::all(at == metal::saturate(at));
        return absent(uv) ? float4(0.0F) : inside ? sampled(at, metal::float2x2(steps[0] * gradient, steps[1] * gradient)) : surround;
    }

    auto endpoint(const uint2 at, const Transition_location place, const shading_color_pixel output) const -> float4 {
        const auto kept = [&] {
            const float4 texel = image.read(at);
            const bool same = stored.encoding == output.encoding && stored.alpha == output.alpha;
            const bool straight = stored.alpha == shading_color_alpha_straight && output.alpha == shading_color_alpha_straight;
            return same       ? float4(texel.rgb, output.alpha == shading_color_alpha_opaque ? 1.0F : texel.a)
                   : straight ? float4(display_encoded(display_decoded(texel.rgb, stored.encoding), output.encoding), texel.a)
                              : display_encoded(display_decoded(texel, stored), output);
        };
        const bool aligned = !windowed && !metal::is_null_texture(image) && metal::all(float2(texture_extent(image)) == place.extent);
        return aligned ? kept() : display_encoded((*this)(place.uv), output);
    }
};

struct Picture_pair {
    Picture first;
    Picture second;
    graphics::shading::Motion_reader forward;
    graphics::shading::Motion_reader backward;
    metal::texture2d<float> first_depth;
    metal::texture2d<float> second_depth;
    metal::texture2d<float> guide;
    float2 extent;

    auto motion(const float2 uv, const bool incoming = false, const float moment = 0.0F) const -> float3 {
        const float way = incoming ? -1.0F : 1.0F;
        const graphics::shading::Motion_reader own = incoming ? backward : forward;
        const graphics::shading::Motion_reader other = incoming ? forward : backward;
        const float2 at = first.placed(uv) * extent;
        const auto stated = [](const graphics::shading::Motion_reader reader) { return !metal::is_null_texture(reader.picture) && reader.field.span != 0.0F; };
        const graphics::shading::Motion found = stated(own) ? own(at, way, way * moment) : stated(other) ? other(at, way, way * (moment - 1.0F)) : graphics::shading::Motion{float2(0.0F), 1.0F, 0.0F};
        return float3(found.offset / extent * float2(first.mirrored ? -1.0F : 1.0F, 1.0F), found.confidence);
    }

    auto has_depth(const bool incoming) const -> bool { return !metal::is_null_texture(incoming ? second_depth : first_depth); }

    auto depth(const float2 uv, const bool incoming) const -> float { return value(incoming ? second_depth : first_depth, first.placed(uv), false).x; }

    auto guided(const float2 uv, const bool smooth) const -> float4 { return value(guide, uv, smooth); }
};

struct Transition_textures {
    metal::texture2d<float, metal::access::write> output [[texture(0)]];
    metal::texture2d<float> first [[texture(1)]];
    metal::texture2d<float> second [[texture(2)]];
    metal::texture2d<float> forward [[texture(3)]];
    metal::texture2d<float> backward [[texture(4)]];
    metal::texture2d<float> first_depth [[texture(5)]];
    metal::texture2d<float> second_depth [[texture(6)]];
    metal::texture2d<float> guide [[texture(7)]];

    auto extent() const -> float2 { return float2(output.get_width(), output.get_height()); }

    auto location(const uint2 pixel, const effect_transition_scene& scene) const -> Transition_location {
        const float4 stated(scene.frame.window);
        const float4 window = metal::all(stated.zw > 0.0F) ? stated : float4(0.0F, 0.0F, 1.0F, 1.0F);
        const float2 seen = ((float2(pixel) + 0.5F) / extent() - window.xy) / window.zw;
        return located(scene, {.uv = float2(scene.frame.mirrored != 0U ? 1.0F - seen.x : seen.x, seen.y), .extent = extent() * window.zw});
    }

    [[gnu::always_inline]] auto pictures(const effect_transition_scene& scene, const float2 size) const -> Picture_pair {
        return {
            Picture::fitted(first, scene.frame.source, scene, size),
            Picture::fitted(second, scene.frame.destination, scene, size),
            graphics::shading::Motion_reader::over(forward, scene.motion, size),
            graphics::shading::Motion_reader::over(backward, scene.returning, size),
            first_depth,
            second_depth,
            guide,
            size
        };
    }

    template <typename Draw>
    [[gnu::always_inline]] auto composed(const uint2 pixel, const effect_transition_scene& scene, const Draw draw) const -> float4 {
        const Transition_location at = location(pixel, scene);
        const Picture_pair pair = pictures(scene, at.extent);
        const auto endpoint = [&](const bool incoming) { return (incoming ? pair.second : pair.first).endpoint(pixel, at, shading_color_pixel(scene.frame.output)); };
        return transition_between(scene.timing.progress, endpoint, [&] { return display_encoded(draw(at, pair), scene.frame.output); });
    }

    template <typename Geometry>
    auto drawn(const uint2 pixel, const effect_transition_scene& scene, const Geometry& geometry) const -> float4 {
        return composed(pixel, scene, [&](const Transition_location at, const Picture_pair& pair) { return transition_drawn(scene, geometry, at, pair); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Geometry>
static inline auto written(const Transition_textures textures, const effect_transition_scene& scene, const Geometry& geometry) -> void {
    const uint2 pixel = grid_position();
    textures.output.write(textures.drawn(pixel, scene, geometry), pixel);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_transition_flat(const Transition_textures textures, const device effect_transition_scene& scene [[buffer(0)]]) { written(textures, scene, scene); }

template <bool Film>
[[kernel]] void effect_transition_exposed(const Transition_textures textures, const metal::texture2d<float> passed [[texture(8)]], const device effect_transition_scene& scene [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const auto exposed = [&](const Transition_location at, const Picture_pair& pair) {
        const Picture sheet = Picture::fitted(passed, {}, scene, at.extent);
        const float2 place = sheet.mapped(at.uv);
        const auto laid = [&] {
            const float4 light = value(passed, place);
            const float coverage = metal::saturate(light.a);
            const float3 front = Film ? light.rgb - (1.0F - coverage) : light.rgb;
            return source_over(pair.second(at.uv, at.steps()), float4(front, coverage));
        };
        return !sheet.absent(at.uv) && metal::all(place == metal::saturate(place)) ? laid() : pair.first(at.uv, at.steps());
    };
    textures.output.write(textures.composed(pixel, scene, exposed), pixel);
}

[[kernel]] void effect_transition_arrival(const Transition_textures textures, const device effect_transition_scene& scene [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const Transition_location at = textures.location(pixel, scene);
    const Picture_pair pictures = textures.pictures(scene, at.extent);
    const Fronts fronts = fronts_at(scene, at, pictures);
    const float2 share = scene.front_count > 0U ? float2(fronts.start, fronts.hold) / metal::max(fronts.whole, 1.0F) : float2(0.0F, scene.timing.stagger);
    const float piece = Wipe_field<Picture_pair>::of(scene.wipe, scene.frame.seed, at, pictures, scene.timing.seconds * share.y).named(at);
    textures.output.write(float4(share.x + share.y * metal::dot(fronts.arrivals, float4(1.0F / 4.0F)), fronts.slope * share.y / at.step().y, piece), pixel);
}

template <typename Geometry>
[[kernel]] void effect_transition_sheet(const Transition_textures textures, const device effect_transition_scene& scene [[buffer(0)]], const device Geometry& geometry [[buffer(1)]]) {
    written(textures, scene, geometry);
}

[[kernel, required_threads_per_threadgroup(effect_transition_limit_lanes, 1U, 1U)]] void effect_shatter_picture(const Transition_textures textures,
    const device effect_transition_shard* const shards [[buffer(0)]],
    const device effect_transition_shard_pose* const poses [[buffer(1)]],
    const device uint* const tiles [[buffer(2)]],
    const device effect_transition_scene& scene [[buffer(3)]],
    const device effect_transition_shatter& settings [[buffer(4)]],
    constant effect_transition_shard_grid& grid [[buffer(5)]],
    threadgroup effect_transition_shard_layer* const layers [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint2 pixel = grid_group(group, uint2(effect_transition_limit_lanes, 1U));
    const float4 color = textures.drawn(pixel, scene, Shard_pane{scene, settings, grid, shards, poses, tiles, layers, lane});
    metal::simd_is_first() ? textures.output.write(color, pixel) : void();
}

INSTANTIATE("effect_transition_film", kernel, effect_transition_exposed, true);
INSTANTIATE("effect_transition_tape", kernel, effect_transition_exposed, false);
INSTANTIATE("effect_transition_prisms", kernel, effect_transition_sheet, effect_transition_prisms);
INSTANTIATE("effect_transition_panels", kernel, effect_transition_sheet, effect_transition_panels);
INSTANTIATE("effect_transition_page", kernel, effect_transition_sheet, effect_transition_page);
INSTANTIATE("effect_transition_curtain", kernel, effect_transition_sheet, effect_transition_curtain);
INSTANTIATE("effect_transition_melt", kernel, effect_transition_sheet, effect_transition_melt);
INSTANTIATE("effect_transition_genie", kernel, effect_transition_sheet, effect_transition_genie);
INSTANTIATE("effect_transition_container", kernel, effect_transition_sheet, effect_transition_container);
