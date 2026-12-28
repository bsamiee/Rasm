#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/warping/maps.h"
#include "graphics/imaging/warping/pixel_sort.h"
#include "graphics/imaging/warping/resampling.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_warp {
    imaging_warp_sampling sampling;
    uint32_t numbers MEANING("1 to mix what the picture holds as it is stored, for heights and other numbers. 0 to mix it as light");
    uint32_t reserved;
} effect_warp;

typedef enum __attribute__((enum_extensibility(closed))) effect_plane_source : uint32_t {
    effect_plane_source_rows MEANING("Four numbers a texel, which follow the record row by row"),
    effect_plane_source_image MEANING("Picture bound to the effect"),
    effect_plane_source_light MEANING("Light of the content as a height"),
    effect_plane_source_level MEANING("Number of this record as a height, which follows a field from texel to texel"),
    effect_plane_source_table MEANING("Texture the map holds by its handle, where the layer is a texture too"),
    effect_plane_source_drawn MEANING("Such a texture with a texel for each pixel of the part that is drawn, as a pass before this one leaves it")
} effect_plane_source;

typedef struct effect_plane {
    uint32_t width MEANING("Texels across the layer. Wide ones pass over what is finer. An image has its own");
    uint32_t height;
    effect_plane_source source;
    float level;
} effect_plane;

typedef struct SUBJECT(relief) effect_ripples {
    uint32_t count PARAMETER(parameter_unit_one, 0, imaging_warp_most_rows, "Ripples that follow the record");
    uint32_t pinned MEANING("1 holds the edges of the picture still, 0 lets them ride the waves");
} effect_ripples;

typedef struct effect_sort {
    imaging_spans spans;
    effect_plane headings MEANING("Ways the runs follow, in rows behind the record, each as long as it is sure. 0 wide for straight lines");
} effect_sort;

typedef struct SUBJECT(relief) effect_emboss {
    packed_float2 facing MEANING("Unit direction, right and down, in which a rise in light turns bright");
    float strength MEANING("Light added for each unit of that rise, below 0 to press in") USUAL(0.0F, 4.0F);
    float gray PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the picture's color that gives way to the middle");
    float radius PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points on each side at which the light is compared") USUAL(0.5F, 4.0F);
    float midpoint PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light of that middle");
} effect_emboss;

static_assert(sizeof(effect_warp) == 152U && alignof(effect_warp) == 8U && __builtin_offsetof(effect_warp, numbers) == 144U);
static_assert(sizeof(effect_plane) == 16U && alignof(effect_plane) == 4U);
static_assert(sizeof(effect_ripples) == 8U && alignof(effect_ripples) == 4U);
static_assert(sizeof(effect_sort) == 88U && alignof(effect_sort) == 4U && __builtin_offsetof(effect_sort, headings) == 72U);
static_assert(sizeof(effect_emboss) == 24U && alignof(effect_emboss) == 4U);

#ifdef __METAL_VERSION__
struct Row_plane {
    const device packed_float4* texels;
    effect_plane record;

    auto get_width() const -> uint { return record.width; }

    auto get_height() const -> uint { return record.height; }

    auto read(const uint2 texel) const -> float4 { return float4(texels[texel.y * record.width + texel.x]); }
};

template <typename Layer, typename Read>
struct Layer_plane;

template <typename Read>
struct Table_plane;

template <typename Layer, typename Read>
struct Layer_steps {
    const thread Layer_site<Layer>* at;
    const thread Effect_elements<Read>* elements;

    template <uint Most>
    [[gnu::always_inline]] auto numbers(const device void* const record, const uint size, const float2 point) const -> Field_answers<Most> {
        return elements->template rows<Most>(at->site.bounds.xy + point, uint(static_cast<const device uchar*>(record) - at->site.payload), size);
    }

    auto plane(const imaging_warp_picture map, const device uchar* const record) const {
        const device auto* const place = reinterpret_cast<const device effect_plane*>(payload_after<imaging_warp_picture>(record));
        const Layer_plane<Layer, Read> layer{*this, place, *place};
        if constexpr (metal::is_same_v<Layer, Texture_layer>) {
            return Table_plane<Read>{layer, map.plane};
        } else {
            return layer;
        }
    }

    auto plane(const imaging_warp_motion map, const device uchar* const) const -> metal::texture2d<float> {
        if constexpr (metal::is_same_v<Layer, Texture_layer>) {
            return map.plane;
        } else {
            return {};
        }
    }

