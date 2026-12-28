#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/effects/effect.h"
#include "graphics/effects/transitions/container.h"
#include "graphics/effects/transitions/curtain.h"
#include "graphics/effects/transitions/flat.h"
#include "graphics/effects/transitions/genie.h"
#include "graphics/effects/transitions/melt.h"
#include "graphics/effects/transitions/page.h"
#include "graphics/effects/transitions/panels.h"
#include "graphics/effects/transitions/prisms.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "view.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Value_grid {
    const device float* values;
    uint count;
    uint2 extent;

    auto get_width() const -> uint { return extent.x; }

    auto get_height() const -> uint { return extent.y; }

    auto read(const uint2 at) const -> float4 {
        const uint index = (at.y * extent.x + at.x) * 2U;
        return index + 1U < count ? float4(values[index], values[index + 1U], 0.0F, 1.0F) : float4(0.0F);
    }

    auto operator()(const float2 uv) const -> float4 { return count != 0U ? bilinear(*this, uv * float2(extent)) : float4(0.0F); }
};

struct Layer_picture {
    SwiftUI::Layer layer;
    float4 bounds;
    metal_pixel_encoding pixels;
    float pixel;

    auto stored(const float2 uv) const -> half4 {
        const float2 inset = 0.5F * metal::min(bounds.zw, float2(pixel));
        return layer.sample(bounds.xy + metal::clamp(uv * bounds.zw, inset, bounds.zw - inset));
    }
};

struct Image_picture {
    metal::texture2d<half> image;
    metal_pixel_encoding pixels;
    float4 surround;
    float2 scale;
    bool shown;
    float4 window = float4(0.0F, 0.0F, 1.0F, 1.0F);

    auto sample(const float2 uv, const float4 region) const -> half4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 texel = 0.5F / float2(texture_extent(image));
        return image.sample(linear, metal::clamp(metal::mix(region.xy, region.zw, uv), region.xy + texel, region.zw - texel));
    }

    auto stored(const float2 uv) const -> half4 {
        const float2 at = metal::fma(metal::saturate(uv) - 0.5F, scale, float2(0.5F));
        return !shown ? half4(0.0H) : metal::all(at == metal::saturate(at)) ? sample(at, window) : half4(display_encoded(surround, pixels));
    }
};

struct Packed_lane {
    metal::texture2d<half> image;
    float2 size;
    float2 sheet;

    static auto above(const metal::texture2d<half> image, const float2 size, const float2 picture, const bool pictured) -> Packed_lane {
        const float2 beneath = pictured ? metal::ceil(picture) : float2(0.0F);
        return {image, size, float2(metal::max(size.x, beneath.x), size.y + beneath.y)};
    }

    auto held() const -> bool { return size.y > 0.0F; }

    auto beneath(const float2 picture) const -> float4 { return float4(0.0F, size.y / sheet.y, metal::ceil(picture.x) / sheet.x, 1.0F); }

    auto level(const float2 uv) const -> float {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return float(image.sample(linear, metal::clamp(uv * size, 0.5F, size - 0.5F) / sheet).a);
    }

    auto level(const uint2 cell) const -> float {
        constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::nearest);
        return float(image.sample(nearest, (float2(cell) + 0.5F) / sheet).a);
    }
};

struct Layer_pair {
    struct Side {
        const Layer_picture& layer;
        const Image_picture& destination;
        bool local;
        bool mirrored;
        float transmission = 1.0F;

        auto stored(const float2 uv) const -> half4 {
            const float2 place(mirrored ? 1.0F - uv.x : uv.x, uv.y);
            return local ? layer.stored(place) : destination.stored(place);
        }

        auto sample(const float2 uv) const -> float4 { return display_decoded(float4(stored(uv)), layer.pixels); }

        auto operator()(const float2 uv, const metal::float2x2) const -> float4 { return sample(uv); }

        auto operator()(const float2 uv) const -> float4 { return transmission * sample(uv); }
    };

    Side first;
    Side second;
    Value_grid moves;
    Value_grid guides;
    Packed_lane lane;

    auto motion(const float2 uv) const -> float4 {
        const float4 moved = moves(float2(first.mirrored ? 1.0F - uv.x : uv.x, uv.y));
        return float4(first.mirrored ? -moved.x : moved.x, moved.yzw);
    }

    auto depth(const float2, const bool) const -> float { return 1.0F; }

    auto coverage(const shader_coverage guide, const float2 uv) const -> float {
        const auto& layer = first.layer;
        const Site site{float4(0.0F, 0.0F, layer.bounds.zw), uv * layer.bounds.zw, layer.pixel, layer.pixels.encoding, lane.image};
        const auto packed = [&] { return lane.held() ? coverage_value(guide, lane.level(uv)) : covered(guide, site, [&] { return first.stored(uv); }); };
        return guides.count != 0U ? coverage_value(guide, guides(uv).x) : packed();
    }
};

struct Field_picture {
    Value_grid grid;
    Site site;

