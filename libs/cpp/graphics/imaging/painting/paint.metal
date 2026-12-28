#include <metal_stdlib>

#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "paint.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float micrometers = 1.0e+6F;
constexpr constant float water_weight = 9810.0F;
constexpr constant float water_viscosity = 1.0e-3F;
constexpr constant float air_drag = 6.0e-3F;
constexpr constant float driest = 1.0F;
constexpr constant float most_exchange = 0.2F;
constexpr constant uint widest_stride = 2U;
constexpr constant float wash_surroundings = 1.0e-3F;
constexpr constant float grain_surroundings = 4.0e-4F;
constexpr constant float bristle_run = 24.0F;
constexpr constant float stroke_settling MEANING("Seconds in which a stroke of a clip turns to what the picture shows now, grows where it is new and goes where nothing needs it") = 0.25F;
constexpr constant uint stroke_planes = 2U;
constexpr constant uint stroke_side = 2U * imaging_paint_limit_reach + 1U;
constexpr constant uint stroke_colors = 2U;
constexpr constant uint most_marks MEANING("Marks painted over a point, the last ones where more cross it") = 16U;

constexpr metal::sampler halved_texels(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PAINT]

struct Paint_film {
    metal::array<float4, imaging_paint_limit_planes> planes;

    template <typename Plane>
    static auto of(const uint count, const Plane plane) -> Paint_film {
        return fold(Steps<imaging_paint_limit_planes>(count), Paint_film{}, [&](const uint index, Paint_film held) {
            held.planes[index] = plane(index);
            return held;
        });
    }

    template <typename Curve>
    auto mapped(const Curve curve) const -> Paint_film {
        return {{{curve(0U, planes[0]), curve(1U, planes[1])}}};
    }

    auto total() const -> float { return metal::dot(planes[0] + planes[1], float4(1.0F)); }

    friend auto operator+(const Paint_film a, const Paint_film b) -> Paint_film { return {{{a.planes[0] + b.planes[0], a.planes[1] + b.planes[1]}}}; }

    friend auto operator-(const Paint_film a, const Paint_film b) -> Paint_film { return {{{a.planes[0] - b.planes[0], a.planes[1] - b.planes[1]}}}; }

    friend auto operator*(const Paint_film a, const Paint_film b) -> Paint_film { return {{{a.planes[0] * b.planes[0], a.planes[1] * b.planes[1]}}}; }

    friend auto operator*(const Paint_film a, const float amount) -> Paint_film { return {{{a.planes[0] * amount, a.planes[1] * amount}}}; }
};

struct Painted {
    Paint_film floating;
    Paint_film settled;
    float height;
    float water;
    float wet;
    float roughness MEANING("Of what is dry below the paint of this layer");
};

struct Paints {
    metal::texture2d<float, metal::access::read> table;
    uint planes;

    auto lanes(const uint column) const -> Paint_film {
        return Paint_film::of(planes, [&](const uint plane) { return table.read(uint2(column, imaging_paint_limit_pigments + plane)); });
    }

    auto stated(const uint column) const -> float { return table.read(uint2(column, imaging_paint_limit_pigments + imaging_paint_limit_planes)).x; }

    auto sinking() const -> Paint_film { return lanes(0U); }

    auto loose() const -> Paint_film { return lanes(1U); }

    auto unit() const -> Paint_film { return lanes(3U); }

    auto traveling(const float drying) const -> Paint_film {
        return sinking().mapped([&](const uint, const float4 rate) { return 1.0F / (1.0F + rate * (drying / 100.0F)); });
    }

    auto binder() const -> float { return stated(0U); }

    auto body() const -> float { return stated(1U); }

    auto depth(const Paint_film amounts) const -> float { return (amounts * lanes(2U)).total(); }

    auto roughness(const float depth, const float below) const -> float { return metal::mix(below, stated(2U), -expm1(-depth)); }

    auto film(const Paint_film amounts) const -> Pigment {
        return fold(Steps<imaging_paint_limit_pigments>(4U * planes), Pigment{0.0F, 0.0F}, [&](const uint index, const Pigment held) {
            const float amount = amounts.planes[index / 4U][index % 4U];
            const auto added = [&] {
                const auto band = [&](const uint column) { return table.read(uint2(column, index)); };
                return held + Pigment{{band(0U), band(1U)}, {band(2U), band(3U)}} * amount;
            };
            return amount > 0.0F ? added() : held;
        });
    }

    auto within(const Band_spectrum seen) const -> Band_spectrum {
        const float index = binder();
        return seen.mapped([&](const float4 band) { return saunderson_internal(band, index); });
    }

    auto seen(const Band_spectrum reached, const float index) const -> Band_spectrum {
        return reached.mapped([&](const float4 band) { return saunderson_external(band, index); });
    }

    auto over(const Paint_film amounts, const Band_spectrum ground, const float index) const -> Band_spectrum { return seen(film(amounts).over(within(ground)), index); }
};

// --- [STROKES]

struct Paint_stroke {
    float2 center = float2(0.0F);
    float heading = 0.0F;
    float order MEANING("Place among the strokes, which it keeps and draws its strays from. Below 0 for an empty cell, whose next stroke draws from it") = 0.0F;
    float behind = 0.0F;
    float ahead = 0.0F;
    float bow = 0.0F;
    float load = 0.0F;

    static auto of(const metal::texture2d_array<float, metal::access::read> strokes, const uint2 cell) -> Paint_stroke {
        const float4 placed = strokes.read(cell, 0U);
        const float4 drawn = strokes.read(cell, 1U);
        return {placed.xy, placed.z, placed.w, drawn.x, drawn.y, drawn.z, drawn.w};
    }

    auto stands() const -> bool { return order > 0.0F; }

    auto along() const -> float2 { return bearing(heading); }

    auto at(const float distance) const -> float2 {
        const float2 axis = along();
        return center + distance * axis + 0.5F * bow * distance * distance * float2(-axis.y, axis.x);
    }

    auto place(const float2 point) const -> float2 {
        const float2 axis = along();
        const float distance = metal::dot(point - center, axis);
        return float2(distance, wedge(axis, point - center) - 0.5F * bow * distance * distance);
    }
};

struct Paint_mark {
    float along MEANING("Place on the axis its furrows are counted from");
    float begun MEANING("Distance from where it begins");
    float left MEANING("Distance to where it ends");
    float across;
    float pressure;
    float cover;
    float load;
    float2 heading;
    float bow;
    uint key;
};

struct Paint_layer {
    Painted paint;
    Band_spectrum ground MEANING("Reflectance as the light within the paint meets it");
};

// --- [WATER]

struct Paint_exchange {
    Paint_film floating;
    float water;
    float running;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLANES]

template <typename Texture>
inline auto paint_planes(const Texture painting) -> uint {
    return (painting.get_array_size() - 1U) / 2U;
}

inline auto painted_at(const metal::texture2d_array<float, metal::access::read> painting, const uint2 at) -> Painted {
    const uint planes = paint_planes(painting);
    const float4 sheet = painting.read(at, 2U * planes);
    return {
        Paint_film::of(planes, [&](const uint plane) { return painting.read(at, plane); }),
        Paint_film::of(planes, [&](const uint plane) { return painting.read(at, planes + plane); }),
        sheet.x,
        sheet.y,
        sheet.z,
        sheet.w
    };
}

inline auto write_painted(const metal::texture2d_array<float, metal::access::write> output, const Painted paint, const uint2 at) -> void {
    const uint planes = paint_planes(output);
    each(Steps<imaging_paint_limit_planes>(planes), [&](const uint plane) {
        output.write(paint.floating.planes[plane], at, plane);
        output.write(paint.settled.planes[plane], at, planes + plane);
    });
    output.write(float4(paint.height, paint.water, paint.wet, paint.roughness), at, 2U * planes);
}

