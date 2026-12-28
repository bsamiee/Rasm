#include "exposure.h"
#include "flat.h"
#include "fronts.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "prisms.h"
#include "scene.h"
#include "shatter.h"
#include "sheets.h"
#include "wipe.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool filtering [[function_constant(0)]];

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PICTURES]

[[gnu::noinline]] static auto decoded(const float4 texel, const metal_pixel_encoding stored) -> float4 { return display_decoded(texel, stored); }

struct Picture {
    metal::texture2d<float> image;
    metal_pixel_encoding stored;
    float4 surround;
    float2 scale;
    bool manual;
    bool mirrored;
    bool windowed = false;

    static auto fitted(const metal::texture2d<float> image, const metal_pixel_encoding stored, const effect_transition_scene& scene, const float2 extent, const bool manual) -> Picture {
        const float2 size = metal::is_null_texture(image) ? extent : float2(texture_extent(image));
        return {image, stored, scene.frame.surround, fitted_scale(scene.frame.fit, extent, size), manual, scene.frame.mirrored != 0U, scene.frame.window[2] > 0.0F};
    }

    auto placed(const float2 uv) const -> float2 { return float2(mirrored ? 1.0F - uv.x : uv.x, uv.y); }

    auto sampled(const float2 at, const metal::float2x2 steps) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(8));
        const bool software = manual || stored.encoding.transfer != shading_color_transfer_linear || stored.alpha == metal_pixel_alpha_straight;
        const float2 size = float2(texture_extent(image));
        const auto decode = [&](const float4 texel) { return decoded(texel, stored); };
        const auto gathered = [&] { return anisotropic(image, at * size, metal::float2x2(steps[0] * size, steps[1] * size), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, decode); };
        return software ? gathered() : decode(image.sample(linear, at, metal::gradient2d(steps[0], steps[1])));
    }

    [[gnu::noinline]] auto operator()(const float2 uv, const metal::float2x2 steps = metal::float2x2(0.0F)) const -> float4 {
        const float2 held = metal::saturate(uv);
        const float2 at = metal::fma(placed(held) - 0.5F, scale, float2(0.5F));
        const bool absent = metal::is_null_texture(image) || (windowed && metal::any(held != uv));
        const bool inside = !absent && present(uv) && metal::all(at == metal::saturate(at));
        return inside ? sampled(at, metal::float2x2(steps[0] * scale, steps[1] * scale)) : absent ? float4(0.0F) : surround;
    }

    auto value(const float2 uv, const bool smooth = true) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::nearest);
        const float2 at = placed(uv);
        const auto filled = [&] { return manual ? bilinear(image, at * float2(texture_extent(image))) : image.sample(linear, at); };
        return metal::is_null_texture(image) ? float4(0.0F) : smooth ? filled() : image.sample(nearest, at);
    }

    auto endpoint(const uint2 at, const Transition_location place, const metal_pixel_encoding output) const -> float4 {
        const auto kept = [&] {
            const float4 texel = image.read(at);
            const bool same = stored.encoding == output.encoding && stored.alpha == output.alpha;
            const bool straight = stored.alpha == metal_pixel_alpha_straight && output.alpha == metal_pixel_alpha_straight;
            return same       ? float4(texel.rgb, output.alpha == metal_pixel_alpha_opaque ? 1.0F : texel.a)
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
    shading::Motion_reader forward;
    shading::Motion_reader backward;
    Picture first_depth;
    Picture second_depth;
    Picture guide;
    float2 extent;

    auto motion(const float2 uv, const bool incoming = false, const float moment = 0.0F) const -> float3 {
        const float way = incoming ? -1.0F : 1.0F;
        const shading::Motion_reader own = incoming ? backward : forward;
        const shading::Motion_reader other = incoming ? forward : backward;
        const float2 at = first.placed(uv) * extent;
        const auto stated = [](const shading::Motion_reader reader) { return !metal::is_null_texture(reader.picture) && reader.field.span != 0.0F; };
        const shading::Motion found = stated(own) ? own(at, way, way * moment) : stated(other) ? other(at, way, way * (moment - 1.0F)) : shading::Motion{float2(0.0F), 1.0F, 0.0F};
        return float3(found.offset / extent * float2(first.mirrored ? -1.0F : 1.0F, 1.0F), found.confidence);
    }

    auto depth(const float2 uv, const bool incoming) const -> float { return (incoming ? second_depth : first_depth).value(uv, false).x; }

    auto guided(const float2 light, const float2 uv) const -> float {
        const auto lit = [&] { return (srgb_encoded(float3(luminance(first(uv)))).x - light.x) / (light.y - light.x); };
        return metal::saturate(light.x != light.y ? lit() : guide.value(guide.placed(uv)).r);
    }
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
        const float4 window = stated.z > 0.0F ? stated : float4(0.0F, 0.0F, 1.0F, 1.0F);
        const float2 seen = ((float2(pixel) + 0.5F) / extent() - window.xy) / window.zw;
        return located(scene, {.uv = float2(scene.frame.mirrored != 0U ? 1.0F - seen.x : seen.x, seen.y), .extent = extent() * window.zw});
    }

    [[gnu::always_inline]] auto pictures(const effect_transition_scene& scene, const bool manual, const float2 size) const -> Picture_pair {
        const auto picture = [&](const metal::texture2d<float> image, const metal_pixel_encoding stored = {}) { return Picture::fitted(image, stored, scene, size, manual); };
        return {
            picture(first, scene.frame.source),
            picture(second, scene.frame.destination),
            shading::Motion_reader::over(forward, scene.motion, size),
            shading::Motion_reader::over(backward, scene.returning, size),
            picture(first_depth),
            picture(second_depth),
            picture(guide),
            size
        };
    }

    [[gnu::always_inline]] auto pictures(const effect_transition_scene& scene, const bool manual) const -> Picture_pair { return pictures(scene, manual, location(uint2(0U), scene).extent); }

    template <typename Geometry, typename Pictures>
    [[gnu::always_inline]] auto sampled(const uint2 pixel, const effect_transition_scene& scene, const Geometry& geometry, const Pictures pictures) const -> float4 {
        const Transition_location at = location(pixel, scene);
        const auto endpoint = [&](const bool incoming) { return (incoming ? pictures.second : pictures.first).endpoint(pixel, at, metal_pixel_encoding(scene.frame.output)); };
        return transition_between(scene.timing.progress, endpoint, [&] { return display_encoded(transition_drawn(scene, geometry, at, pictures), scene.frame.output); });
    }
};