    auto coverage(const shader_coverage guide, const float2 uv) const -> float {
        return grid.count != 0U ? coverage_value(guide, grid(uv).x) : covered(guide, with<&Site::position>(site, uv * site.bounds.zw), [] { return half4(0.0H); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Geometry>
[[gnu::always_inline]] static inline auto changed(const effect_transition_scene& scene, const Geometry& geometry, const Transition_location at, const Layer_pair pictures) -> float4 {
    return transition_drawn(scene, geometry, at, pictures);
}

[[gnu::always_inline]] static inline auto changed(const effect_transition_scene& scene, const effect_transition_prisms& settings, const Transition_location place, const Layer_pair pictures)
    -> float4 {
    constexpr uint samples = effect_transition_prisms::least_taps;
    constexpr uint card_columns = uint(M_SQRT2_F) + 1U;
    const bool arriving = !pictures.first.local;
    const auto& second = pictures.second;
    const Transition_location at = located(scene, place);
    const Layer_pair::Side back{second.layer, second.destination, second.local, second.mirrored, arriving ? 1.0F - settings.ground.a : 1.0F};
    const Layer_pair faces{pictures.first, back, pictures.moves, pictures.guides, pictures.lane};
    const effect_transition_prisms card = with<&effect_transition_prisms::turn, &effect_transition_prisms::ground>(settings, M_PI_F, arriving ? float4(0.0F) : settings.ground);
    const Prism_form form = Prism_form::of(scene, card, at);
    const auto field = Wipe_field<Layer_pair>::of(scene.wipe, scene.frame.seed, at, pictures);
    const auto delay = [&](const float2 cell, const float2 home) {
        return pictures.lane.held() ? pictures.lane.level(form.indices(uint2(cell))) : field(with<&Transition_location::uv>(at, at.frame_uv(home)));
    };
    const auto shots = Exposures<effect_transition_prisms>::of(scene, at);
    const auto sample = [&](const uint index, const float4 sum) { return sum + prisms_drawn<card_columns>(scene, card, form, shots(index), faces, delay); };
    return fold(Steps<samples>(), float4(0.0F), sample) / float(samples);
}

static inline auto lane_width(const thread effect_transition_prisms& settings, const float2) -> float { return settings.count.x; }

template <typename Geometry>
static inline auto lane_width(const thread Geometry&, const float2 extent) -> float {
    return metal::ceil(extent.x);
}

template <typename Geometry>
[[gnu::always_inline]] static inline auto viewed(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const effect_transition_scene scene,
    const Geometry geometry,
    const Value_grid moves,
    const Value_grid guides,
    const half4 gray,
    const half4 red,
    const metal::texture2d<half> image,
    const float3 layout) -> half4 {
    const float pictured = layout.x;
    const float separation = layout.y;
    const bool mirrored = scene.frame.mirrored != 0U;
    const float pixel = swiftui_pixel_width(position);
    const float2 extent = metal::max(bounds.zw - float2(0.0F, metal::abs(separation)), float2(pixel));
    const auto shown = [&] {
        const float2 seen = (position - bounds.xy) / extent;
        const float2 uv(mirrored ? 1.0F - seen.x : seen.x, seen.y);
        const metal_pixel_encoding pixels{swiftui_display_encoding(gray, red), metal_pixel_alpha_premultiplied};
        const Packed_lane lane = Packed_lane::above(image, float2(lane_width(geometry, extent), layout.z), extent, pictured > 0.0F);
        const Image_picture whole{image, pixels, scene.frame.surround, fitted_scale(scene.frame.fit, extent, float2(texture_extent(image))), pictured > 0.0F};
        const Image_picture target = lane.held() ? with<&Image_picture::window, &Image_picture::scale>(whole, lane.beneath(extent), float2(1.0F)) : whole;
        const auto page = [&](const float offset) { return Layer_picture{layer, float4(bounds.x, bounds.y + metal::max(offset, 0.0F), extent), pixels, pixel}; };
        const Layer_picture source = page(separation);
        const Layer_picture incoming = page(-separation);
        const bool arriving = pictured < 0.0F;
        const Layer_pair pictures{{source, target, !arriving, mirrored}, {incoming, target, arriving || separation != 0.0F, mirrored}, moves, guides, lane};
        const Transition_location at{.uv = uv, .extent = extent, .pixel = float2(pixel)};
        const auto endpoint = [&](const bool to) { return float4(to ? pictures.second.stored(uv) : pictures.first.stored(uv)); };
        return half4(transition_between(scene.timing.progress, endpoint, [&] { return display_encoded(changed(scene, geometry, at, pictures), pixels); }));
    };
    return metal::all(position >= bounds.xy && position < bounds.xy + extent) ? shown() : half4(0.0H);
}

static inline auto field_shown(const device float* const values, const int count, const float2 grid, const float3 frame, const metal::texture2d<half> image) -> Field_picture {
    return {{values, uint(count), uint2(grid)}, {float4(0.0F, 0.0F, frame.xy), float2(0.0F), frame.z, shading_color_encoding{}, image}};
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] half4 effect_transition_guide_view(const float2 position, const device void* const record, const int, const float3 frame, const metal::texture2d<half> image) {
    const device effect_transition_scene& scene = *static_cast<const device effect_transition_scene*>(record);
    const shader_coverage guide = with<&shader_coverage::inverted>(shader_coverage(scene.wipe.guide), 0U);
    return half4(0.0H, 0.0H, 0.0H, half(field_shown(nullptr, 0, float2(0.0F), frame, image).coverage(guide, position / metal::ceil(frame.xy))));
}

[[stitchable]] half4 effect_prism_delays_view(const float2 position,
    const device void* const record,
    const int,
    const device void* const prisms,
    const int,
    const device float* const values,
    const int count,
    const float2 grid,
    const float3 frame,
    const metal::texture2d<half> image) {
    const device effect_transition_scene& scene = *static_cast<const device effect_transition_scene*>(record);
    const Transition_location at = located(scene, {.uv = float2(0.5F), .extent = frame.xy, .pixel = float2(frame.z)});
    const device effect_transition_prisms& settings = *static_cast<const device effect_transition_prisms*>(prisms);
    return half4(0.0H, 0.0H, 0.0H, half(prism_delay(scene, settings, at, uint2(position), field_shown(values, count, grid, frame, image))));
}

[[stitchable]] half4 effect_transition_flat_view(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device float* const moves,
    const int move_count,
    const float2 move_grid,
    const device float* const guides,
    const int guide_count,
    const float2 guide_grid,
    const half4 gray,
    const half4 red,
    const metal::texture2d<half> image,
    const float3 layout) {
    const auto shown = [&] {
        const effect_transition_scene scene = *static_cast<const device effect_transition_scene*>(record);
        return viewed(position, layer, bounds, scene, scene, {moves, uint(move_count), uint2(move_grid)}, {guides, uint(guide_count), uint2(guide_grid)}, gray, red, image, layout);
    };
    return record == nullptr || size < int(sizeof(effect_transition_scene)) ? layer.sample(position) : shown();
}

template <typename Geometry>
[[stitchable]] half4 transition_sheet_view(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device void* const sheet,
    const int sheet_size,
    const device float* const moves,
    const int move_count,
    const float2 move_grid,
    const device float* const guides,
    const int guide_count,
    const float2 guide_grid,
    const half4 gray,
    const half4 red,
    const metal::texture2d<half> image,
    const float3 layout) {
    const auto shown = [&] {
        const effect_transition_scene scene = *static_cast<const device effect_transition_scene*>(record);
        const Geometry geometry = *static_cast<const device Geometry*>(sheet);
        return viewed(position, layer, bounds, scene, geometry, {moves, uint(move_count), uint2(move_grid)}, {guides, uint(guide_count), uint2(guide_grid)}, gray, red, image, layout);
    };
    return record == nullptr || sheet == nullptr || size < int(sizeof(effect_transition_scene)) || sheet_size < int(sizeof(Geometry)) ? layer.sample(position) : shown();
}

INSTANTIATE("effect_transition_prisms_view", stitchable, transition_sheet_view, effect_transition_prisms);
INSTANTIATE("effect_transition_panels_view", stitchable, transition_sheet_view, effect_transition_panels);
INSTANTIATE("effect_transition_page_view", stitchable, transition_sheet_view, effect_transition_page);
INSTANTIATE("effect_transition_curtain_view", stitchable, transition_sheet_view, effect_transition_curtain);
INSTANTIATE("effect_transition_melt_view", stitchable, transition_sheet_view, effect_transition_melt);
INSTANTIATE("effect_transition_genie_view", stitchable, transition_sheet_view, effect_transition_genie);
INSTANTIATE("effect_transition_container_view", stitchable, transition_sheet_view, effect_transition_container);

[[kernel]] void shard_sites(device float4* const sites [[buffer(0)]],
    constant shader_scatter& placement [[buffer(1)]],
    constant shading_color_encoding& encoding [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    const metal::texture2d<half> image [[texture(0)]]) {
    const uint index = grid_index().x;
    const metal_scatter_parameters scatter = placement.elements;
    const float spacing = scatter.spacing;
    const uint side = metal::max(1U, uint(metal::rint(1.0F / spacing)));
    const uint capacity = side * side;
    const uint selected = (2U * index + 1U) * capacity / (2U * metal::max(1U, count));
    const uint row = selected / side;
    const uint column = selected % side;
    const int2 cell = int2(uint2(count < capacity && (row & 1U) != 0U ? side - column - 1U : column, row));
    const Scatter_lattice lattice{float2(-0.5F), int2(0), spacing, 0.0F, 1.0F, 0};
    const auto read = scatter_reader(placement, {float4(0.0F, 0.0F, 1.0F, 1.0F), float2(0.0F), 0.0F, encoding, image}, [&](const float2 point) {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return image.sample(linear, point);
    });
    const Scattered element = scatter_element(scatter, lattice, cell, 0.0F, read);
    sites[index] = element.share > 0.0F ? float4(element.site + 0.5F, element.draw.xy) : float4(-1.0F);
}