inline auto paint_ground(const metal::texture2d_array<float, metal::access::read> ground, const uint2 at) -> Band_spectrum { return {ground.read(at, 0U), ground.read(at, 1U)}; }

inline auto write_ground(const metal::texture2d_array<float, metal::access::write> output, const Band_spectrum seen, const uint2 at) -> void {
    output.write(seen.shorter, at, 0U);
    output.write(seen.longer, at, 1U);
}

// --- [COLOR]

inline auto paint_mix(const constant float (&mix)[imaging_paint_limit_pigments], const uint planes) -> Paint_film {
    return Paint_film::of(planes, [&](const uint plane) { return lanes_of<4, float>([&](const int lane) { return mix[4U * plane + uint(lane)]; }); });
}

template <typename Mixtures>
inline auto paint_matching(const Mixtures mixtures, const float3 color, const uint planes) -> Paint_film {
    const float3 at = metal::sqrt(metal::saturate(color)) * float(imaging_paint_table_side - 1U);
    const uint3 low = uint3(metal::min(metal::floor(at), float(imaging_paint_table_side - 2U)));
    return Paint_film::of(planes, [&](const uint plane) {
        return tetrahedral(at - float3(low), [&](const uint3 step) { return mixtures.read(uint2(low.x + step.x + imaging_paint_table_side * (low.y + step.y), low.z + step.z), plane); });
    });
}

// --- [TOOTH]

inline auto paint_prominence(const metal::texture2d_array<float, metal::access::read> painting, const uint2 at, const float pixel, const float surroundings) -> float {
    constexpr uint taps = 8U;
    const uint sheet = painting.get_array_size() - 1U;
    const int2 farthest = int2(texture_extent(painting)) - 1;
    const float reach = metal::max(surroundings / pixel, 1.0F);
    const float around = fold(Steps<taps>(), 0.0F, [&](const uint tap, const float held) {
        const int2 place = metal::clamp(int2(at) + int2(metal::rint(reach * fibonacci_point(tap, taps).disc())), int2(0), farthest);
        return held + painting.read(uint2(place), sheet).x / float(taps);
    });
    return painting.read(at, sheet).x - around;
}

inline auto paint_column(const float prominence, const float water) -> float {
    const float around = water + metal::abs(prominence);
    return 1.0F - safe_div(prominence * water, around * around);
}

inline auto paint_grained(const Paints paints, const metal::texture2d_array<float, metal::access::read> painting, const uint2 at, const float cell, const float water, const float drying)
    -> Paint_film {
    const float resolved = 1.0F - metal::smoothstep(grain_surroundings, 2.0F * grain_surroundings, cell);
    const float gathered = resolved > 0.0F ? resolved * (paint_column(paint_prominence(painting, at, cell, grain_surroundings), water) - 1.0F) : 0.0F;
    return paints.traveling(drying).mapped([&](const uint, const float4 carried) { return 1.0F + gathered * (1.0F - carried); });
}

inline auto paint_contact(const float prominence, const float reach) -> float {
    const float softness = 5.0F + 0.25F * reach;
    return metal::smoothstep(-softness, softness, prominence + reach);
}

// --- [WATER]

inline auto in_series(const float first, const float middle, const float last) -> float {
    return metal::min(first, metal::min(middle, last)) > 0.0F ? 2.0F / (0.5F / first + 1.0F / middle + 0.5F / last) : 0.0F;
}

inline auto paint_mingling(const float spreading, const float reach) -> float {
    const float share = 0.5F * spreading / reach;
    return metal::saturate(share * share);
}

inline auto quarter_place(const uint2 at, const uint index) -> uint2 { return 2U * at + uint2(index % 2U, index / 2U); }

