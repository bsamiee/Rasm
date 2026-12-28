#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "data/parameters/parameter.h"
#include "graphics/effects/effect.h"
#include "graphics/effects/transitions/letters.h"
#include "graphics/effects/transitions/sheets.h"
#include "graphics/effects/transitions/solids.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "graphics/vector/glyphs.h"
#include "view.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Value_grid {
    const device float* values;
    uint count;
    uint2 extent;

    auto get_width() const -> uint { return extent.x; }

    auto get_height() const -> uint { return extent.y; }

    auto read(const uint2 at) const -> float4 {
        const uint index = (at.y * extent.x + at.x) * 4U;
        return index + 3U < count ? float4(values[index], values[index + 1U], values[index + 2U], values[index + 3U]) : float4(0.0F);
    }

    auto operator()(const float2 uv) const -> float4 { return count != 0U ? bilinear(*this, uv * float2(extent)) : float4(0.0F); }
};

struct Layer_picture {
    SwiftUI::Layer layer;
    float4 bounds;
    shading_color_pixel pixels;
    float pixel;

    auto stored(const float2 uv) const -> half4 {
        const float2 inset = 0.5F * metal::min(bounds.zw, float2(pixel));
        return layer.sample(bounds.xy + metal::clamp(uv * bounds.zw, inset, bounds.zw - inset));
    }
};

struct Letter_picture {
    SwiftUI::Layer layer;
    shading_color_pixel pixels;
    float2 origin;
    float2 low;
    float2 high;
    float2 beyond;
    float2 moved;
    float2 across;
    float blur;
    bool alone;

    auto at(const float2 place) const -> half4 {
        const auto tap = [&](const float shift) {
            const float2 read = place - moved + across * shift;
            return alone || (metal::all(read >= low) && metal::all(read < high)) ? layer.sample(origin + read) : half4(0.0H);
        };
        return swept(tap, blur);
    }

    auto stored(const float2 uv) const -> half4 { return at(metal::mix(low, high, uv) + beyond); }
};

struct Image_picture {
    metal::texture2d<half> image;
    shading_color_pixel pixels;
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
};

template <typename Source>
struct Layer_pair {
    struct Side {
        const Source& layer;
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

    auto motion(const float2 uv, const bool incoming, const float = 0.0F) const -> float3 {
        const float4 moved = moves(float2(first.mirrored ? 1.0F - uv.x : uv.x, uv.y));
        return float3((incoming ? -1.0F : 1.0F) * float2(first.mirrored ? -moved.x : moved.x, moved.y), moved.w);
    }

    auto has_depth(const bool) const -> bool { return false; }

    auto depth(const float2, const bool) const -> float { return 1.0F; }

