#include <metal_stdlib>

#include <SwiftUI/SwiftUI_Metal.h>

#include "data/parameters/parameter.h"
#include "graphics/effects/effect.h"
#include "graphics/effects/transitions/exposure.h"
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

    Value_grid(const device float* const data, const int size, const float2 grid)
        : values(data), count(uint(metal::max(size, 0)) / 4U), extent(metal::all(grid >= 1.0F && grid <= float(count)) ? uint2(grid) : uint2(0U)) {}

    auto read(const uint2 at) const -> float4 {
        const uint index = at.y * extent.x + at.x;
        return float4(reinterpret_cast<const device packed_float4*>(values)[index]);
    }

    auto operator()(const float2 uv, const bool smooth = true) const -> float4 {
        const Sample_grid grid{extent, [&](const uint2 at) { return read(at); }};
        const auto sampled = [&] { return smooth ? bilinear(grid, uv * float2(extent)) : read(texel_under(uv, extent)); };
        return extent.x != 0U && extent.y <= count / extent.x ? sampled() : float4(0.0F);
    }
};

struct Layer_picture {
    SwiftUI::Layer layer;
    float4 bounds;
    shading_color_pixel pixels;
    float2 pixel;

    auto stored(const float2 uv) const -> half4 {
        const float2 inset = 0.5F * metal::min(bounds.zw, pixel);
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
        const float2 texel = 0.5F / float2(texture_extent(image));
        return image.sample(unit_linear, metal::clamp(metal::mix(region.xy, region.zw, uv), region.xy + texel, region.zw - texel));
    }

    auto stored(const float2 uv) const -> half4 {
        const float2 at = metal::fma(metal::saturate(uv) - 0.5F, scale, float2(0.5F));
        return !shown ? half4(0.0H) : metal::all(at == metal::saturate(at)) ? sample(at, window) : half4(display_encoded(surround, pixels));
    }
};

struct Stacked_atlas {
    metal::texture2d<half> image;
    float2 size;
    float2 sheet;

    static auto above(const metal::texture2d<half> image, const float2 size, const float2 picture, const bool pictured) -> Stacked_atlas {
        const float2 beneath = pictured ? metal::ceil(picture) : float2(0.0F);
        return {image, size, float2(metal::max(size.x, beneath.x), size.y + beneath.y)};
    }

    auto held() const -> bool { return size.y > 0.0F; }

    auto beneath(const float2 picture) const -> float4 { return float4(0.0F, size.y / sheet.y, metal::ceil(picture.x) / sheet.x, 1.0F); }

    auto level(const float2 uv) const -> float { return float(image.sample(unit_linear, metal::clamp(uv * size, 0.5F, size - 0.5F) / sheet).a); }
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
            const float2 place = transition_oriented(uv, mirrored);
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
    Stacked_atlas lane;

    auto motion(const float2 uv, const bool incoming, const float = 0.0F) const -> float3 {
        const float4 moved = moves(transition_oriented(uv, first.mirrored));
        return float3(transition_oriented(metal::select(moved.xy, -moved.xy, bool2(incoming)), first.mirrored, 0.0F), moved.w);
    }

    auto has_depth(const bool) const -> bool { return false; }

    auto depth(const float2, const bool) const -> float { return 1.0F; }