inline auto quartered(const metal::texture2d_array<float, metal::access::read> finer, const uint2 at, const uint plane) -> float4 {
    const uint2 extent = texture_extent(finer);
    return 0.25F * fold(Steps<4U>(), float4(0.0F), [&](const uint index, const float4 total) {
        const uint2 place = quarter_place(at, index);
        return metal::all(place < extent) ? total + finer.read(place, plane) : total;
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PAINT]

[[kernel]] void imaging_paint_optics(metal::texture2d<float, metal::access::write> output [[texture(0)]], const constant imaging_paint_palette& palette [[buffer(0)]]) {
    const uint2 at = grid_position();
    const auto optics = [&](const uint index) {
        const imaging_paint_pigment paint = palette.pigments[index];
        const float grind = paint.body.grain > 0.0F ? metal::clamp(metal::log2(paint.grain / paint.body.grain), -8.0F, 8.0F) : 0.0F;
        const metal_colorant colorant{paint.body, 1.0F, grind};
        return Pigment::from(colorant, palette.binder, paint.share) * (1.0F / micrometers);
    };
    const auto behavior = [&](const uint index) {
        const imaging_paint_pigment paint = palette.pigments[index];
        const float radius = 0.5F * paint.grain;
        const float sinking = (paint.density - 1000.0F) * (water_weight / 1000.0F) * radius * radius * (2.0F / (9.0F * water_viscosity * micrometers));
        const auto unit = [&] {
            const Pigment body = optics(index);
            return float(2U * imaging_paint_table_columns) / metal::max((body.absorption + body.scattering).total(), FLT_MIN);
        };
        const metal::array<float, imaging_paint_table_columns> columns{{sinking, 1.0F - paint.staining, 1.0F / paint.share, unit()}};
        return columns[at.x];
    };
    const auto lanes = [&] {
        const uint first = 4U * (at.y - imaging_paint_limit_pigments);
        return lanes_of<4, float>([&](const int lane) { return first + uint(lane) < palette.count ? behavior(first + uint(lane)) : 0.0F; });
    };
    const auto finish = [&] {
        const metal::array<float, imaging_paint_table_columns> columns{{palette.binder, palette.body, palette.roughness, 0.0F}};
        return float4(columns[at.x]);
    };
    const auto bands = [&] {
        const Pigment body = optics(at.y);
        const metal::array<float4, imaging_paint_table_columns> columns{{body.absorption.shorter, body.absorption.longer, body.scattering.shorter, body.scattering.longer}};
        return columns[at.x];
    };
    output.write(at.y >= imaging_paint_limit_pigments + imaging_paint_limit_planes ? finish() : at.y >= imaging_paint_limit_pigments ? lanes() : at.y < palette.count ? bands() : float4(0.0F), at);
}

[[kernel]] void imaging_paint_mixtures(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> table [[texture(1)]],
    const constant imaging_paint_palette& palette [[buffer(0)]],
    const constant imaging_paint_sheet& sheet [[buffer(1)]]) {
    constexpr uint rounds = 24U;
    constexpr float nudge = 0x1p-6F;
    constexpr float stiffness = 1.0e-4F;
    constexpr float stride = 0.7F;
    const uint2 at = grid_position();
    const uint planes = output.get_array_size();
    const uint count = metal::min(palette.count, 4U * planes);
    const Paints paints{table, planes};
    const Paint_film unit = paints.unit();
    const float body = palette.body;
    const float binder = palette.binder;
    const Band_spectrum ground = paints.within(Band_spectrum::reflecting(float3(sheet.color)));
    const auto poured = [&](const Paint_film parts) { return body > 0.0F ? parts * safe_div(body, parts.total()) : parts * unit; };
    const auto seen = [&](const Paint_film parts) { return rgb_to_oklab(paints.seen(paints.film(poured(parts)).over(ground), binder).color()); };
    const float3 coded = float3(uint3(at.x % imaging_paint_table_side, at.x / imaging_paint_table_side, at.y)) / float(imaging_paint_table_side - 1U);
    const float3 goal = rgb_to_oklab(coded * coded * (body > 0.0F ? float3(1.0F) : float3(sheet.color)));

    const auto improved = [&](const uint, const Paint_film held) {
        const float3 current = seen(held);
        const auto rate = [&](const uint index) {
            const auto raised = [&] {
                Paint_film next = held;
                next.planes[index / 4U][index % 4U] += nudge;
                return (seen(next) - current) / nudge;
            };
            return index < count ? raised() : float3(0.0F);
        };
        const metal::array<metal::float4x3, imaging_paint_limit_planes> rates{{{rate(0U), rate(1U), rate(2U), rate(3U)}, {rate(4U), rate(5U), rate(6U), rate(7U)}}};
        const float3 wanted = goal - current;
        const Paint_film open = held.mapped([&](const uint plane, const float4 parts) { return metal::select(float4(1.0F), float4(0.0F), parts <= 0.0F && wanted * rates[plane] < 0.0F); });
        const auto weighed = [&](const uint plane) {
            const metal::float4x3 rows = rates[plane];
            const float4 share = open.planes[plane];
            return metal::float4x3(rows[0] * share.x, rows[1] * share.y, rows[2] * share.z, rows[3] * share.w) * metal::transpose(rows);
        };
        const metal::float3x3 normal = weighed(0U) + weighed(1U) + metal::float3x3(stiffness);
        const metal::float3x3 cofactors(metal::cross(normal[1], normal[2]), metal::cross(normal[2], normal[0]), metal::cross(normal[0], normal[1]));
        const float3 correction = metal::transpose(cofactors) * wanted / metal::dot(normal[0], cofactors[0]);
        const Paint_film next = held.mapped([&](const uint plane, const float4 parts) { return metal::max(parts + stride * open.planes[plane] * (correction * rates[plane]), 0.0F); });
        return body > 0.0F ? next * safe_div(1.0F, next.total()) : next;
    };
    const Paint_film even = unit.mapped([&](const uint, const float4 pigment) { return metal::select(float4(0.0F), float4(1.0F / float(count)), pigment > 0.0F); });
    const Paint_film mixture = poured(fold(Steps<rounds>(), body > 0.0F ? even : Paint_film{}, improved));
    each(Steps<imaging_paint_limit_planes>(planes), [&](const uint plane) { output.write(mixture.planes[plane], at, plane); });
}

// --- [SHEET]

[[kernel]] void imaging_paint_prepare(metal::texture2d_array<float, metal::access::write> painting [[texture(0)]],
    metal::texture2d_array<float, metal::access::write> ground [[texture(1)]],
    metal::texture2d<float> relief [[texture(2)]],
    metal::texture2d<float, metal::access::read> table [[texture(3)]],
    const constant imaging_paint_sheet& sheet [[buffer(0)]]) {
    constexpr metal::sampler whole(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);
    const uint2 at = grid_position();
    const float2 extent = float2(texture_extent(painting));
    const paper_tooth tooth = sheet.tooth;
    const auto measured = [&] {
        const float2 texels = float2(texture_extent(relief)) / extent;
        return relief.sample(whole, shading::sample_position(at) / extent, metal::level(metal::log2(metal::max3(texels.x, texels.y, 1.0F)))).r;
    };
    const auto grown = [&] {
        const metal::float2x2 along = sheet.pixel * rotation(-sheet.grain);
        return tooth(along * pixel_offset(at, extent), along, relief).seen.value;
    };
    const float height = metal::is_null_texture(relief) || tooth.pictured() ? grown() : measured();
    write_painted(painting, Painted{{}, {}, micrometers * height, 0.0F, 0.0F, Paints{table, 0U}.stated(2U)}, at);
    write_ground(ground, Band_spectrum::reflecting(float3(sheet.color)), at);
}

// --- [WASH]

[[kernel]] void imaging_paint_lay(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> passages [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(2)]],
    metal::texture2d<float, metal::access::read> drawing [[texture(3)]],
    metal::texture2d<float, metal::access::read> picture [[texture(4)]],
    metal::texture2d_array<float, metal::access::read> mixtures [[texture(5)]],
    metal::texture2d<float, metal::access::read> table [[texture(6)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(7)]],
    metal::texture2d<float, metal::access::read> numbers [[texture(8)]],
    metal::texture2d<float, metal::access::read> outlines [[texture(9)]],
    const constant imaging_paint_wash& wash [[buffer(0)]],
    const constant imaging_paint_sheet& sheet [[buffer(1)]],
    const constant imaging_paint_water& liquid [[buffer(2)]]) {
    struct Asked {
        Paint_film pigment;
        float water;
        float cover;
    };

    const uint2 at = grid_position();
    const uint2 extent = texture_extent(painting);
    const uint planes = paint_planes(output);
    const Paints paints{table, planes};
    const float depth = micrometers * wash.water;
    const bool drawn = !metal::is_null_texture(drawing);
    const bool pictured = !drawn && !metal::is_null_texture(picture);
    const float laying = float(metal::any(float4(wash.water, wash.strength, wash.stirring, wash.blotting) > 0.0F));
    const Paint_film mix = paint_mix(wash.mix, planes) * wash.strength;
    const auto asked = [&](const uint2 place) -> Asked {
        const auto followed = [&] {
            const float4 left = drawing.read(place);
            return Asked{mix * left.x, metal::min(left.y, depth), left.w * laying};
        };
        const auto matched = [&] {
            const float4 color = unpremultiply(picture.read(place));
            const Paint_film film = paint_matching(mixtures, color.rgb, planes);
            const float cover = film.total() > wash.bare ? metal::saturate(color.a) * laying : 0.0F;
            return Asked{film * (cover * wash.strength), depth * cover, cover};
        };
        return drawn ? followed() : pictured ? matched() : Asked{mix, depth, laying};
    };
    const auto pooled = [&] {
        const float2 point = shading::sample_position(at) * sheet.pixel;
        return metal::max(1.0F + 0.5F * wash.unevenness * gradient_noise(point / wash.pooling, wash.seed), 0.0F);
    };

    const Painted before = painted_at(painting, at);
    const Asked own = asked(at);
    const float poured = own.water * (wash.unevenness > 0.0F ? pooled() : 1.0F);
    const float prominence = paint_prominence(painting, at, sheet.pixel, wash_surroundings);
    const bool met = drawn && poured <= 0.0F;
    const float touched = met ? 1.0F : paint_contact(prominence, 2.0F * poured);
    const float caught = touched * paint_column(prominence, poured);
    const Paint_film loose = paints.loose();
    const Paint_film carried = own.pigment * loose;
    const Paint_film stain = (own.pigment - carried) * touched;
    const Paint_film laid = carried * paint_grained(paints, painting, at, sheet.pixel, poured, liquid.drying) * caught;
    const bool dry = before.water < driest;
    const float kept = 1.0F - wash.blotting * own.cover;
    const Paint_film resting = dry ? before.settled + before.floating : before.settled;
    const Paint_film stirred = resting * loose * (wash.stirring * own.cover);
    const Paint_film floating = ((dry ? Paint_film{} : before.floating) + stirred) * kept + laid;
    const Paint_film settled = resting - stirred + stain;
    const float water = (dry ? 0.0F : before.water) * kept + poured * caught;
    const bool runs = water >= driest;
    write_painted(output,
        Painted{
            runs ? floating : Paint_film{},
            runs ? settled : settled + floating,
            before.height,
            water,
            runs ? metal::max(dry ? 0.0F : before.wet, metal::min(own.cover * caught, 1.0F)) : 0.0F,
            before.roughness
        },
        at);

    const float bleeding = 0.5F * (1.0F - sheet.sizing);
    const auto labeled = same_chart(labels, at);
    const auto numbered = same_chart(numbers, at);
    const auto joined = [&](const uint2 beside) {
        const float2 size = float2(extent);
        return labeled(beside) && numbered(beside) && !Outline_marks{outlines}.between(shading::sample_position(at) / size, shading::sample_position(beside) / size);
    };
    const auto wetted = [](const float water, const float wet, const float cover) { return metal::max(water < driest ? 0.0F : wet, cover); };
    const float wet = wetted(before.water, before.wet, own.cover);
    const auto passage = [&](const uint2 step) -> float2 {
        const uint2 beside = at + step;
        const bool inside = metal::all(beside < extent);
        const auto open = [&] {
            const Asked other = asked(beside);
            const float4 there = painting.read(beside, painting.get_array_size() - 1U);
            const float across = wetted(there.y, there.z, other.cover);
            const auto continuing = [&] {
                const Paint_film change = own.pigment - other.pigment;
                const float difference = metal::length(change.planes[0]) + metal::length(change.planes[1]);
                const float least = wash.ending * (wash.bare + 0.05F + 0.5F * (own.pigment.total() + other.pigment.total()));
                return least * least / (least * least + difference * difference);
            };
            const float share = pictured ? continuing() : 1.0F;
            return float2(metal::max(metal::min(wet, across) * share, bleeding), float(share < 0.5F));
        };
        return inside && joined(beside) ? open() : float2(0.0F, float(inside));
    };
    const float2 right = passage(uint2(1U, 0U));
    const float2 down = passage(uint2(0U, 1U));
    const float edge = wet > 0.0F ? metal::max(right.y, down.y) : 1.0F;
    write_bound(passages, float4(right.x, down.x, edge, metal::max(wet, bleeding)), at);
}

[[kernel]] void imaging_paint_rim(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> passages [[texture(1)]],
    const device packed_ushort2* storage [[buffer(0)]],
    const constant imaging_distance_transform& transform [[buffer(1)]],
    const constant imaging_paint_water& liquid [[buffer(2)]],
    const constant imaging_paint_sheet& sheet [[buffer(3)]]) {
    const uint2 at = grid_position();
    const float4 bed = passages.read(at);
    const int2 edge = Nearest_sites{storage, texture_extent(passages), transform}(at, 0U);
    const auto gathered = [&] {
        const float stated = metal::max(liquid.rim_width, 1.0e-5F);
        const float width = metal::max(stated, 2.0F * sheet.pixel);
        const float inside = (metal::max(metal::distance(float2(at), float2(edge)), 1.0F) - 0.5F) * sheet.pixel / width;
        const float uneven = 2.0F * liquid.straying;
        const float strayed = gradient_noise(shading::sample_position(at) * sheet.pixel / (10.0F * stated), liquid.seed);
        return liquid.rim * sheet.sizing * stated / width * metal::exp2(-4.0F * (inside - 0.5F) * (inside - 0.5F)) * metal::exp(uneven * (strayed - 0.5F * uneven));
    };
    output.write(float4(bed.xy, edge.x >= 0 && bed.w > 0.0F ? gathered() : 0.0F, bed.w), at);
}

// --- [SCALES]

[[kernel]] void imaging_paint_halve(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> passages [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(2)]],
    metal::texture2d<float, metal::access::read> finer [[texture(3)]]) {
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(finer);
    const uint sheet = output.get_array_size() - 1U;
    const auto held = [&](const uint2 place) { return metal::all(place < extent) ? finer.read(place) : float4(0.0F); };
    each(Steps<2U * imaging_paint_limit_planes>(sheet), [&](const uint plane) { output.write(quartered(painting, at, plane), at, plane); });
    const uint2 present = metal::min(extent - 2U * at, uint2(2U));
    const float4 surface = quartered(painting, at, sheet);
    output.write(float4(surface.x * 4.0F / float(present.x * present.y), surface.yzw), at, sheet);
    const float capacity = fold(Steps<4U>(), 0.0F, [&](const uint index, const float total) { return total + 0.25F * held(quarter_place(at, index)).w; });
    const auto passage = [&](const uint axis) {
        const uint2 along = axis == 0U ? uint2(1U, 0U) : uint2(0U, 1U);
        const auto row = [&](const uint side) {
            const uint2 first = 2U * at + side * along.yx;
            const float4 start = held(first);
            const float before = start.w > 0.0F ? start[axis] : 1.0F;
            const float after = held(first + 3U * along).w > 0.0F ? held(first + 2U * along)[axis] : 1.0F;
            return in_series(before, held(first + along)[axis], after);
        };
        return 0.5F * (row(0U) + row(1U));
    };
    passages.write(float4(passage(0U), passage(1U), 0.0F, capacity), at);
}