// --- [CARDS]

struct Prism_exposure {
    enum Sampling : uint { least_taps = effect_transition_prisms::least_taps, visits = effect_transition_prisms::visits, slabs = effect_transition_prisms::slabs };

    const effect_transition_scene& scene;
    const effect_transition_prisms& settings;
    metal::texture2d<float> delays;
    Worker worker;

    [[gnu::always_inline]] auto gathered(const Exposures<Prism_exposure> shots, const Picture_pair pictures) const -> metal::float2x4 {
        constexpr uint lanes = effect_transition_limit_lanes;
        constexpr uint full = (Exposures<Prism_exposure>::most_samples + lanes - 1U) / lanes;
        constexpr uint rounds = full > uint(Exposures<Prism_exposure>::most_channels) ? full : uint(Exposures<Prism_exposure>::most_channels);
        const Prism_form form = Prism_form::of(scene, settings, shots.at);
        const auto delay = [&](const float2 cell, const float2) { return delays.read(form.indices(uint2(cell))).x; };
        const auto exposed_sample = [&](const uint index, const metal::float2x4 prior)
                                        __attribute__((always_inline)) { return prior + shots.weighed(index, prisms_drawn(scene, settings, form, shots(index), pictures, delay)); };
        const metal::float2x4 sum = fold_share<rounds>(shots.count(), worker, metal::float2x4(0.0F), exposed_sample);
        const auto reduced = [&](const float4 value) {
            const auto paired = [](const uint shift, const float4 held) { return held + metal::simd_shuffle_xor(held, ushort(1U << shift)); };
            return worker.lanes == lanes ? metal::simd_sum(value) : fold(Steps<metal::numeric_limits<uint>::digits>(sequence_depth(worker.lanes)), value, paired);
        };
        return metal::float2x4(reduced(sum[0]), reduced(sum[1]));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto exposed(const effect_transition_scene&, const Prism_exposure& prisms, const Exposures<Prism_exposure> shots, const Picture_pair pictures) -> metal::float2x4 {
    return prisms.gathered(shots, pictures);
}

static inline auto software() -> bool { return is_function_constant_defined(filtering) && filtering; }

template <typename Geometry>
static inline auto written(const Transition_textures textures, const effect_transition_scene& scene, const Geometry& geometry) -> void {
    const uint2 pixel = grid_position();
    textures.output.write(textures.sampled(pixel, scene, geometry, textures.pictures(scene, software())), pixel);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_transition_flat(const Transition_textures textures, const device effect_transition_scene& scene [[buffer(0)]]) { written(textures, scene, scene); }

[[kernel]] void effect_transition_arrival(const Transition_textures textures, const device effect_transition_scene& scene [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const Transition_location at = textures.location(pixel, scene);
    const Picture_pair pictures = textures.pictures(scene, software());
    const Fronts fronts = fronts_at(scene, at, pictures);
    const float2 share = scene.front_count > 0U ? float2(fronts.start, fronts.hold) / metal::max(fronts.whole, 1.0F) : float2(0.0F, scene.timing.stagger);
    const float piece = Wipe_field<Picture_pair>::of(scene.wipe, scene.frame.seed, at, pictures).named(at);
    textures.output.write(float4(share.x + share.y * metal::dot(fronts.arrivals, float4(1.0F / 4.0F)), fronts.slope * share.y / at.step().y, piece), pixel);
}

template <typename Geometry>
[[kernel]] void effect_transition_sheet(const Transition_textures textures, const device effect_transition_scene& scene [[buffer(0)]], const device Geometry& geometry [[buffer(1)]]) {
    written(textures, scene, geometry);
}

[[kernel]] void effect_prism_delays(const Transition_textures textures, const device effect_transition_scene& scene [[buffer(0)]], const device effect_transition_prisms& settings [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const Transition_location at = located(scene, {float2(0.5F), settings.extent});
    const Picture_pair pictures = textures.pictures(scene, software(), at.extent);
    textures.output.write(float4(prism_delay(scene, settings, at, pixel, pictures)), pixel);
}

[[kernel, required_threads_per_threadgroup(effect_transition_limit_lanes, 1U, 1U)]] void effect_prism_picture(const Transition_textures textures,
    const device effect_transition_scene& scene [[buffer(0)]],
    const device effect_transition_prisms& settings [[buffer(1)]],
    const metal::texture2d<float> delays [[texture(8)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint width = 1U << sequence_depth(metal::min(metal::max(scene.frame.taps, uint(effect_transition_prisms::least_taps)), uint(effect_transition_limit_lanes)));
    const uint2 first = grid_group(group, uint2(effect_transition_limit_lanes, 1U)) * uint2(uint(effect_transition_limit_lanes) / width, 1U);
    const uint2 pixel = first + uint2(lane / width, 0U);
    const auto draw = [&] {
        const Prism_exposure prism{scene, settings, delays, {lane % width, width}};
        const float4 color = textures.sampled(pixel, scene, prism, textures.pictures(scene, software()));
        return prism.worker.lane == 0U ? textures.output.write(color, pixel) : void();
    };
    pixel.x < textures.output.get_width() ? draw() : void();
}

[[kernel, required_threads_per_threadgroup(Shard_tile_masks::bits, 1U, 1U)]] void effect_shatter_picture(const Transition_textures textures,
    const device effect_transition_shard* const shards [[buffer(0)]],
    const device effect_transition_shard_pose* const poses [[buffer(1)]],
    const device uint* const tiles [[buffer(2)]],
    const device effect_transition_shard_geometry* const geometry [[buffer(3)]],
    const device effect_transition_scene& scene [[buffer(4)]],
    const device effect_transition_shatter& settings [[buffer(5)]],
    constant effect_transition_shard_grid& grid [[buffer(6)]],
    threadgroup effect_transition_shard_layer* const layers [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint2 pixel = grid_group(group, uint2(Shard_tile_masks::bits, 1U));
    const Shatter_transition pane{scene, settings, grid, shards, poses, tiles, geometry, layers, lane};
    const float4 color = textures.sampled(pixel, scene, pane, textures.pictures(scene, software()));
    metal::simd_is_first() ? textures.output.write(color, pixel) : void();
}

INSTANTIATE("effect_transition_panels", kernel, effect_transition_sheet, effect_transition_panels);
INSTANTIATE("effect_transition_page", kernel, effect_transition_sheet, effect_transition_page);
INSTANTIATE("effect_transition_curtain", kernel, effect_transition_sheet, effect_transition_curtain);
INSTANTIATE("effect_transition_melt", kernel, effect_transition_sheet, effect_transition_melt);
INSTANTIATE("effect_transition_genie", kernel, effect_transition_sheet, effect_transition_genie);
INSTANTIATE("effect_transition_container", kernel, effect_transition_sheet, effect_transition_container);
INSTANTIATE("effect_transition_morph", kernel, effect_transition_sheet, effect_transition_morph);