    auto guided(const float2 uv, const bool smooth) const -> float4 {
        const auto sampled = [&] { return smooth ? guides(uv) : guides.read(metal::min(uint2(uv * float2(guides.extent)), guides.extent - 1U)); };
        return guides.count != 0U ? sampled() : float4(lane.held() ? lane.level(uv) : 0.0F, 0.0F, 0.0F, 1.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Geometry>
[[gnu::always_inline]] static inline auto changed(const effect_transition_scene& scene, const Geometry& geometry, const Transition_location at, const Layer_pair<Layer_picture> pictures) -> float4 {
    return transition_drawn(scene, geometry, at, pictures);
}

[[gnu::always_inline]] static inline auto changed(
    const effect_transition_scene& scene, const effect_transition_prisms& settings, const Transition_location at, const Layer_pair<Layer_picture> pictures) -> float4 {
    const bool arriving = !pictures.first.local;
    const auto& second = pictures.second;
    const Layer_pair<Layer_picture>::Side back{second.layer, second.destination, second.local, second.mirrored, arriving ? 1.0F - settings.ground.a : 1.0F};
    const auto card = with<&effect_transition_prisms::turn, &effect_transition_prisms::ground>(settings, M_PI_F, arriving ? float4(0.0F) : settings.ground);
    return transition_drawn(scene, card, at, Layer_pair<Layer_picture>{pictures.first, back, pictures.moves, pictures.guides, pictures.lane});
}

template <typename Geometry>
[[gnu::always_inline]] static inline auto viewed(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const effect_transition_scene& scene,
    const Geometry& geometry,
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
        const shading_color_pixel pixels{swiftui_display_encoding(gray, red), shading_color_alpha_premultiplied};
        const Packed_lane lane = Packed_lane::above(image, float2(metal::ceil(extent.x), layout.z), extent, pictured > 0.0F);
        const Image_picture whole{
            image, pixels, scene.frame.surround, float2(shading_picture_fitted_scale(scene.frame.fit, packed_float2(extent), packed_float2(float2(texture_extent(image))))), pictured > 0.0F
        };
        const Image_picture target = lane.held() ? with<&Image_picture::window, &Image_picture::scale>(whole, lane.beneath(extent), float2(1.0F)) : whole;
        const auto page = [&](const float offset) { return Layer_picture{layer, float4(bounds.x, bounds.y + metal::max(offset, 0.0F), extent), pixels, pixel}; };
        const Layer_picture source = page(separation);
        const Layer_picture incoming = page(-separation);
        const bool arriving = pictured < 0.0F;
        const Layer_pair<Layer_picture> pictures{{source, target, !arriving, mirrored}, {incoming, target, arriving || separation != 0.0F, mirrored}, moves, guides, lane};
        const Transition_location at{.uv = uv, .extent = extent, .pixel = float2(pixel)};
        const auto endpoint = [&](const bool to) { return float4(to ? pictures.second.stored(uv) : pictures.first.stored(uv)); };
        return half4(transition_between(scene.timing.progress, endpoint, [&] { return display_encoded(changed(scene, geometry, at, pictures), pixels); }));
    };
    return metal::all(position >= bounds.xy && position < bounds.xy + extent) ? shown() : half4(0.0H);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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

[[stitchable]] half4 effect_text_transition_view(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device void* const lines,
    const int,
    const device void* const slots,
    const int,
    const device void* const change,
    const int change_size,
    const device float* const moves,
    const int move_count,
    const float2 move_grid,
    const device float* const guides,
    const int guide_count,
    const float2 guide_grid,
    const half4 gray,
    const half4 red,
    const metal::texture2d<half> image,
    const float2 guide) {
    const float pixel = swiftui_pixel_width(position);
    const auto unchanged = [&] { return layer.sample(position); };
    return load_record<effect_text_transition>(record, size, unchanged, [&](const effect_text_transition text) {
        const device effect_text_line* const rows = static_cast<const device effect_text_line*>(lines);
        const device effect_text_slot* const places = static_cast<const device effect_text_slot*>(slots);
        const auto turned = [&](const float2 pair) { return text.vertical != 0U ? pair.yx : pair; };
        const bool alone = text.lines == 0U;
        const bool leaving = text.leaving != 0U;
        const float2 local = position - bounds.xy;
        const float2 axes = turned(local);
        const uint row = partition_point(0U, text.lines, [&](const uint index) { return rows[index].end <= axes.y; });
        const auto lined = [&] {
            const effect_text_line line = rows[row];
            const uint place = alone ? line.first : partition_point(line.first, line.last, [&](const uint index) { return places[index].end <= axes.x; });
            const auto shown = [&] {
                const effect_text_slot slot = places[place];
                const float time = metal::saturate((text.elapsed - text.stagger * slot.rank) / text.duration);
                const float phase = smootherstep(time);
                const float here = leaving ? 1.0F - phase : phase;
                const float2 low = turned(float2(slot.start, line.start));
                const float2 high = turned(float2(slot.end, line.end));
                const float2 extent = high - low;
                const float2 seen = (local - low) / extent;
                const float2 inset = metal::min(0.5F * pixel / extent, 0.5F);
                const float2 held = metal::clamp(seen, inset, 1.0F - inset);
                const float2 across = turned(float2(0.0F, 1.0F));
                const shading_color_pixel pixels{swiftui_display_encoding(gray, red), shading_color_alpha_premultiplied};
                const Letter_picture letter{layer, pixels, bounds.xy, low, high, (seen - held) * extent, across * (text.rise * (1.0F - here)), across, text.blur * (1.0F - here), alone};
                const auto dimmed = [&] { return letter.at(local) * half(reveal_opacity(local, here, text.grain, text.softness)); };
                const auto played = [&](const effect_transition_scene& stated) {
                    const float side = line.side * metal::min(extent.x, extent.y) / (line.end - line.start);
                    const float slope = time * (1.0F - time);
                    const effect_transition_scene scene = with<&effect_transition_scene::frame, &effect_transition_scene::timing>(stated,
                        with<&effect_transition_frame::side, &effect_transition_frame::seed>(stated.frame, side, branch(stated.frame.seed, uint(slot.rank))),
                        with<&effect_transition_timing::progress, &effect_transition_timing::rate>(stated.timing, phase, 30.0F * slope * slope / text.duration));
                    const bool mirrored = scene.frame.mirrored != 0U;
                    const Image_picture nothing{image, pixels, float4(0.0F), float2(1.0F), false};
                    const Layer_pair<Letter_picture> pictures{
                        {letter, nothing, leaving, mirrored},
                        {letter, nothing, !leaving, mirrored},
                        {moves, uint(move_count), uint2(move_grid)},
                        {guides, uint(guide_count), uint2(guide_grid)},
                        {image, guide, guide}
                    };
                    const Transition_location at{.uv = float2(mirrored ? 1.0F - held.x : held.x, held.y), .extent = extent, .pixel = float2(pixel)};
                    const auto endpoint = [&](const bool to) { return to != leaving ? float4(letter.at(local)) : float4(0.0F); };
                    return half4(transition_between(phase, endpoint, [&] { return display_encoded(transition_drawn(scene, scene, at, pictures), pixels); }));
                };
                return load_record<effect_transition_scene>(change, change_size, dimmed, played);
            };
            return alone || (place < line.last && axes.x >= places[place].start) ? shown() : unchanged();
        };
        return alone || (row < text.lines && axes.y >= rows[row].start) ? lined() : unchanged();
    });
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