[[kernel]] void imaging_paint_run(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(1)]],
    metal::texture2d<float, metal::access::read> passages [[texture(2)]],
    metal::texture2d<float, metal::access::read> table [[texture(3)]],
    metal::texture2d<float> air [[texture(4)]],
    const constant imaging_paint_water& liquid [[buffer(0)]],
    const constant imaging_paint_round& pass [[buffer(1)]]) {
    constexpr metal::sampler stretched(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 at = grid_position();
    const int2 here(at);
    const int2 extent = int2(texture_extent(passages));
    const uint sheet = painting.get_array_size() - 1U;
    const Painted held = painted_at(painting, at);
    const float4 bed = passages.read(at);
    const float own_depth = safe_div(held.water, bed.w);
    const float reach = pass.cell * float(pass.stride);
    const float2 downhill = bearing(liquid.fall) * (metal::tan(liquid.tilt) * reach * micrometers);
    const float levelling = water_weight / (3.0F * liquid.viscosity) * pass.seconds / (reach * reach);
    const float mingling = most_exchange * paint_mingling(liquid.spreading, reach);
    const auto blown = [&] {
        const float2 wind = air.sample(stretched, shading::sample_position(at) / float2(extent)).rg;
        return wind * (air_drag * metal::length(wind) * pass.seconds / (2.0F * liquid.viscosity * reach * micrometers));
    };
    const float2 drift = metal::is_null_texture(air) ? float2(0.0F) : blown();

    const Paint_exchange exchanged = fold(Steps<4U>(), Paint_exchange{{}, 0.0F, 0.0F}, [&](const uint side, const Paint_exchange sum) {
        const uint axis = side & 1U;
        const int ahead = int(side & 2U) - 1;
        const int2 along = axis == 0U ? int2(1, 0) : int2(0, 1);
        const int2 beside = here + ahead * int(pass.stride) * along;
        const int2 owner = ahead > 0 ? here : beside;
        const auto narrowest = [&] {
            return fold(Steps<widest_stride>(pass.stride), 1.0F, [&](const uint cell, const float open) { return metal::min(open, passages.read(uint2(owner + int(cell) * along))[axis]); });
        };
        const float passage = metal::all(beside >= 0 && beside < extent) ? narrowest() : 0.0F;
        const auto exchange = [&] {
            const float4 surface = painting.read(uint2(beside), sheet);
            const float other_depth = safe_div(surface.y, passages.read(uint2(beside)).w);
            const float draw = unit_draws(int4(owner, int(axis), int(pass.scale)), liquid.seed).x;
            const float open = passage * metal::mix(1.0F, draw, liquid.straying);
            const float drop = own_depth + held.height - other_depth - surface.x + float(ahead) * downhill[axis];
            const float pushed = float(ahead) * drift[axis];
            const float source = drop > 0.0F ? own_depth : other_depth;
            const float thickness = source / micrometers;
            const float mobility = metal::min(levelling * thickness * thickness * thickness, most_exchange);
            const float2 water(held.water, surface.y);
            const float flow = metal::clamp(open * (mobility * drop + pushed * source * source), -0.25F * water.y, 0.25F * water.x);
            const float2 carried = metal::max(float2(flow, -flow), 0.0F);
            const float2 room = 0.25F * water - carried;
            const float mixed = metal::min(open * mingling * metal::min(water.x, water.y), metal::min(room.x, room.y));
            const float2 share = safe_div(carried + mixed, water);
            const Paint_film change =
                held.floating.mapped([&](const uint plane, const float4 own) { return plane < paint_planes(painting) ? share.y * painting.read(uint2(beside), plane) - share.x * own : float4(0.0F); });
            return Paint_exchange{sum.floating + change, sum.water - flow, sum.running + safe_div(carried.x + carried.y, metal::max(water.x, water.y))};
        };
        return passage > 0.0F ? exchange() : sum;
    });

    const float moved = metal::max(held.water + exchanged.water, 0.0F);
    const float water = pass.kept > 0.0F ? moved - metal::min(100.0F / liquid.drying * pass.seconds * bed.w, moved * (1.0F - pass.kept)) : 0.0F;
    const Paints paints{table, paint_planes(painting)};
    const float fallen = safe_div(pass.seconds * (water_viscosity / liquid.viscosity) * bed.w, moved);
    const Paint_film settling = paints.sinking().mapped([&](const uint, const float4 sinking) { return water > 0.0F ? -expm1(-fallen * sinking) : float4(1.0F); });
    const Paint_film floating = (held.floating + exchanged.floating).mapped([](const uint, const float4 pigment) { return metal::max(pigment, 0.0F); });
    const Paint_film staying = settling.mapped([](const uint, const float4 share) { return 1.0F - share; });
    const Paint_film liftable = ((held.settled + floating) * paints.loose() - floating).mapped([](const uint, const float4 pigment) { return metal::max(pigment, 0.0F); });
    const Paint_film lifted = liftable * staying * metal::saturate(exchanged.running);
    const Paint_film settled = held.settled + floating * settling - lifted;
    const Paint_film rim = settled * paints.loose() * paints.traveling(liquid.drying) * (pass.kept > 0.0F ? 0.0F : bed.z);
    write_painted(output, Painted{floating * staying + lifted, settled + rim, held.height, water, held.wet, held.roughness}, at);
}

[[kernel]] void imaging_paint_refine(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(1)]],
    metal::texture2d<float, metal::access::read> passages [[texture(2)]],
    metal::texture2d_array<float> before [[texture(3)]],
    metal::texture2d_array<float> after [[texture(4)]],
    metal::texture2d<float> wider [[texture(5)]],
    metal::texture2d<float, metal::access::read> table [[texture(6)]],
    const constant imaging_paint_water& liquid [[buffer(0)]],
    const constant float& cell [[buffer(1)]]) {
    const uint2 at = grid_position();
    const float2 place = 0.5F * shading::sample_position(at);
    const uint planes = paint_planes(painting);
    const uint sheet = 2U * planes;
    const Painted held = painted_at(painting, at);
    const float room = safe_div(passages.read(at).w, wider.sample(halved_texels, place).w);
    const float mingled = paint_mingling(liquid.spreading, 2.0F * cell);
    const auto carried = [&](const float4 fine, const uint plane, const float4 gathering) {
        const float4 start = before.sample(halved_texels, place, plane);
        const float4 end = after.sample(halved_texels, place, plane);
        return fine * metal::min(safe_div(end, start, float4(1.0F)), 1.0F) + metal::max(end - start, 0.0F) * gathering;
    };
    const auto followed = [&](const float4 fine, const float4 around) {
        const float4 share = safe_div(fine, around);
        return metal::mix(float4(room), metal::min(share, 2.0F), metal::smoothstep(float4(0.0F), float4(0.5F), share));
    };
    const float4 column = followed(float4(held.water), float4(before.sample(halved_texels, place, sheet).y));
    const Paint_film grained = paint_grained(Paints{table, planes}, painting, at, cell, held.water, liquid.drying);
    const auto settling = [&](const uint plane) { return metal::mix(followed(held.floating.planes[plane], before.sample(halved_texels, place, plane)), column * grained.planes[plane], mingled); };
    write_painted(output,
        Painted{
            Paint_film::of(planes, [&](const uint plane) { return carried(held.floating.planes[plane], plane, float4(room)); }),
            Paint_film::of(planes, [&](const uint plane) { return carried(held.settled.planes[plane], planes + plane, settling(plane)); }),
            held.height,
            carried(float4(0.0F, held.water, 0.0F, 0.0F), sheet, float4(room)).y,
            held.wet,
            held.roughness
        },
        at);
}