    auto guided(const float2 uv, const bool smooth) const -> float4 { return guides.count != 0U ? guides(uv, smooth) : float4(lane.held() ? lane.level(uv) : 0.0F, 0.0F, 0.0F, 1.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Geometry>
[[gnu::always_inline]] static inline auto viewed(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const effect_transition_scene& scene,
    const thread Geometry& geometry,
    const Value_grid moves,
    const Value_grid guides,
    const half4 gray,
    const half4 red,
    const metal::texture2d<half> image,
    const float3 layout) -> half4 {
    const float pictured = layout.x;
    const float separation = layout.y;
    const bool mirrored = scene.frame.mirrored != 0U;
    const float2 pixel = swiftui_pixel_size(position);
    const float2 extent = metal::max(bounds.zw - float2(0.0F, metal::abs(separation)), pixel);
    const auto shown = [&] {
        const float2 seen = (position - bounds.xy) / extent;
        const float2 uv = transition_oriented(seen, mirrored);
        const shading_color_pixel pixels{swiftui_display_encoding(gray, red), shading_color_alpha_premultiplied};
        const Stacked_atlas lane = Stacked_atlas::above(image, float2(metal::ceil(extent.x), layout.z), extent, pictured > 0.0F);
        const float4 window = lane.held() ? lane.beneath(extent) : float4(0.0F, 0.0F, 1.0F, 1.0F);
        const float2 size = (window.zw - window.xy) * float2(texture_extent(image));
        const float2 scale = float2(shading_picture_fitted_scale(scene.frame.fit, packed_float2(extent), packed_float2(size)));
        const Image_picture target{image, pixels, scene.frame.surround, scale, pictured > 0.0F, window};
        const auto page = [&](const float offset) { return Layer_picture{layer, float4(bounds.x, bounds.y + metal::max(offset, 0.0F), extent), pixels, pixel}; };
        const Layer_picture source = page(separation);
        const Layer_picture incoming = page(-separation);
        const bool arriving = pictured < 0.0F;
        const Transition_location at{.uv = uv, .extent = extent, .pixel = pixel};
        const auto drawn = [&](const thread Geometry& sheet, const float transmission) __attribute__((always_inline)) {
            const Layer_pair<Layer_picture> pictures{{source, target, !arriving, mirrored}, {incoming, target, arriving || separation != 0.0F, mirrored, transmission}, moves, guides, lane};
            const auto endpoint = [&](const bool to) { return float4(to ? pictures.second.stored(uv) : pictures.first.stored(uv)); };
            return half4(transition_between(scene.timing.progress, endpoint, [&] { return display_encoded(transition_drawn(scene, sheet, at, pictures), pixels); }));
        };
        if constexpr (metal::is_same_v<Geometry, effect_transition_prisms>) {
            const auto card = with<&effect_transition_prisms::ground>(geometry, arriving ? float4(0.0F) : geometry.ground);
            return drawn(card, arriving ? 1.0F - geometry.ground.a : 1.0F);
        } else {
            return drawn(geometry, 1.0F);
        }
    };
    return metal::all(position >= bounds.xy && position < bounds.xy + extent) ? shown() : half4(0.0H);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Geometry>
[[stitchable]] half4 transition_view(const float2 position,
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
    const auto unchanged = [&] { return layer.sample(position); };
    return load_record<effect_transition_scene>(record, size, unchanged, [&](const thread effect_transition_scene& scene) {
        const auto shown = [&](const thread Geometry& geometry) __attribute__((always_inline)) {
            return viewed<Geometry>(position, layer, bounds, scene, geometry, {moves, move_count, move_grid}, {guides, guide_count, guide_grid}, gray, red, image, layout);
        };
        if constexpr (metal::is_same_v<Geometry, effect_transition_scene>) {
            return shown(scene);
        } else {
            return load_record<Geometry>(step_after<effect_transition_scene>(record), payload_length<effect_transition_scene>(record, uint(size)), unchanged, shown);
        }
    });
}

[[stitchable]] half4 effect_text_transition_view(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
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
    const float2 pixel = swiftui_pixel_size(position);
    const auto unchanged = [&] { return layer.sample(position); };
    return load_record<effect_text_transition>(record, size, unchanged, [&](const effect_text_transition text) {
        const device auto* const rows = reinterpret_cast<const device effect_text_line*>(static_cast<const device effect_text_transition*>(record) + 1);
        const uint bytes = uint(size) - uint(sizeof(effect_text_transition));
        const uint lines = metal::min(metal::max(text.lines, 1U), bytes / uint(sizeof(effect_text_line)));
        const uint slots = (bytes - lines * uint(sizeof(effect_text_line))) / uint(sizeof(effect_text_slot));
        const device auto* const places = reinterpret_cast<const device effect_text_slot*>(rows + lines);
        const auto turned = [&](const float2 pair) { return text.vertical != 0U ? pair.yx : pair; };
        const bool alone = text.lines == 0U;
        const bool leaving = text.leaving != 0U;
        const float2 local = position - bounds.xy;
        const float2 axes = turned(local);
        const uint row = alone ? 0U : partition_point(0U, lines, [&](const uint index) { return rows[index].end <= axes.y; });
        const auto lined = [&] {
            const effect_text_line line = rows[row];
            const bool fits = line.first < line.last && line.last <= slots && line.end > line.start;
            const uint place = !fits || alone ? line.first : partition_point(line.first, line.last, [&](const uint index) { return places[index].end <= axes.x; });
            const auto shown = [&] {
                const effect_text_slot slot = places[place];
                const float here = effect_text_shown(text, slot.time);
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
                    const float slope = slot.time * (1.0F - slot.time);
                    const float phase = leaving ? 1.0F - here : here;
                    const effect_transition_scene scene = with<&effect_transition_scene::frame, &effect_transition_scene::timing>(stated,
                        with<&effect_transition_frame::side, &effect_transition_frame::seed>(stated.frame, side, branch(stated.frame.seed, slot.seed)),
                        with<&effect_transition_timing::progress, &effect_transition_timing::rate>(stated.timing, phase, 30.0F * slope * slope / text.duration));
                    const bool mirrored = scene.frame.mirrored != 0U;
                    const Image_picture nothing{image, pixels, float4(0.0F), float2(1.0F), false};
                    const Layer_pair<Letter_picture> pictures{
                        {letter, nothing, leaving, mirrored}, {letter, nothing, !leaving, mirrored}, {moves, move_count, move_grid}, {guides, guide_count, guide_grid}, {image, guide, guide}
                    };
                    const Transition_location at{.uv = transition_oriented(held, mirrored), .extent = extent, .pixel = pixel};
                    const auto endpoint = [&](const bool to) { return to != leaving ? float4(letter.at(local)) : float4(0.0F); };
                    return half4(transition_between(phase, endpoint, [&] { return display_encoded(transition_drawn(scene, scene, at, pictures), pixels); }));
                };
                return load_record<effect_transition_scene>(change, change_size, dimmed, played);
            };
            return fits && place < line.last && places[place].end > places[place].start && (alone || axes.x >= places[place].start) ? shown() : unchanged();
        };
        return text.duration > 0.0F && lines >= text.lines && row < lines && (alone || axes.y >= rows[row].start) ? lined() : unchanged();
    });
}

INSTANTIATE("effect_transition_flat_view", stitchable, transition_view, effect_transition_scene);
INSTANTIATE("effect_transition_prisms_view", stitchable, transition_view, effect_transition_prisms);
INSTANTIATE("effect_transition_panels_view", stitchable, transition_view, effect_transition_panels);
INSTANTIATE("effect_transition_page_view", stitchable, transition_view, effect_transition_page);
INSTANTIATE("effect_transition_curtain_view", stitchable, transition_view, effect_transition_curtain);
INSTANTIATE("effect_transition_melt_view", stitchable, transition_view, effect_transition_melt);
INSTANTIATE("effect_transition_genie_view", stitchable, transition_view, effect_transition_genie);
INSTANTIATE("effect_transition_container_view", stitchable, transition_view, effect_transition_container);