    [[gnu::always_inline]] auto answers(const device uchar* const record, const uint followed, const float2 point, const float) const -> Field_answers<imaging_warp_most_answers> {
        const bool pictured = reinterpret_cast<const device imaging_warp_map*>(record)->kind == imaging_warp_map_kind_picture;
        const uint whole = uint(next_record(record - sizeof(parameter_step)) - record);
        const auto found = [&]() __attribute__((always_inline)) { return numbers<uint(imaging_warp_most_answers)>(record, pictured ? uint(sizeof(imaging_warp_picture)) : whole, point); };
        return followed != 0U ? found() : Field_answers<imaging_warp_most_answers>{};
    }
};

template <typename Layer, typename Read>
struct Layer_plane {
    Layer_steps<Layer, Read> steps;
    const device effect_plane* place;
    effect_plane record;

    auto image() const -> Effect_picture { return steps.at->site.image; }

    auto get_width() const -> uint { return record.source == effect_plane_source_image ? image().get_width() : record.width; }

    auto get_height() const -> uint { return record.source == effect_plane_source_image ? image().get_height() : record.height; }

    [[gnu::always_inline]] auto read(const uint2 texel) const -> float4 {
        const Site site = *steps.at;
        const float2 point = (float2(texel) + 0.5F) / float2(record.width, record.height) * site.extent();
        const auto raised = [](const float height) { return float4(0.0F, 0.0F, height, 1.0F); };
        switch (record.source) {
        case effect_plane_source_rows:
            return Row_plane{reinterpret_cast<const device packed_float4*>(step_after<effect_plane>(place)), record}.read(texel);
        case effect_plane_source_image:
            return metal::is_null_texture(site.image.packed) ? site.image.read(texel) : unpremultiply(site.image.read(texel));
        case effect_plane_source_light:
            return raised(luminance(site.linear(steps.at->clamped(site.bounds.xy + point))));
        case effect_plane_source_level:
            return raised(steps.template numbers<1U>(place, uint(sizeof(effect_plane)), point).stated(record).level);
        case effect_plane_source_table:
        case effect_plane_source_drawn:
            return float4(0.0F);
        }
    }
};

template <typename Layer>
struct Layer_texels {
    const thread Layer_site<Layer>* at;

    auto size() const -> float2 { return metal::max(metal::rint(at->site.extent() / at->site.pixel), 1.0F); }

    auto get_width() const -> uint { return uint(size().x); }

    auto get_height() const -> uint { return uint(size().y); }

    MEANING("Where a texture over the drawn part holds a texel of the layer") auto stored(const uint2 texel) const -> uint2 {
        return uint2(int2(texel) + int2(metal::rint((at->site.bounds.xy - at->layer.canvas.xy) / at->site.pixel)));
    }

    auto light(const float2 point) const -> float4 { return at->site.linear(at->clamped(at->site.bounds.xy + point * at->site.pixel)); }

    auto read(const uint2 texel) const -> float4 {
        if constexpr (metal::is_same_v<Layer, Texture_layer>) {
            return at->site.linear(at->layer.texture.read(stored(texel)));
        } else {
            return light(shading::sample_position(texel));
        }
    }

    [[gnu::always_inline]] auto operator()(const float2 point, const Texture_filter filter) const -> float4 {
        const float2 whole = size();
        const float3 place = filter.wrapped(point, whole);
        const bool2 joins = bool2(filter.across == shading_texture_wrap_periodic, filter.down == shading_texture_wrap_periodic) && (place.xy < 0.5F || place.xy > whole - 0.5F);
        const bool direct = filter.sampling == shading_texture_filter_linear && !metal::any(joins);
        return direct ? place.z * light(place.xy) : sampled(*this, point, filter);
    }
};

template <typename Read>
struct Table_plane {
    Layer_plane<Texture_layer, Read> layer;
    shading_texture_table table;

    auto texels() const -> Layer_texels<Texture_layer> { return {layer.steps.at}; }

    template <typename Table, typename Texels, typename Own>
    [[gnu::always_inline]] auto chosen(const Table held, const Texels drawn, const Own own) const {
        switch (layer.record.source) {
        case effect_plane_source_rows:
        case effect_plane_source_image:
        case effect_plane_source_light:
        case effect_plane_source_level:
            return own();
        case effect_plane_source_table:
            return held();
        case effect_plane_source_drawn:
            return drawn();
        }
    }

    auto get_width() const -> uint {
        return chosen([&] { return table.get_width(); }, [&] { return texels().get_width(); }, [&] { return layer.get_width(); });
    }