[[kernel]] void imaging_paint_weigh(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> refined [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> coarse [[texture(2)]]) {
    const uint2 at = grid_position();
    each(Steps<2U * imaging_paint_limit_planes + 1U>(output.get_array_size()),
        [&](const uint plane) { output.write(metal::clamp(safe_div(coarse.read(at, plane), quartered(refined, at, plane), float4(1.0F)), 0.5F, 2.0F), at, plane); });
}

[[kernel]] void imaging_paint_balance(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> refined [[texture(1)]],
    metal::texture2d_array<float> shares [[texture(2)]]) {
    const uint2 at = grid_position();
    const float2 place = 0.5F * shading::sample_position(at);
    const uint planes = paint_planes(refined);
    const Painted held = painted_at(refined, at);
    const auto share = [&](const uint plane) { return shares.sample(halved_texels, place, plane); };
    const auto balanced = [&](const Paint_film film, const uint first) { return Paint_film::of(planes, [&](const uint plane) { return film.planes[plane] * share(first + plane); }); };
    write_painted(output, Painted{balanced(held.floating, 0U), balanced(held.settled, planes), held.height, held.water * share(2U * planes).y, held.wet, held.roughness}, at);
}

// --- [BRUSH]

[[kernel]] void imaging_paint_place(metal::texture2d_array<float, metal::access::write> strokes [[texture(0)]],
    metal::texture2d<float> picture [[texture(1)]],
    metal::texture2d<float> form [[texture(2)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(3)]],
    metal::texture2d_array<float, metal::access::read> ground [[texture(4)]],
    metal::texture2d_array<float, metal::access::read> mixtures [[texture(5)]],
    metal::texture2d<float, metal::access::read> table [[texture(6)]],
    metal::texture2d<float, metal::access::read> outlines [[texture(7)]],
    metal::texture2d<float> motion [[texture(8)]],
    metal::texture2d_array<float, metal::access::read> before [[texture(9)]],
    const constant imaging_paint_brush& brush [[buffer(0)]],
    const constant imaging_paint_sheet& sheet [[buffer(1)]],
    const constant motion_field& stored [[buffer(2)]],
    const constant float& side [[buffer(3)]],
    const constant float& interval [[buffer(4)]]) {
    struct Arrival {
        Paint_stroke stroke;
        uint2 from;
        bool crowded;
    };

    struct Loaded {
        Paint_stroke stroke;
        metal::array<Paint_film, stroke_colors> colors;
    };

    constexpr metal::sampler smooth(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position();
    const int2 cell = int2(position) - int(imaging_paint_limit_margin);
    const float2 corner = float2(cell) * side;
    const Paints paints{table, mixtures.get_array_size()};
    const float2 size = float2(texture_extent(painting));
    const float2 extent = size * sheet.pixel;
    const float reach = 0.5F * brush.width;
    const auto pixel = [&](const float2 place) { return metal::clamp(place / sheet.pixel, float2(0.5F), size - 0.5F); };

    const motion_field field = stored;
    const auto movement = shading::Motion_reader::over(motion, field, size);
    const float elapsed = field.span < 0.0F ? -field.span : interval;
    const float held_before = metal::is_null_texture(before) ? 0.0F : metal::abs(before.read(position, 0U).w);
    const float4 draws = unit_draws(cell, branch(brush.seed, as_type<uint>(held_before)));
    const float2 spot = corner + draws.xy * side;
    const auto arrived = [&] {
        const float2 middle = corner + 0.5F * side;
        const int2 source = int2(metal::floor((middle + sheet.pixel * movement(pixel(middle), -elapsed).offset) / side)) + int(imaging_paint_limit_margin);
        const auto now = [&](const float2 place) { return movement(pixel(place), elapsed, -elapsed); };
        return fold(Steps<25U>(), Arrival{Paint_stroke{}, position, false}, [&](const uint index, const Arrival held) {
            const int2 from = source + int2(uint2(index % 5U, index / 5U)) - 2;
            const auto carried = [&] {
                const Paint_stroke old = Paint_stroke::of(before, uint2(from));
                const shading::Motion moved = now(old.center);
                const float2 center = old.center + sheet.pixel * moved.offset;
                const bool crowded = held.crowded || metal::distance(center, spot) < M_SQRT2_F * side;
                const bool enters = metal::all(int2(metal::floor(center / side)) == cell) && (!held.stroke.stands() || old.order < held.stroke.order);
                const auto turned = [&] {
                    const float2 tip = old.center + reach * old.along();
                    const float2 way = tip + sheet.pixel * now(tip).offset - center;
                    return Arrival{with<&Paint_stroke::center, &Paint_stroke::heading>(old, center, metal::precise::atan2(way.y, way.x)), uint2(from), crowded};
                };
                return moved.confidence <= 0.5F ? held : enters ? turned() : Arrival{held.stroke, held.from, crowded};
            };
            const bool stood = metal::all(from >= 0 && from < int2(texture_extent(before))) && before.read(uint2(from), 0U).w > 0.0F;
            return stood ? carried() : held;
        });
    };
    const bool continues = held_before > 0.0F && !movement.cut(pixel(corner + 0.5F * side), -elapsed);
    const Arrival arrival = continues ? arrived() : Arrival{Paint_stroke{}, position, false};
    const bool fresh = !arrival.stroke.stands();
    const bool opens = metal::all((cell & 1) == 0) && !arrival.crowded;
    const float order = opens ? draws.z : -(held_before > 0.0F ? held_before : draws.z);
    const Paint_stroke found = fresh ? with<&Paint_stroke::center, &Paint_stroke::order>(Paint_stroke{}, spot, order) : arrival.stroke;

    const auto loaded = [&] {
        const uint key = as_type<uint>(found.order);
        const float share = continues && elapsed > 0.0F ? -expm1(-elapsed / stroke_settling) : 1.0F;
        const float turned = fresh ? 1.0F : share;
        const float4 strays = signed_draws(pcg(uint4(key, brush.seed, 1U, 0U)));
        const float4 chances = unit_draws(key, brush.seed, 2U);
        const Outline_marks marks{outlines};
        const auto clear = [&](const float2 from, const float2 way) {
            constexpr uint parts = 8U;
            const auto open = [&](const uint part) { return !marks.between(from / extent, (from + way * (float(part + 1U) / float(parts))) / extent); };
            return float(partition_point<4U>(0U, parts, open)) / float(parts);
        };

        const auto directed = [&](const float2 place) {
            constexpr float2 clear_form(0.05F, 0.4F);
            const float2 turn = Orientation::doubled(form.sample(smooth, place / extent, metal::level(0.0F)).xyz);
            const float coherence = metal::length(turn);
            const float followed = brush.following * metal::smoothstep(clear_form.x, clear_form.y, coherence);
            return Orientation::of(metal::mix(bearing(2.0F * brush.angle), safe_div(turn, float2(coherence)), followed)).along;
        };
        const auto facing = [](const float2 way, const float2 toward) { return metal::copysign(1.0F, metal::dot(way, toward)) * way; };
        const float2 formed = rotation(brush.swing * strays.x) * directed(found.center);
        const float2 last = fresh ? metal::copysign(1.0F, chances.w - 0.5F) * formed : found.along();
        const float2 along = metal::normalize(metal::mix(last, facing(formed, last), turned));
        const float2 aside = reach * float2(-along.y, along.x);
        const float2 center = metal::clamp(found.center + (clear(found.center, aside) - clear(found.center, -aside)) * aside, corner, corner + 0.999F * side);
        const auto beside = [&](const float way) { return facing(directed(center + way * brush.width * along), along); };
        const float bow = metal::clamp(wedge(beside(-1.0F), beside(1.0F)) / (2.0F * brush.width), -0.5F / brush.width, 0.5F / brush.width);
        const Paint_stroke course = with<&Paint_stroke::center, &Paint_stroke::heading, &Paint_stroke::bow>(found, center, metal::precise::atan2(along.y, along.x), metal::mix(found.bow, bow, turned));

        const auto wanted = [&](const float2 place, const float radius) {
            const auto level = metal::level(metal::log2(metal::max(2.0F * radius / sheet.pixel, 1.0F)));
            return rgb_to_oklab(unpremultiply(picture.sample(smooth, place / extent, level)).rgb);
        };
        const auto lying = [&](const float2 place, const float radius) {
            constexpr uint taps = 5U;
            const float binder = paints.binder();
            const float3 sum = fold(Steps<taps>(), float3(0.0F), [&](const uint tap, const float3 held) {
                const uint2 at = uint2(pixel(place + radius * fibonacci_point(tap, taps).disc()));
                const Painted paint = painted_at(painting, at);
                return held + paints.over(paint.floating + paint.settled, paint_ground(ground, at), binder).color();
            });
            return rgb_to_oklab(sum / float(taps));
        };
        const auto varied = [&](const float3 color, const float3 stray) {
            const float3 variation(brush.variation);
            return float3(color.x + variation.x * stray.x, rotation(variation.z * stray.z) * color.yz * (1.0F + variation.y * stray.y));
        };
        const float3 target = wanted(center, reach);
        const float3 nearby = wanted(center + 2.0F * side * bearing(math_tau * chances.x), reach);
        const float3 first = varied(metal::mix(target, nearby, brush.dirt), strays.yzw);
        const float3 second = varied(nearby, signed_draws(pcg(uint4(key, brush.seed, 3U, 0U))).xyz);
        const float3 both = metal::mix(first, second, brush.second);
        const float missed = metal::distance(target, lying(center, reach));
        const bool holds_both = brush.second > 0.0F && metal::distance(target, both) <= missed;
        const float3 color = holds_both ? both : first;

        const auto drawn = [&](const float way) {
            constexpr uint steps = 6U;
            const float stride = brush.length * reach / float(steps);
            const auto fitting = [&](const uint index) {
                const float2 place = course.at(way * stride * float(index + 1U));
                const float3 there = wanted(place, 0.5F * reach);
                return metal::distance(there, color) <= metal::max(metal::distance(there, lying(place, 0.5F * reach)), brush.tolerance);
            };
            const uint fitted = fold(Steps<steps>(), 0U, [&](const uint index, const uint held) { return held == index && fitting(index) ? index + 1U : held; });
            const float reached = metal::max(stride * float(fitted), reach);
            return reached * clear(center, course.at(way * reached) - center);
        };
        const bool laid = missed >= brush.tolerance * (0.5F + chances.z);
        const float strokes_since = metal::floor(chances.y * float(metal::max(brush.refill, 1U)));
        const float body = paints.body();
        const auto mixture = [&](const uint index, const float3 matched) {
            const Paint_film film = paint_matching(mixtures, oklab_to_rgb(matched), paints.planes) * (body > 0.0F ? micrometers * brush.film * brush.pigment / body : 1.0F);
            const auto kept = [&] { return Paint_film::of(paints.planes, [&](const uint plane) { return before.read(arrival.from, stroke_planes + index * paints.planes + plane); }); };
            return turned < 1.0F ? kept() * (1.0F - turned) + film * turned : film;
        };
        return Loaded{
            with<&Paint_stroke::behind, &Paint_stroke::ahead, &Paint_stroke::load>(course,
                metal::mix(found.behind, laid ? drawn(-1.0F) : 0.0F, share),
                metal::mix(found.ahead, laid ? drawn(1.0F) : 0.0F, share),
                metal::exp(-strokes_since * brush.length * brush.width / brush.spending)),
            {{mixture(0U, first), holds_both ? mixture(1U, second) : Paint_film{}}}
        };
    };
    const Loaded made = found.stands() ? loaded() : Loaded{found, {}};
    strokes.write(float4(made.stroke.center, made.stroke.heading, made.stroke.order), position, 0U);
    strokes.write(float4(made.stroke.behind, made.stroke.ahead, made.stroke.bow, made.stroke.load), position, 1U);
    each(Steps<stroke_colors * imaging_paint_limit_planes>(stroke_colors * paints.planes),
        [&](const uint index) { strokes.write(made.colors[index / paints.planes].planes[index % paints.planes], position, stroke_planes + index); });
}

[[kernel]] void imaging_paint_mark(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::write> under [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(2)]],
    metal::texture2d_array<float, metal::access::read> ground [[texture(3)]],
    metal::texture2d_array<float, metal::access::read> strokes [[texture(4)]],
    metal::texture2d<float, metal::access::read> drawing [[texture(5)]],
    metal::texture2d<float, metal::access::read> contact [[texture(6)]],
    metal::texture2d<float, metal::access::read> table [[texture(7)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(8)]],
    metal::texture2d<float, metal::access::read> numbers [[texture(9)]],
    const constant imaging_paint_brush& brush [[buffer(0)]],
    const constant imaging_paint_sheet& sheet [[buffer(1)]],
    const constant float& side [[buffer(2)]]) {
    const uint2 at = grid_position();
    const uint2 last = texture_extent(painting) - 1U;
    const Paints paints{table, paint_planes(output)};
    const float2 point = shading::sample_position(at) * sheet.pixel;
    const float prominence = paint_prominence(painting, at, sheet.pixel, wash_surroundings);
    const float reach = 0.5F * brush.width;
    const float film = micrometers * brush.film;
    const auto texel_of = [&](const float2 place) { return uint2(metal::clamp(int2(metal::floor(place / sheet.pixel)), int2(0), int2(last))); };

    const auto marked = [&](const thread Paint_layer& held, const Paint_mark mark, const metal::array<Paint_film, stroke_colors> colors) -> Paint_layer {
        const float aside = mark.across * reach;
        const float hair = aside / brush.bristle;
        const float4 strays = signed_draws(pcg(uint4(as_type<uint>(int(metal::floor(hair))), brush.seed, mark.key, 0U)));
        const float resolved = frequency_clamp(sheet.pixel / brush.bristle);
        const float ridge = resolved * gradient_noise(float2(hair, mark.along / (bristle_run * brush.bristle)), branch(mark.key, 2U));
        const float inside = reach - metal::abs(aside);
        const float full = metal::saturate(mark.load);
        const float spent = (1.0F - full) * (1.0F - full);
        const float fraying = spent * brush.width * brush.streaking * 0.25F * (1.0F + strays.y) - brush.bristle * ridge;
        const float closing = metal::max(spent * reach, sheet.pixel);
        const float left = mark.left - fraying;
        const float opened = metal::smoothstep(0.0F, metal::max(0.5F * closing, sheet.pixel), mark.begun - 0.5F * fraying);
        const float ended = opened * metal::smoothstep(0.0F, closing, left);
        const float load = mark.load * (1.0F + brush.streaking * strays.x * resolved);
        const float2 pushed = metal::exp(-float2(metal::max(inside, 0.0F), metal::abs(left - closing)) / (2.0F * brush.bristle));
        const float ploughed = metal::max(1.0F + brush.furrow * ridge + metal::dot(float2(brush.bead, brush.lip * full), pushed), 0.0F);
        const float light = brush.lifting * (0.5F + 0.5F * strays.z) * resolved;
        const float pressure = mark.pressure * (1.0F - brush.rounding * mark.across * mark.across);
        const float pressed = metal::saturate((pressure - light) / (1.0F - light)) * ended;
        const float laid = film * load * pressed;
        const float give = micrometers * brush.bristle * 0.25F * pressed * (film > 0.0F ? metal::sqrt(full) : 1.0F);
        const float touching = mark.cover * metal::saturate(0.5F + inside / sheet.pixel) * float(pressed > 0.0F) * paint_contact(prominence, 2.0F * laid + give);
        const auto parted = [&] {
            constexpr float softness = 0.15F;
            constexpr float spread = 1.0F + softness * softness;
            const float streak = metal::max(0.5F * brush.parting, 1.0e-6F);
            const float seen = frequency_clamp(sheet.pixel / streak);
            const float strand = seen * gradient_noise(float2(aside / streak, mark.along / (8.0F * brush.width)), branch(mark.key, 3U));
            const float level = normal_quantile(1.0F - metal::min(brush.second, 0.999F)) * metal::sqrt(spread);
            return normal_survival((level - strand) * metal::rsqrt(spread - seen * seen));
        };
        const float second = brush.second > 0.0F && colors[1].total() > 0.0F ? parted() : 0.0F;
        const Paint_film pigment = colors[0] * (1.0F - second) + colors[1] * second;

        struct Taken {
            Paint_film pigment;
            float water;
        };

        const auto taken = [&] {
            constexpr uint taps = 4U;
            const float span = metal::min(mark.begun, 3.0F * brush.carrying);
            const float total = float(taps + 1U);
            const Taken own{held.paint.floating * (1.0F / total), held.paint.water / total};
            return fold(Steps<taps>(), own, [&](const uint tap, const Taken sum) {
                const float distance = span * (float(tap) + 0.5F) / float(taps);
                const float2 place = point - distance * mark.heading + 0.5F * mark.bow * distance * distance * float2(-mark.heading.y, mark.heading.x);
                const Painted there = painted_at(painting, texel_of(place));
                const float weight = metal::exp(-distance / brush.carrying) / total;
                return Taken{sum.pigment + there.floating * weight, sum.water + there.water * weight};
            });
        };
        const float pickup = metal::mix(brush.pickup[0], brush.pickup[1], pressed);
        const float mingling = metal::mix(brush.mingling[0], brush.mingling[1], pressed);
        const Taken carried = pickup * mingling > 0.0F ? taken() : Taken{{}, 0.0F};
        const float returned = pickup * mingling * -expm1(-metal::max(mark.begun, 0.0F) / brush.carrying) * ploughed;
        const float kept = 1.0F - pickup * touching;
        const float buried = brush.stacking * touching;
        const Paint_film above = held.paint.floating * kept;
        const Paint_film covered = (above + held.paint.settled) * buried;
        const float depth = buried > 0.0F ? paints.depth(covered) : 0.0F;
        return Paint_layer{
            Painted{
                above * (1.0F - buried) + pigment * (touching * load * pressed * ploughed) + carried.pigment * (touching * returned),
                held.paint.settled * (1.0F - buried),
                held.paint.height + metal::max(depth, buried * held.paint.water * kept),
                held.paint.water * kept * (1.0F - buried) + touching * (laid * ploughed + carried.water * returned),
                metal::max(held.paint.wet, touching),
                paints.roughness(depth, held.paint.roughness)
            },
            buried > 0.0F ? paints.film(covered).over(held.ground) : held.ground
        };
    };

    const auto followed = [&](const Paint_layer start) {
        struct Walk {
            float2 place;
            float reached;
            float stride;
        };

        constexpr float endless = 1.0e+6F;
        const float4 whole = read_or(drawing, at, float4(0.0F, 0.0F, 1.0F, 1.0F));
        const float4 place = read_or(contact, at, float4(endless, 0.0F, float(whole.w > 0.0F), 0.0F));
        const auto ending = [&] {
            return fold(Steps<12U>(), Walk{point, 0.0F, 0.25F * reach}, [&](const uint, const Walk held) {
                const float2 next = held.place + held.stride * bearing(contact.read(texel_of(held.place)).w);
                return contact.read(texel_of(next)).z > 0.0F ? Walk{next, held.reached + held.stride, held.stride} : Walk{held.place, held.reached, 0.5F * held.stride};
            }).reached;
        };
        const float4 laid = metal::is_null_texture(drawing) ? float4(0.0F, 0.0F, metal::exp(-place.x / brush.spending), float(place.z > 0.0F)) : whole;
        const auto drawn = [&] {
            const float solid = film * brush.pigment;
            const float left = metal::is_null_texture(contact) ? endless : ending();
            const Paint_mark mark{place.x, place.x + reach, left, metal::clamp(place.y, -1.0F, 1.0F), place.z, laid.w, laid.z, bearing(place.w), 0.0F, brush.seed};
            return marked(start, mark, {{paint_mix(brush.mix, paints.planes) * solid, paint_mix(brush.second_mix, paints.planes) * solid}});
        };
        return laid.w > 0.0F ? drawn() : start;
    };
    const auto painted = [&](const Paint_layer start) {
        const float farthest = float(imaging_paint_limit_reach) * side;
        const int2 first = int2(metal::floor(point / side)) + int(imaging_paint_limit_margin) - int(imaging_paint_limit_reach);
        const auto cell = [&](const uint visit) { return first + int2(uint2(visit % stroke_side, visit / stroke_side)); };
        const auto labeled = same_chart(labels, at);
        const auto numbered = same_chart(numbers, at);
        const auto crossing = fold(Steps<stroke_side * stroke_side>(), Ranking<most_marks>{}, [&](const uint visit, const thread Ranking<most_marks>& held) {
            const int2 place = cell(visit);
            const auto met = [&] {
                const Paint_stroke stroke = Paint_stroke::of(strokes, uint2(place));
                const float2 local = stroke.place(point);
                const uint2 middle = texel_of(stroke.center);
                const bool covers = local.x > -stroke.behind && local.x < stroke.ahead && metal::abs(local.y) < reach + 0.5F * sheet.pixel;
                return covers && labeled(middle) && numbered(middle) ? held.met(-stroke.order, visit) : held;
            };
            const float4 placed = metal::all(place >= 0 && place < int2(texture_extent(strokes))) ? strokes.read(uint2(place), 0U) : float4(0.0F);
            return placed.w > 0.0F && metal::distance_squared(placed.xy, point) < farthest * farthest ? met() : held;
        });
        return fold(Steps<most_marks>(), start, [&](const uint turn, const thread Paint_layer& held) {
            const uint rank = most_marks - 1U - turn;
            const auto painted_by = [&] {
                const uint2 place = uint2(cell(crossing.visit(rank)));
                const Paint_stroke stroke = Paint_stroke::of(strokes, place);
                const float2 local = stroke.place(point);
                const float across = local.y / reach;
                const float rounded = brush.rounding * reach * (1.0F - metal::sqrt(metal::saturate(1.0F - across * across)));
                const float begun = local.x + stroke.behind;
                const float load = stroke.load * metal::exp(-begun / brush.spending);
                const float2 heading = rotation(stroke.bow * local.x) * stroke.along();
                const Paint_mark mark{local.x, begun - rounded, stroke.ahead - local.x - rounded, across, 1.0F, 1.0F, load, heading, stroke.bow, as_type<uint>(stroke.order)};
                const auto color = [&](const uint index) {
                    return Paint_film::of(paints.planes, [&](const uint plane) { return strokes.read(place, stroke_planes + index * paints.planes + plane); });
                };
                return marked(held, mark, {{color(0U), color(1U)}});
            };
            return crossing.order(rank) < 0.0F ? painted_by() : held;
        });
    };

    const Paint_layer start{painted_at(painting, at), paints.within(paint_ground(ground, at))};
    const Paint_layer finished = metal::is_null_texture(strokes) ? followed(start) : painted(start);
    write_painted(output, finished.paint, at);
    write_ground(under, paints.seen(finished.ground, paints.binder()), at);
}

// --- [LAYERS]

[[kernel]] void imaging_paint_glaze(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::write> under [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(2)]],
    metal::texture2d_array<float, metal::access::read> ground [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]]) {
    const uint2 at = grid_position();
    const Paints paints{table, paint_planes(painting)};
    const Painted held = painted_at(painting, at);
    const Paint_film film = held.floating + held.settled;
    const float depth = paints.depth(film);
    write_painted(output, Painted{{}, {}, held.height + depth, 0.0F, 0.0F, paints.roughness(depth, held.roughness)}, at);
    write_ground(under, paints.over(film, paint_ground(ground, at), paints.binder()), at);
}