    auto get_height() const -> uint {
        return chosen([&] { return table.get_height(); }, [&] { return texels().get_height(); }, [&] { return layer.get_height(); });
    }

    [[gnu::always_inline]] auto read(const uint2 texel) const -> float4 {
        return chosen([&] { return table.read(texel); }, [&] { return table.read(texels().stored(texel)); }, [&] { return layer.read(texel); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHAINS]

template <typename Layer, typename Chain, typename Strength>
[[gnu::always_inline]] static inline auto traced_place(const Layer_site<Layer> at, const Chain chain, const float2 start, const Strength strength) -> Warp_place {
    return warp_place(chain.walked(warp_sites(start, float2(at.site.pixel)), strength).sites, chain.period);
}

template <typename Layer, typename Chain, typename Strength>
[[gnu::always_inline]] static inline auto layer_place(const Layer_site<Layer> at, const Chain chain, const float2 start, const Strength strength) -> Warp_place {
    constexpr float calm = 2.0F;
    const float pixel = at.site.pixel;
    const Warp_point center = chain.traced(start, strength);
    const float2 across = metal::dfdx(start);
    const float2 down = metal::dfdy(start);
    const metal::float2x2 moved(nearest_way(metal::dfdx(center.at), chain.period), nearest_way(metal::dfdy(center.at), chain.period));
    const metal::float2x2 turned(float2(down.y, -across.y), float2(-down.x, across.x));
    const metal::float2x2 stretch = moved * turned * safe_div(pixel, wedge(across, down));
    const float longest = metal::max(metal::length_squared(stretch[0]), metal::length_squared(stretch[1]));
    const bool even = metal::quad_all(center.coverage >= 1.0F) && longest <= calm * calm * pixel * pixel;
    return even ? Warp_place{center.at, center.coverage, center.delay, stretch, metal::float2x2(0.0F)} : traced_place(at, chain, start, strength);
}

template <typename Chain, typename Strength>
[[gnu::always_inline]] static inline auto layer_place(const Layer_site<Texture_layer> at, const Chain chain, const float2 start, const Strength strength) -> Warp_place {
    return traced_place(at, chain, start, strength);
}

template <typename Layer, typename Read, typename Element>
[[gnu::always_inline]] static inline auto drawn(const thread effect_warp& record, const Layer_site<Layer> layer, const Effect_mask<Read> mask, const Effect_elements<Element> elements) -> float4 {
    constexpr float sharpened = 1.5F;
    const Site site = record.numbers != 0U ? with<&Site::encoding>(layer.site, shading_color_encoding{}) : layer.site;
    const Layer_site<Layer> at{site, layer.layer};
    const float2 extent = site.extent();
    const float2 start = site.position - site.bounds.xy;
    const auto strength = [&](const float2 point) __attribute__((always_inline)) {
        const float2 place = site.bounds.xy + point;
        return mask(place) * elements(place).sampling.share;
    };
    const Layer_steps<Layer, Element> steps{&at, &elements};
    const imaging_warp_sampling sampling = with<&imaging_warp_sampling::share>(record.sampling, strength(start));
    const auto chain = [&](const device uchar* const moment, const float seconds) __attribute__((always_inline)) {
        return Warp_chain<Layer_steps<Layer, Element>>{moment + sizeof(parameter_step), next_record(moment), extent, sampling.period(extent), steps, sampling.time + seconds};
    };
    const uint own = warp_middle(sampling, start / extent);
    const Warp_place place = layer_place(at, chain(warp_moment_at(site.payload, own), imaging_warp_moment(sampling, own)), start, strength);
    const Warp_path path = warp_path(sampling, site.payload, start, extent, site.pixel, place, [&](const device uchar* const moment, const float seconds) __attribute__((always_inline)) {
        return chain(moment, seconds).traced(start, strength);
    });
    const bool shrinks = metal::min(metal::length_squared(place.stretch[0]), metal::length_squared(place.stretch[1])) > sharpened * sharpened * site.pixel * site.pixel;
    const Texture_filter stated = sampling.filter(record.numbers == 0U);
    const Texture_filter filter = shrinks && sampling.sampling != shading_texture_filter_nearest ? with<&Texture_filter::sampling>(stated, shading_texture_filter_linear) : stated;
    const Layer_texels<Layer> texels{&at};
    const auto content = [&](const float2 point) __attribute__((always_inline)) { return texels(point / site.pixel, filter); };
    const bool seamed = sampling.feather > 0.0F && sampling.across == shading_texture_wrap_periodic;
    const auto read = [&](const float2 point, const float, const metal::float2x2)
                          __attribute__((always_inline)) { return seamed ? joined_seam(point, extent.x, sampling.feather, content) : content(point); };
    return site.shown(path.gathered(read, true).light);
}

// --- [CRESTS]

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const effect_ripples record, const Layer_site<Layer> at, const Effect_mask<Read> mask) -> float4 {
    const Site site = at;
    const auto ripples = site.items<imaging_warp_ripple>();
    const Warp_site within{site.position - site.bounds.xy, site.extent()};
    const float3 crest = fold(Steps<uint(imaging_warp_most_rows)>(record.count), float3(0.0F), [&](const uint index, const float3 held) {
        const imaging_warp_ripple ripple = ripples[index];
        const float3 wave = warp_rippled(ripple, within);
        return held + float3(wave.xy, ripple.light * metal::max(wave.z, 0.0F));
    });
    const float2 seen = site.position - mask.amount * within.side() * crest.xy;
    return lit_surface(site.encoding, record.pinned != 0U ? at.clamped(seen) : at.sample(seen), float3(mask.amount * crest.z));
}

// --- [RUNS]

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread effect_sort& record, const Layer_site<Layer> at, const Effect_mask<Read> mask) -> float4 {
    const Site site = at;
    const imaging_spans stated = record.spans;
    const uint2 picture = uint2(metal::max(metal::ceil(site.extent() / site.pixel), 1.0F));
    const int2 pixel = int2(metal::floor(site.texel()));
    const auto light = [&](const int2 place) __attribute__((always_inline)) { return site.linear(at.tap(site.pixel * float2(place - pixel))); };
    const auto lined = [&]() __attribute__((always_inline)) {
        const float2 heading = metal::abs(bearing(stated.angle));
        const auto lines = sorting::Lines::over(stated.angle, picture, heading.y > heading.x);
        const int2 place = lines.place(pixel);
        const int2 own = lines.counted(place);
        const auto along = [&](const int index) __attribute__((always_inline)) {
            const int2 next(index, place.y);
            return lines.counted(next).y == own.y ? light(lines.pixel(next)) : float4(0.0F);
        };
        const int chosen = sorting::Spans::of(stated, lines.reversed).sorted_place(own, int(lines.upright ? picture.y : picture.x), along);
        return float2(lines.pixel(int2(chosen, place.y)) - pixel);
    };
    const auto walked = [&]() __attribute__((always_inline)) {
        const auto spans = sorting::Spans::of(stated, false);
        const Row_plane headings{site.items<packed_float4>(), record.headings};
        const float2 cells = float2(texture_extent(headings)) / float2(picture);
        const auto ordered = [&](const float2 place) __attribute__((always_inline)) {
            const float level = shading::inside_extent(place, picture) ? spans.level(light(int2(place))) : NAN;
            return spans.order(level, spans.holds(level));
        };
        const auto heading = [&](const float2 place) __attribute__((always_inline)) {
            const float2 way = bilinear(headings, place * cells).xy;
            return shading::Motion{way, metal::length(way), 0.0F};
        };
        return spans.walked(shading::sample_position(uint2(pixel)), ordered, heading);
    };
    const bool moves = mask.amount != 0.0F && metal::all(pixel >= 0 && pixel < int2(picture));
    const float2 way = !moves ? float2(0.0F) : record.headings.width > 0U ? walked() : lined();
    return metal::all(way == 0.0F) ? at.center() : at.tap(stated.share * mask.amount * site.pixel * way);
}

// --- [RELIEF]

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const effect_emboss record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const auto relief = [&] {
        const auto light = at.clamped_linear();
        const float2 shift = record.radius * float2(record.facing);
        const float4 high = light(site.position + shift);
        const float4 low = light(site.position - shift);
        return record.strength * (luminance(high) - luminance(low)) * metal::min(high.a, low.a);
    };
    const float shade = record.radius > 0.0F && record.strength != 0.0F ? relief() : 0.0F;
    const float4 source = at.center();
    const auto shaded = [&] { return site.shown(map_unpremultiplied(site.linear(source), [&](const float3 rgb) { return metal::mix(rgb, record.midpoint, record.gray) + shade; })); };
    return source.a > 0.0F && (shade != 0.0F || record.gray > 0.0F) ? shaded() : source;
}
#endif