// --- [PICTURE]

[[kernel]] void imaging_paint_show(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> surface [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(2)]],
    metal::texture2d_array<float, metal::access::read> ground [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]],
    metal::texture2d<float, metal::access::read> picture [[texture(5)]],
    const constant Sheet_light& lamp [[buffer(0)]],
    const constant imaging_paint_sheet& sheet [[buffer(1)]]) {
    constexpr float water_index = 1.333F;
    constexpr float water_roughness = 0.05F;
    const uint2 at = grid_position();
    const uint2 last = texture_extent(painting) - 1U;
    const Paints paints{table, paint_planes(painting)};
    const auto height = [&](const uint2 place) {
        const Painted paint = painted_at(painting, place);
        return paint.height + metal::max(paints.depth(paint.floating + paint.settled), paint.water);
    };
    const Painted held = painted_at(painting, at);
    const Paint_film film = held.floating + held.settled;
    const float shining = metal::smoothstep(driest, 20.0F * driest, held.water);
    const float binder = paints.binder();
    const float3 color = paints.over(film, paint_ground(ground, at), metal::mix(binder, metal::max(binder, water_index), shining)).color();
    const uint2 before = metal::subsat(at, uint2(1U));
    const uint2 after = metal::min(at + 1U, last);
    const float2 rise(height(uint2(after.x, at.y)) - height(uint2(before.x, at.y)), height(uint2(at.x, after.y)) - height(uint2(at.x, before.y)));
    const float2 slope = rise / (micrometers * sheet.pixel * metal::max(float2(after - before), 1.0F));
    const float roughness = metal::mix(paints.roughness(paints.depth(film), held.roughness), water_roughness, shining);
    const Sheet_light light = lamp;
    const float alpha = metal::is_null_texture(picture) ? 1.0F : metal::saturate(picture.read(at).a);
    write_bound(output, float4(light(color, slope, float4(float3(dielectric_fresnel(1.0F, binder)), roughness)) * alpha, alpha), at);
    write_bound(surface, float4(height(at) / micrometers, slope, roughness), at);
}
