#include <metal_stdlib>

#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"

#include "paint.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool paint_flakes_stated [[function_constant(imaging_paint_constant_flakes)]];

namespace {

constexpr constant float micrometers = 1.0e+6F;
constexpr constant float water_viscosity = 1.0e-3F;
constexpr constant float driest = 1.0F;
constexpr constant float most_exchange = 0.2F;
constexpr constant float film_end MEANING("Share of the hanging film under which a wet film has ended") = 0.25F;
constexpr constant float wash_surroundings = 1.0e-3F;
constexpr constant float grain_surroundings = 4.0e-4F;
constexpr constant float crowding MEANING("Depth of paint whose grains lie too close to move on, over that of its dry film. Fitted to washes that grain by 15 to 25 % in scans") = 1.5F;
constexpr constant float lodging MEANING("Micrometers of the grain that stays between the fibers where it sank as often as it slides into a hollow. Fitted to how much 131 watercolors of 11 pigments "
                                         "grain, as Bruce MacEvoy rates them") = 1.5F;
constexpr constant float stroke_settling MEANING("Seconds in which a stroke of a clip turns to what the picture shows now, grows where it is new and goes where nothing needs it") = 0.25F;
constexpr constant uint stroke_planes = 2U;
constexpr constant uint stroke_side = 2U * imaging_paint_limit_reach + 1U;
constexpr constant uint stroke_colors = 2U;
constexpr constant uint most_marks MEANING("Marks painted over a point, the last ones where more cross it") = 16U;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PAINT]

struct Paint_film {
    metal::float3x4 planes = metal::float3x4(0.0F);

    auto operator[](const uint plane) const -> float4 { return planes[int(plane)]; }

    template <typename Write>
    static auto each_plane(const uint count, const Write write) -> void {
        [&]<uint... Plane>(metal::integer_sequence<uint, Plane...>) { ((Plane < count ? write(Plane) : void()), ...); }(metal::make_integer_sequence<uint, imaging_paint_limit_planes>{});
    }

    template <typename Plane>
    static auto of(const uint count, const Plane plane) -> Paint_film {
        static_assert(imaging_paint_limit_planes == 3U);
        return {metal::float3x4(plane(0U), count > 1U ? plane(1U) : float4(0.0F), count > 2U ? plane(2U) : float4(0.0F))};
    }

    static auto of(const metal::texture2d_array<float, metal::access::read> stored, const uint2 at, const uint first, const uint count) -> Paint_film {
        return of(count, [&](const uint plane) { return stored.read(at, first + plane); });
    }

    template <typename Curve>
    auto mapped(const Curve curve) const -> Paint_film {
        return of(imaging_paint_limit_planes, [&](const uint plane) { return curve(plane, (*this)[plane]); });
    }

    auto positive() const -> Paint_film {
        return mapped([](const uint, const float4 amounts) { return metal::max(amounts, 0.0F); });
    }

    auto total() const -> float { return metal::dot(planes * float3(1.0F), float4(1.0F)); }

    friend auto operator+(const Paint_film a, const Paint_film b) -> Paint_film { return {a.planes + b.planes}; }

    friend auto operator-(const Paint_film a, const Paint_film b) -> Paint_film { return {a.planes - b.planes}; }

    friend auto operator*(const Paint_film a, const Paint_film b) -> Paint_film {
        return a.mapped([&](const uint plane, const float4 amounts) { return amounts * b[plane]; });
    }

    friend auto operator*(const Paint_film a, const float amount) -> Paint_film { return {a.planes * amount}; }
};

struct Painted {
    Paint_film floating;
    Paint_film settled;
    float height;
    float water;
    float wet;
    float roughness MEANING("Of what is dry below the paint of this layer");

    static auto of(const metal::texture2d_array<float, metal::access::read> painting, const uint2 at) -> Painted;

    auto film() const -> Paint_film { return floating + settled; }

    auto dried() const -> Painted { return water < driest ? Painted{{}, film(), height, water, 0.0F, roughness} : *this; }

    auto write(const metal::texture2d_array<float, metal::access::write> output, const uint2 at) const -> void;
};

struct Paint_ground {
    Band_spectrum diffuse;
    float4 facing = float4(0.0F);
    float4 edge = float4(0.0F);
    float4 middle = float4(0.0F);

    auto color() const -> float3 { return diffuse.color() + facing.rgb; }

    auto roughness() const -> float { return metal::sqrt(metal::saturate(safe_div(edge.w, facing.w))); }

    auto grain() const -> float { return metal::sqrt(safe_div(middle.w, facing.w)); }

    auto misted(const Paint_ground other, const float share) const -> Paint_ground {
        return {mix(diffuse, other.diffuse, share), metal::mix(facing, other.facing, share), metal::mix(edge, other.edge, share), metal::mix(middle, other.middle, share)};
    }

    auto lit(const imaging_sheet_light light, const float2 slope, const float2 point, const float pixel) const -> float3 {
        const float width = roughness();
        const float diameter = grain();
        const float span = metal::max(pixel, diameter);
        const float density = safe_div(facing.w, M_PI_4_F * diameter * diameter);
        const graphics::shading::Glints glints{point, metal::float2x2(span), graphics::shading::Flakes::of(density, width)};
        const auto mirror = [&](const float cosine) {
            const float3 halfway = metal::normalize(float3(0.0F, 0.0F, 1.0F) + light.direction()) * graphics::shading::basis(float3(-slope, 1.0F));
            const float flash = glints(graphics::shading::Microfacets::rough(width).distribution(halfway), halfway, light.spread);
            const float refracted = metal::sqrt(1.0F - (1.0F - cosine * cosine) / (print_binder_index * print_binder_index));
            const float angle = 2.0F * metal::saturate((1.0F - refracted) / (1.0F - least_binder_cosine));
            return flash * metal::mix(middle.rgb, angle < 1.0F ? facing.rgb : edge.rgb, metal::abs(angle - 1.0F));
        };
        return light.ambient * facing.rgb + light.highlight(slope, width, mirror);
    }
};

struct Paints {
    metal::texture2d<float, metal::access::read> table;
    uint planes;

    auto lanes(const uint column) const -> Paint_film {
        return Paint_film::of(planes, [&](const uint plane) { return table.read(uint2(column, imaging_paint_limit_pigments + plane)); });
    }

    auto finish() const -> float4 { return table.read(uint2(0U, imaging_paint_table_rows - 1U)); }

    auto loose() const -> Paint_film { return lanes(1U); }

    auto traveling(const imaging_paint_water liquid) const -> Paint_film {
        const float fallen = liquid.drying / (micrometers * imaging_paint_drying_depth) * (water_viscosity / liquid.viscosity);
        return lanes(0U).mapped([&](const uint, const float4 sinking) { return 1.0F / (1.0F + sinking * fallen); });
    }

    auto binder() const -> float { return finish().x; }

    auto depth(const Paint_film amounts) const -> float { return (amounts * lanes(2U)).total(); }

    auto roughness(const float depth, const float below) const -> float { return metal::mix(below, finish().z, -expm1(-depth)); }

    auto film(const Paint_film amounts) const -> Pigment {
        return fold(Steps<imaging_paint_limit_pigments>(4U * planes), Pigment{0.0F, 0.0F}, [&](const uint index, const Pigment held) {
            const float amount = amounts[index / 4U][index % 4U];
            const auto added = [&] {
                const auto band = [&](const uint column) { return table.read(uint2(column, index)); };
                return held + Pigment{{band(0U), band(1U)}, {band(2U), band(3U)}} * amount;
            };
            return amount > 0.0F ? added() : held;
        });
    }

    auto within(const Paint_ground ground) const -> Paint_ground {
        const float index = binder();
        return with<&Paint_ground::diffuse>(ground, ground.diffuse.mapped([&](const float4 band) { return saunderson_internal(band, index); }));
    }

    auto seen(const Paint_ground ground, const float index) const -> Paint_ground {
        return with<&Paint_ground::diffuse>(ground, ground.diffuse.mapped([&](const float4 band) { return saunderson_external(band, index); }));
    }

    auto coated(const Paint_film amounts, const Paint_ground& ground, const float2 point = 0.0F, const float pixel = 0.0F) const -> Paint_ground;

    auto over(const Paint_film amounts, const Paint_ground& ground, const float index, const float2 point = 0.0F, const float pixel = 0.0F) const -> Paint_ground {
        return seen(coated(amounts, within(ground), point, pixel), index);
    }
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

    static auto of(const float4 placed, const float4 drawn) -> Paint_stroke { return {placed.xy, placed.z, placed.w, drawn.x, drawn.y, drawn.z, drawn.w}; }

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
    Paint_ground ground MEANING("Reflectance as the light within the paint meets it");
};

// --- [WATER]

struct Wet_paint {
    Paint_film pigment;
    float water;
    float running MEANING("Share of the water that moved") = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PAINT]

static inline auto paint_flakes() -> bool { return is_function_constant_defined(paint_flakes_stated) && paint_flakes_stated; }

template <typename Texture>
inline auto paint_planes(const Texture painting) -> uint {
    return (painting.get_array_size() - 1U) / 2U;
}

inline auto Painted::of(const metal::texture2d_array<float, metal::access::read> painting, const uint2 at) -> Painted {
    const uint planes = paint_planes(painting);
    const float4 sheet = painting.read(at, 2U * planes);
    return {Paint_film::of(painting, at, 0U, planes), Paint_film::of(painting, at, planes, planes), sheet.x, sheet.y, sheet.z, sheet.w};
}

inline auto Painted::write(const metal::texture2d_array<float, metal::access::write> output, const uint2 at) const -> void {
    const uint planes = paint_planes(output);
    Paint_film::each_plane(planes, [&](const uint plane) {
        output.write(floating[plane], at, plane);
        output.write(settled[plane], at, planes + plane);
    });
    output.write(float4(height, water, wet, roughness), at, 2U * planes);
}

inline auto Paints::coated(const Paint_film amounts, const Paint_ground& ground, const float2 point, const float pixel) const -> Paint_ground {
    struct Grains {
        float4 facing;
        float4 edge;
        float4 middle;
        float3 stopped;
    };

    const Pigment body = film(amounts);
    const auto flecked = [&] {
        const Grains grains = fold(Steps<imaging_paint_limit_pigments>(4U * planes), Grains{}, [&](const uint index, const Grains held) {
            const auto read = [&](const uint column) { return table.read(uint2(column, index)); };
            const float4 flake = read(imaging_paint_column_grains);
            const float amount = amounts[index / 4U][index % 4U] * flake.x;
            const auto added = [&] {
                const float3 facing = read(imaging_paint_column_facing).rgb;
                const float share = -expm1(-amount);
                const auto resolved = [&] {
                    const Dual<2> field = gradient_noise(index)(point / flake.y, Dual<2>::diagonal(float2(pixel / flake.y)));
                    const float covered = metal::mix(share, patches(field, share).value, frequency_clamp(pixel / flake.y));
                    return -log1p(-metal::clamp(covered, 0.0F, 1.0F - FLT_EPSILON));
                };
                const float depth = pixel > 0.0F && pixel < flake.y ? resolved() : amount;
                return Grains{
                    held.facing + depth * float4(facing, 1.0F),
                    held.edge + depth * float4(read(imaging_paint_column_edge).rgb, flake.z * flake.z),
                    held.middle + depth * float4(read(imaging_paint_column_middle).rgb, flake.y * flake.y),
                    held.stopped + depth * (flake.w > 0.0F ? metal::saturate(facing) : float3(1.0F))
                };
            };
            return amount > 0.0F ? added() : held;
        });
        const float fraction = exprel(-grains.facing.w);
        const float3 open = metal::saturate(1.0F - grains.stopped * fraction);
        const float3 through = metal::saturate(body.direct().color());
        const float visible = metal::max3(through.x, through.y, through.z);
        const float4 beneath(through * open, visible * metal::exp(-grains.facing.w));
        const float4 among = metal::sqrt(float4(through, visible)) * fraction;
        return Paint_ground{
            body.over(ground.diffuse * Band_spectrum::reflecting(open)),
            ground.facing * beneath + grains.facing * among,
            ground.edge * beneath + grains.edge * among,
            ground.middle * beneath + grains.middle * among
        };
    };
    return paint_flakes() ? flecked() : Paint_ground{body.over(ground.diffuse)};
}

// --- [GROUND]

inline auto paint_ground(const metal::texture2d_array<float, metal::access::read> ground, const uint2 at) -> Paint_ground {
    const Band_spectrum diffuse{ground.read(at, 0U), ground.read(at, 1U)};
    return paint_flakes() && ground.get_array_size() > 2U ? Paint_ground{diffuse, ground.read(at, 2U), ground.read(at, 3U), ground.read(at, 4U)} : Paint_ground{diffuse};
}

inline auto write_ground(const metal::texture2d_array<float, metal::access::write> output, const Paint_ground seen, const uint2 at) -> void {
    output.write(seen.diffuse.shorter, at, 0U);
    output.write(seen.diffuse.longer, at, 1U);
    const auto flakes = [&] {
        output.write(seen.facing, at, 2U);
        output.write(seen.edge, at, 3U);
        output.write(seen.middle, at, 4U);
    };
    paint_flakes() ? flakes() : void();
}

// --- [RUNS]

MEANING("Meters across the sheet to the middle of the run of a lane") inline auto run_middle(const constant imaging_paint_lanes& lanes, const int lane, const uint seed) -> float {
    return lanes.first.y + (float(lane) + 0.5F + 0.3F * signed_draws(hashed(int2(lane, 0), seed)).x) * lanes.lane;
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

MEANING("Height over what lies around it, and deviation of what lies there") inline auto paint_prominence(
    const metal::texture2d_array<float, metal::access::read> painting, const uint2 at, const float own, const float pixel, const float surroundings) -> float2 {
    constexpr uint taps = 8U;
    const uint sheet = painting.get_array_size() - 1U;
    const float2 farthest = float2(texture_extent(painting) - 1U);
    const float reach = metal::max(surroundings / pixel, 1.0F);
    const float2 around = fold(Steps<taps>(), float2(0.0F), [&](const uint tap, const float2 held) {
        const float2 place = float2(at) + metal::rint(reach * fibonacci_point(tap, taps).disc());
        const float rise = painting.read(uint2(metal::clamp(place, float2(0.0F), farthest)), sheet).x - own;
        return held + float2(rise, rise * rise) / float(taps);
    });
    return float2(-around.x, metal::sqrt(metal::max(around.y - around.x * around.x, 0.0F)));
}

inline auto paint_column(const float prominence, const float depth) -> float {
    const float around = depth + metal::abs(prominence);
    return 1.0F - safe_div(prominence * depth, around * around);
}

MEANING("Share of each pigment that comes to rest at a place, by the depth of the water for what travels and by that of crowded grains for what sank and slides. Fine grains stay where they "
        "sank") inline auto
paint_resting(const Paints paints, const float rise, const float cell, const Paint_film film, const float water, const float column, const imaging_paint_water liquid) -> Paint_film {
    const float resolved = 1.0F - metal::smoothstep(grain_surroundings, 2.0F * grain_surroundings, cell);
    const float sunk = metal::mix(column, paint_column(rise, metal::min(crowding * paints.depth(film), water)), resolved);
    const Paint_film sliding = paints.lanes(4U);
    return paints.traveling(liquid).mapped([&](const uint plane, const float4 carried) { return metal::mix(metal::mix(float4(1.0F), float4(sunk), sliding[plane]), float4(column), carried); });
}

inline auto paint_contact(const float prominence, const float reach) -> float {
    const float softness = 2.0F + 0.25F * metal::abs(reach);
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

template <typename Texture, typename... Plane>
inline auto quartered(const Texture finer, const uint2 at, const Plane... plane) -> float4 {
    return 0.25F * fold(Steps<4U>(), float4(0.0F), [&](const uint index, const float4 total) {
        const uint2 place = 2U * at + uint2(index % 2U, index / 2U);
        return metal::all(place < texture_extent(finer)) ? total + finer.read(place, plane...) : total;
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
        const shading_pigment_share colorant{paint.body, 1.0F, grind};
        return Pigment::from(colorant, palette.binder, paint.share) * (1.0F / micrometers);
    };
    const auto opacity = [&](const imaging_paint_pigment paint) {
        return paint_flakes() && paint.metal.cover > 0.0F ? -log1p(-metal::min(paint.metal.cover, 1.0F - FLT_EPSILON)) / paint.grain : 0.0F;
    };
    const auto behavior = [&](const uint index) {
        const imaging_paint_pigment paint = palette.pigments[index];
        const Pigment body = optics(index);
        const float radius = 0.5F * paint.grain;
        const float sinking = (paint.density - 1000.0F) * shading_standard_gravity * radius * radius * (2.0F / (9.0F * water_viscosity * micrometers));
        const float coarse = paint.grain * paint.grain;
        return metal::array<float, imaging_paint_table_columns>{
            {sinking,
                1.0F - paint.staining,
                1.0F / paint.share,
                float(shading_spectral_bands) / metal::max((body.absorption + body.scattering).total() + float(shading_spectral_bands) * opacity(paint), FLT_MIN),
                coarse / (coarse + lodging * lodging)}
        };
    };
    const auto lanes = [&] {
        const uint first = 4U * (at.y - imaging_paint_limit_pigments);
        return lanes_of<4, float>([&](const int lane) { return first + uint(lane) < palette.count ? behavior(first + uint(lane))[at.x] : 0.0F; });
    };
    const auto bands = [&] {
        const Pigment body = optics(at.y);
        return metal::float4x4(body.absorption.shorter, body.absorption.longer, body.scattering.shorter, body.scattering.longer)[int(at.x)];
    };
    const auto flakes = [&] {
        const imaging_paint_pigment paint = palette.pigments[at.y];
        const auto reflection = [&] {
            constexpr float3 cosines(1.0F, least_binder_cosine, 0.5F * (1.0F + least_binder_cosine));
            return float4(flakes_reflectance(paint.metal, cosines[at.x - imaging_paint_column_facing]).color(), 0.0F);
        };
        return at.x == imaging_paint_column_grains ? float4(opacity(paint), paint.grain, paint.metal.roughness, paint.metal.titania) : reflection();
    };
    output.write(at.y == imaging_paint_table_rows - 1U  ? float4(palette.binder, palette.body, palette.roughness, float(palette.count))
                 : at.y >= imaging_paint_limit_pigments ? (at.x < imaging_paint_table_columns ? lanes() : float4(0.0F))
                 : at.y >= palette.count                ? float4(0.0F)
                 : at.x < imaging_paint_column_grains   ? bands()
                 : paint_flakes()                       ? flakes()
                                                        : float4(0.0F),
        at);
}

[[kernel]] void imaging_paint_mixtures(
    metal::texture2d_array<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> table [[texture(1)]], const constant packed_float3& color [[buffer(0)]]) {
    constexpr uint rounds = 24U;
    constexpr float nudge = 0x1p-6F;
    constexpr float stiffness = 1.0e-4F;
    constexpr float stride = 0.7F;
    const uint2 at = grid_position();
    const uint planes = output.get_array_size();
    const Paints paints{table, planes};
    const float4 finish = paints.finish();
    const uint count = metal::min(uint(finish.w), 4U * planes);
    const Paint_film unit = paints.lanes(3U);
    const float body = finish.y;
    const Paint_ground ground = paints.within({Band_spectrum::reflecting(float3(color))});
    const auto poured = [&](const Paint_film parts) { return body > 0.0F ? parts * safe_div(body, parts.total()) : parts * unit; };
    const auto seen = [&](const Paint_film parts) { return rgb_to_oklab(paints.seen(paints.coated(poured(parts), ground), finish.x).color()); };
    const float3 coded = float3(uint3(at.x % imaging_paint_table_side, at.x / imaging_paint_table_side, at.y)) / float(imaging_paint_table_side - 1U);
    const float3 goal = rgb_to_oklab(coded * coded * (body > 0.0F ? float3(1.0F) : float3(color)));

    const auto improved = [&](const uint, const Paint_film held) {
        const float3 current = seen(held);
        const auto rate = [&](const uint index) {
            const auto raised = [&] {
                Paint_film next = held;
                next.planes[int(index / 4U)][index % 4U] += nudge;
                return (seen(next) - current) / nudge;
            };
            return index < count ? raised() : float3(0.0F);
        };
        const auto rates =
            collected<imaging_paint_limit_planes>([&](const uint plane) { return metal::float4x3(rate(4U * plane), rate(4U * plane + 1U), rate(4U * plane + 2U), rate(4U * plane + 3U)); });
        const float3 wanted = goal - current;
        const Paint_film open = held.mapped([&](const uint plane, const float4 parts) { return metal::select(float4(1.0F), float4(0.0F), parts <= 0.0F && wanted * rates[plane] < 0.0F); });
        const auto weighed = [&](const uint plane) {
            const metal::float4x3 rows = rates[plane];
            const float4 share = open[plane];
            return metal::float4x3(rows[0] * share.x, rows[1] * share.y, rows[2] * share.z, rows[3] * share.w) * metal::transpose(rows);
        };
        const metal::float3x3 normal = weighed(0U) + weighed(1U) + weighed(2U) + metal::float3x3(stiffness);
        const metal::float3x3 cofactors(metal::cross(normal[1], normal[2]), metal::cross(normal[2], normal[0]), metal::cross(normal[0], normal[1]));
        const float3 correction = metal::transpose(cofactors) * wanted / metal::dot(normal[0], cofactors[0]);
        const Paint_film next = held.mapped([&](const uint plane, const float4 parts) { return metal::max(parts + stride * open[plane] * (correction * rates[plane]), 0.0F); });
        return body > 0.0F ? next * safe_div(1.0F, next.total()) : next;
    };
    const Paint_film even = unit.mapped([&](const uint, const float4 pigment) { return metal::select(float4(0.0F), float4(1.0F / float(count)), pigment > 0.0F); });
    const Paint_film mixture = poured(fold(Steps<rounds>(), body > 0.0F ? even : Paint_film{}, improved));
    Paint_film::each_plane(planes, [&](const uint plane) { output.write(mixture[plane], at, plane); });
}

// --- [SHEET]

[[kernel]] void imaging_paint_prepare(metal::texture2d_array<float, metal::access::write> painting [[texture(0)]],
    metal::texture2d_array<float, metal::access::write> ground [[texture(1)]],
    metal::texture2d<float> relief [[texture(2)]],
    const constant imaging_paint_sheet& sheet [[buffer(0)]],
    const constant float& roughness [[buffer(1)]]) {
    const uint2 at = grid_position();
    const float2 extent = float2(texture_extent(painting));
    const shading_paper_tooth tooth = sheet.tooth;
    const auto measured = [&] {
        const float2 texels = float2(texture_extent(relief)) / extent;
        return relief.sample(edge_trilinear, graphics::shading::sample_position(at) / extent, metal::level(metal::log2(metal::max3(texels.x, texels.y, 1.0F)))).r;
    };
    const auto grown = [&] {
        const metal::float2x2 along = sheet.pixel * rotation(-sheet.grain);
        return tooth(along * pixel_offset(at, extent), along, relief).seen.value;
    };
    const float height = metal::is_null_texture(relief) || tooth.pictured() ? grown() : measured();
    Painted{{}, {}, micrometers * height, 0.0F, 0.0F, roughness}.write(painting, at);
    write_ground(ground, {Band_spectrum::reflecting(float3(sheet.color))}, at);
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
        const float2 point = graphics::shading::sample_position(at) * sheet.pixel;
        return metal::max(1.0F + 0.5F * wash.unevenness * gradient_noise(point / wash.pooling, wash.seed), 0.0F);
    };

    const Painted before = Painted::of(painting, at);
    const Asked own = asked(at);
    const float poured = own.water * (wash.unevenness > 0.0F ? pooled() : 1.0F);
    const float prominence = laying > 0.0F ? paint_prominence(painting, at, before.height, sheet.pixel, wash_surroundings).x : 0.0F;
    const float touched = drawn && poured <= 0.0F ? 1.0F : paint_contact(prominence, 2.0F * poured);
    const float column = paint_column(prominence, poured);
    const Paint_film loose = paints.loose();
    const Paint_film carried = own.pigment * loose;
    const auto deposited = [&] {
        const float rise = paint_prominence(painting, at, before.height, sheet.pixel, grain_surroundings).x;
        return carried * paint_resting(paints, rise, sheet.pixel, own.pigment, poured, column, liquid) * touched;
    };
    const Paint_film laid = wash.strength > 0.0F ? deposited() : Paint_film{};
    const bool dry = before.water < driest;
    const float kept = 1.0F - wash.blotting * own.cover;
    const Paint_film resting = dry ? before.film() : before.settled;
    const Paint_film stirred = resting * loose * (wash.stirring * own.cover);
    const Paint_film floating = ((dry ? Paint_film{} : before.floating) + stirred) * kept + laid;
    const Paint_film settled = resting - stirred + (own.pigment - carried) * touched;
    const float water = (dry ? 0.0F : before.water) * kept + poured * touched * column;
    const float soaked = metal::max(dry ? 0.0F : before.wet, metal::min(own.cover * touched * column, 1.0F));
    Painted{floating, settled, before.height, water, soaked, before.roughness}.dried().write(output, at);
    const auto openings = [&] {
        const float bleeding = 0.5F * (1.0F - sheet.sizing);
        const auto connected = same_chart(at, labels, numbers);
        const auto joined = [&](const uint2 beside) {
            const float2 size = float2(extent);
            return connected(beside) && !Outline_marks{outlines}.between(graphics::shading::sample_position(at) / size, graphics::shading::sample_position(beside) / size);
        };
        const auto wetted = [](const float standing, const float wet, const float cover) { return metal::max(standing < driest ? 0.0F : wet, cover); };
        const float wet = wetted(before.water, before.wet, own.cover);
        const auto passage = [&](const uint2 step) -> float2 {
            const uint2 beside = at + step;
            const bool inside = metal::all(beside < extent);
            const auto open = [&] {
                const Asked other = asked(beside);
                const float4 there = painting.read(beside, painting.get_array_size() - 1U);
                const float across = wetted(there.y, there.z, other.cover);
                const auto continuing = [&] {
                    const metal::float3x4 change = (own.pigment - other.pigment).planes;
                    const float difference = metal::length(change[0]) + metal::length(change[1]) + metal::length(change[2]);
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
        return float4(right.x, down.x, liquid.rim != 0.0F ? edge : 0.0F, metal::max(wet, bleeding));
    };
    metal::is_null_texture(passages) ? void() : passages.write(openings(), at);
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
        const float strayed = gradient_noise(graphics::shading::sample_position(at) * sheet.pixel / (10.0F * stated), liquid.seed);
        return liquid.rim * stated / width * metal::exp2(-4.0F * (inside - 0.5F) * (inside - 0.5F)) * lognormal(2.0F * liquid.straying, strayed);
    };
    output.write(float4(bed.xy, edge.x >= 0 && bed.w > 0.0F ? gathered() : 0.0F, bed.w), at);
}

// --- [RUNS]

[[kernel]] void imaging_paint_gathered(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(1)]],
    const constant imaging_paint_water& liquid [[buffer(0)]],
    const constant imaging_paint_sheet& sheet [[buffer(1)]],
    const constant imaging_paint_lanes& lanes [[buffer(2)]]) {
    struct Gathered {
        float volume MEANING("Cubic meters of paint still on the way");
        Paint_film pigment MEANING("Cubic meters of each pigment in it");
        float since MEANING("Meters since it left the film, below 0 within it");
        float depth;
        float breadth MEANING("Width of the wet film it leaves, meters");
    };

    struct Strip {
        float2 water;
        float excess;
        Paint_film pigment;
    };

    constexpr uint taps = 8U;
    const uint lane = grid_position().x;
    const uint planes = paint_planes(painting);
    const float2 downhill = bearing(liquid.fall);
    const float2 across(-downhill.y, downhill.x);
    const float middle = run_middle(lanes, int(lane), liquid.seed);
    const float hanging = micrometers * lanes.hanging;
    const float wide = lanes.width;
    const float thick = metal::max(liquid.run_depth, 0x1p-6F) * lanes.hanging;
    const float center = lanes.first.y + (float(lane) + 0.5F) * lanes.lane;
    const float2 extent = float2(texture_extent(painting));
    const float stock = lanes.leaving * lanes.lane * lanes.stride / micrometers;
    fold(Steps<imaging_paint_limit_lane_steps>(output.get_height()), Gathered{0.0F, {}, -1.0F, 0.0F, lanes.lane}, [&](const uint row, const Gathered held) {
        const float below = lanes.first.x + (float(row) + 0.5F) * lanes.stride;
        const auto sampled = [&](const float offset) { return (below * downhill + offset * across) / sheet.pixel; };
        const auto water = [&](const float2 place) { return metal::all(place >= 0.0F && place < extent) ? painting.read(uint2(place), 2U * planes).y : 0.0F; };
        const Strip whole = fold(Steps<taps>(), Strip{}, [&](const uint tap, const Strip sum) {
            const float offset = (float(tap) + 0.5F) / float(taps) - 0.5F;
            const float2 place = sampled(center + lanes.lane * offset);
            const float2 depth(water(place), water(sampled(middle + wide * offset)));
            const float excess = metal::max(depth.x - hanging, 0.0F);
            const auto pigment = [&] { return sum.pigment + Paint_film::of(painting, uint2(place), 0U, planes) * (safe_div(excess, depth.x) / float(taps)); };
            return Strip{sum.water + depth / float(taps), sum.excess + excess / float(taps), excess > 0.0F ? pigment() : sum.pigment};
        });
        const bool wet = whole.water.y >= film_end * hanging;
        const float breadth = wet ? metal::clamp(lanes.lane * whole.water.x / whole.water.y, wide, lanes.lane) : held.breadth;
        const float volume = held.volume + whole.excess * stock;
        const Paint_film pigment = held.pigment + whole.pigment * stock;
        const bool runs = !wet && volume > 0.0F;
        const bool leaves = held.since < 0.0F;
        const float since = !runs ? -1.0F : leaves ? 0.0F : held.since + lanes.stride;
        const float depth = leaves ? metal::max(thick, volume / (wide * lanes.farthest)) : held.depth;
        const float left = runs ? metal::max(volume - wide * depth * lanes.stride, 0.0F) : volume;
        const uint2 at(lane, row);
        output.write(float4(since, runs ? since + volume / (wide * depth) : 0.0F, micrometers * depth, breadth), at, 0U);
        Paint_film::each_plane(planes, [&](const uint plane) { output.write(safe_div(pigment[plane], float4(volume)), at, 1U + plane); });
        return Gathered{left, pigment * safe_div(left, volume), since, depth, breadth};
    });
}

[[kernel]] void imaging_paint_runs(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> gathered [[texture(2)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(3)]],
    metal::texture2d<float, metal::access::read> numbers [[texture(4)]],
    const constant imaging_paint_water& liquid [[buffer(0)]],
    const constant imaging_paint_sheet& sheet [[buffer(1)]],
    const constant imaging_paint_lanes& lanes [[buffer(2)]]) {
    constexpr float narrowing MEANING("Widths of a run over which its root narrows") = 2.5F;
    constexpr float head MEANING("Width of its round end over that of the run") = 1.4F;
    constexpr float bending MEANING("Share of its width by which it leaves the straight way") = 0.25F;
    const uint2 at = grid_position();
    const uint planes = paint_planes(painting);
    const int2 last = int2(texture_extent(painting)) - 1;
    const float2 point = graphics::shading::sample_position(at) * sheet.pixel;
    const float2 downhill = bearing(liquid.fall);
    const float below = metal::dot(point, downhill) - lanes.first.x;
    const float aside = wedge(downhill, point);
    const float wide = lanes.width;
    const auto connected = same_chart(at, labels, numbers);
    const float hanging = micrometers * lanes.hanging;
    const Painted held = Painted::of(painting, at);
    const float kept = 1.0F - lanes.leaving * (1.0F - metal::min(1.0F, safe_div(hanging, held.water, 1.0F)));
    const float earliest = held.water < film_end * hanging ? -lanes.stride : 0.0F;
    const int own = int(metal::floor((aside - lanes.first.y) / lanes.lane));
    const float rows = below / lanes.stride - 0.5F;
    const Wet_paint arrived = fold(Steps<3U>(), Wet_paint{{}, 0.0F}, [&](const uint beside, const Wet_paint sum) {
        const int lane = own + int(beside) - 1;
        const auto met = [&](const int row, const float4 run) -> Wet_paint {
            const uint2 cell = uint2(uint(lane), uint(row));
            const float since = run.x + (rows - float(row)) * lanes.stride;
            const float left = run.y - since;
            const int2 source = metal::clamp(int2(metal::floor((point - metal::max(since, 0.0F) * downhill) / sheet.pixel)), int2(0), last);
            const bool flows = run.x >= 0.0F && since >= earliest && left > 0.0F && connected(uint2(source));
            const auto laid = [&] {
                const float root = metal::mix(run.w, wide, metal::smoothstep(0.0F, narrowing * wide, since));
                const float swollen = metal::mix(head * wide, root, metal::smoothstep(0.0F, 2.0F * wide, left));
                const float closing = metal::saturate(1.0F - 2.0F * left / (head * wide));
                const float half_width = 0.5F * swollen * metal::sqrt(1.0F - closing * closing);
                const float strayed = bending * wide * metal::smoothstep(0.0F, narrowing * wide, since) * gradient_noise(float2(below / (6.0F * wide), float(lane)), liquid.seed);
                const float place = safe_div(aside - run_middle(lanes, lane, liquid.seed) - strayed, half_width, 1.0F);
                const float depth = run.z * (wide / root) * 1.5F * metal::max(1.0F - place * place, 0.0F);
                return Wet_paint{Paint_film::of(gathered, cell, 1U, planes) * depth, depth};
            };
            return flows ? laid() : Wet_paint{{}, 0.0F};
        };
        const auto reached = [&] {
            const int row = int(metal::floor(rows));
            const int next = metal::clamp(row + 1, 0, int(gathered.get_height()) - 1);
            const auto read = [&](const int line) { return gathered.read(uint2(uint(lane), uint(line)), 0U); };
            const int first = metal::max(row, 0);
            const float4 run = read(first);
            return run.x < 0.0F && next != first ? met(next, read(next)) : met(first, run);
        };
        const Wet_paint run = lane >= 0 && lane < int(gathered.get_width()) && rows < float(gathered.get_height()) ? reached() : Wet_paint{{}, 0.0F};
        return Wet_paint{sum.pigment + run.pigment, sum.water + run.water};
    });
    const bool dry = held.water < driest;
    const float water = held.water * kept + arrived.water;
    const bool wet = arrived.water >= driest;
    const Paint_film standing = held.floating * kept;
    Painted{dry ? arrived.pigment : standing + arrived.pigment, dry ? held.film() : held.settled, held.height, water, wet ? 1.0F : held.wet, held.roughness}.write(output, at);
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
    passages.write(float4(passage(0U), passage(1U), 0.0F, quartered(finer, at).w), at);
}

[[kernel]] void imaging_paint_run(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(1)]],
    metal::texture2d<float, metal::access::read> passages [[texture(2)]],
    metal::texture2d<float, metal::access::read> table [[texture(3)]],
    metal::texture2d<float> air [[texture(4)]],
    const constant imaging_paint_water& liquid [[buffer(0)]],
    const constant imaging_paint_round& pass [[buffer(1)]]) {
    constexpr float air_drag = 6.0e-3F;
    const uint2 at = grid_position();
    const int2 here = int2(at);
    const int2 extent = int2(texture_extent(passages));
    const uint sheet = painting.get_array_size() - 1U;
    const Painted held = Painted::of(painting, at);
    const float4 bed = passages.read(at);
    const float own_depth = safe_div(held.water, bed.w);
    const float reach = pass.cell * float(pass.stride);
    const float2 downhill = bearing(liquid.fall) * (metal::tan(liquid.tilt) * reach * micrometers);
    const float levelling = imaging_paint_water_weight / (3.0F * liquid.viscosity) * pass.seconds / (reach * reach);
    const float mingling = most_exchange * paint_mingling(liquid.spreading, reach);
    const float2 wind = sampled_or(air, graphics::shading::sample_position(at) / float2(extent), float4(0.0F)).xy;
    const float2 drift = wind * (air_drag * metal::length(wind) * pass.seconds / (2.0F * liquid.viscosity * reach * micrometers));

    const Wet_paint exchanged = fold(Steps<4U>(), Wet_paint{{}, 0.0F}, [&](const uint side, const Wet_paint sum) {
        const uint axis = side & 1U;
        const int ahead = int(side & 2U) - 1;
        const int2 along = axis == 0U ? int2(1, 0) : int2(0, 1);
        const int2 beside = here + ahead * int(pass.stride) * along;
        const int2 owner = ahead > 0 ? here : beside;
        const auto opened = [&] {
            const float first = ahead > 0 ? bed[axis] : passages.read(uint2(owner))[axis];
            return pass.stride == 1U ? first : metal::min(first, passages.read(uint2(owner + (int(pass.stride) - 1) * along))[axis]);
        };
        const float passage = metal::all(beside >= 0 && beside < extent) ? opened() : 0.0F;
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
            const Paint_film received = Paint_film::of(painting, uint2(beside), 0U, paint_planes(painting)) * share.y;
            return Wet_paint{sum.pigment + received - held.floating * share.x, sum.water - flow, sum.running + safe_div(carried.x + carried.y, metal::max(water.x, water.y))};
        };
        return passage > 0.0F ? exchange() : sum;
    });

    const float moved = metal::max(held.water + exchanged.water, 0.0F);
    const float water = pass.kept > 0.0F ? moved - metal::min(micrometers * imaging_paint_drying_depth / liquid.drying * pass.seconds * bed.w, moved * (1.0F - pass.kept)) : 0.0F;
    const Paints paints{table, paint_planes(painting)};
    const Paint_film floating = (held.floating + exchanged.pigment).positive();
    const auto suspended = [&] {
        const float fallen = safe_div(pass.seconds * (water_viscosity / liquid.viscosity) * bed.w, moved);
        const Paint_film lifted = ((held.settled + floating) * paints.loose() - floating).positive() * metal::saturate(exchanged.running);
        return (floating + lifted) * paints.lanes(0U).mapped([&](const uint, const float4 sinking) { return metal::exp(-fallen * sinking); });
    };
    const Paint_film afloat = water > 0.0F ? suspended() : Paint_film{};
    const Paint_film settled = held.settled + floating - afloat;
    const Paint_film rim = pass.kept == 0.0F && bed.z > 0.0F ? settled * paints.loose() * paints.traveling(liquid) * bed.z : Paint_film{};
    Painted{afloat, settled + rim, held.height, water, held.wet, held.roughness}.write(output, at);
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
    const float2 place = 0.5F * graphics::shading::sample_position(at);
    const uint planes = paint_planes(painting);
    const uint sheet = 2U * planes;
    const Painted held = Painted::of(painting, at);
    const float room = safe_div(passages.read(at).w, wider.sample(edge_linear, place).w);
    const float mingled = paint_mingling(liquid.spreading, 2.0F * cell);
    const auto carried = [&](const float4 fine, const uint plane, const float4 gathering) {
        const float4 start = before.sample(edge_linear, place, plane);
        const float4 end = after.sample(edge_linear, place, plane);
        return fine * metal::min(safe_div(end, start, float4(1.0F)), 1.0F) + metal::max(end - start, 0.0F) * gathering;
    };
    const auto followed = [&](const float4 fine, const float4 around) __attribute__((always_inline)) {
        const float4 share = safe_div(fine, around);
        return metal::mix(float4(room), metal::min(share, 2.0F), metal::smoothstep(float4(0.0F), float4(0.5F), share));
    };
    const float column = followed(float4(held.water), float4(before.sample(edge_linear, place, sheet).y)).x;
    const float rise = paint_prominence(painting, at, held.height, cell, grain_surroundings).x;
    const Paint_film resting = paint_resting(Paints{table, planes}, rise, cell, held.film(), held.water, column, liquid);
    const auto settling = [&](const uint plane) { return metal::mix(followed(held.floating[plane], before.sample(edge_linear, place, plane)), float(column > 0.0F) * resting[plane], mingled); };
    Painted{
        Paint_film::of(planes, [&](const uint plane) { return carried(held.floating[plane], plane, float4(room)); }),
        Paint_film::of(planes, [&](const uint plane) { return carried(held.settled[plane], planes + plane, settling(plane)); }),
        held.height,
        carried(float4(0.0F, held.water, 0.0F, 0.0F), sheet, float4(room)).y,
        held.wet,
        held.roughness
    }
        .write(output, at);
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
    const float2 place = 0.5F * graphics::shading::sample_position(at);
    const uint planes = paint_planes(refined);
    const Painted held = Painted::of(refined, at);
    const auto share = [&](const uint plane) { return shares.sample(edge_linear, place, plane); };
    const auto balanced = [&](const Paint_film film, const uint first) { return film * Paint_film::of(planes, [&](const uint plane) { return share(first + plane); }); };
    Painted{balanced(held.floating, 0U), balanced(held.settled, planes), held.height, held.water * share(2U * planes).y, held.wet, held.roughness}.write(output, at);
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
    const constant shading_motion_field& stored [[buffer(2)]],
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

    const uint2 position = grid_position();
    const int2 cell = int2(position) - int(imaging_paint_limit_margin);
    const float2 corner = float2(cell) * side;
    const Paints paints{table, mixtures.get_array_size()};
    const float2 size = float2(texture_extent(painting));
    const float2 extent = size * sheet.pixel;
    const float reach = 0.5F * brush.width;
    const auto pixel = [&](const float2 place) { return metal::clamp(place / sheet.pixel, float2(0.5F), size - 0.5F); };

    const shading_motion_field field = stored;
    const auto movement = graphics::shading::Motion_reader::over(motion, field, size);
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
            const float4 placed = metal::all(from >= 0 && from < int2(texture_extent(before))) ? before.read(uint2(from), 0U) : float4(0.0F);
            const auto carried = [&] {
                const Paint_stroke old = Paint_stroke::of(placed, before.read(uint2(from), 1U));
                const graphics::shading::Motion moved = now(old.center);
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
            return placed.w > 0.0F ? carried() : held;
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

        const auto directed = [&](const float2 place) { return Orientation::led(sampled_or(form, place / extent, float4(0.0F)).xyz, brush.angle, brush.following).along; };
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
            return rgb_to_oklab(unpremultiply(picture.sample(edge_trilinear, place / extent, level)).rgb);
        };
        const auto lying = [&](const float2 place, const float radius) {
            constexpr uint taps = 5U;
            const float3 sum = fold(Steps<taps>(), float3(0.0F), [&](const uint tap, const float3 held) {
                const uint2 at = uint2(pixel(place + radius * fibonacci_point(tap, taps).disc()));
                return held + paints.over(Painted::of(painting, at).film(), paint_ground(ground, at), paints.binder()).color();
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
        const float body = paints.finish().y;
        const auto mixture = [&](const uint index, const float3 matched) {
            const Paint_film film = paint_matching(mixtures, oklab_to_rgb(matched), paints.planes) * (body > 0.0F ? micrometers * brush.film * brush.pigment / body : 1.0F);
            return turned < 1.0F ? Paint_film::of(before, arrival.from, stroke_planes + index * paints.planes, paints.planes) * (1.0F - turned) + film * turned : film;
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
    Paint_film::each_plane(paints.planes, [&](const uint plane) {
        strokes.write(made.colors[0][plane], position, stroke_planes + plane);
        strokes.write(made.colors[1][plane], position, stroke_planes + paints.planes + plane);
    });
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
    const constant float& side [[buffer(2)]],
    const constant imaging_paint_water& liquid [[buffer(3)]]) {
    const uint2 at = grid_position();
    const uint2 last = texture_extent(painting) - 1U;
    const Paints paints{table, paint_planes(output)};
    const float2 point = graphics::shading::sample_position(at) * sheet.pixel;
    const Paint_layer start{Painted::of(painting, at), paints.within(paint_ground(ground, at))};
    const float2 tooth = paint_prominence(painting, at, start.paint.height, sheet.pixel, wash_surroundings);
    const float rise = paint_prominence(painting, at, start.paint.height, sheet.pixel, grain_surroundings).x;
    const float reach = 0.5F * brush.width;
    const float film = micrometers * brush.film;
    const auto texel_of = [&](const float2 place) { return uint2(metal::clamp(place / sheet.pixel, float2(0.0F), float2(last))); };

    const auto marked = [&](const thread Paint_layer& held, const Paint_mark mark, const metal::array<Paint_film, stroke_colors> colors) __attribute__((always_inline)) -> Paint_layer {
        const float aside = mark.across * reach;
        const float hair = aside / brush.bristle;
        const float4 strays = signed_draws(pcg(uint4(as_type<uint>(int(metal::floor(hair))), brush.seed, mark.key, 0U)));
        const float resolved = frequency_clamp(sheet.pixel / brush.bristle);
        const float ridge = resolved * gradient_noise(float2(hair, mark.along / (24.0F * brush.bristle)), branch(mark.key, 2U));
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
        const float resting = metal::mix(-tooth.y, micrometers * brush.bristle * pressed / 16.0F, film > 0.0F ? metal::sqrt(full) : 1.0F);
        const float touching = mark.cover * metal::saturate(0.5F + inside / sheet.pixel) * float(pressed > 0.0F) * paint_contact(tooth.x, 2.0F * laid + resting);
        const auto parted = [&] {
            constexpr float softness = 0.5F;
            const float2 rate(2.0F / metal::max(brush.parting, 2.0e-6F), 1.0F / (8.0F * brush.width));
            const Dual<2> strand = gradient_noise(branch(mark.key, 3U))(float2(aside, mark.along) * rate, Dual<2>::diagonal(sheet.pixel * rate));
            return patches(strand, brush.second, softness).value;
        };
        const float second = brush.second > 0.0F && colors[1].total() > 0.0F ? parted() : 0.0F;
        const Paint_film fresh = (colors[0] * (1.0F - second) + colors[1] * second) * (load * pressed * ploughed);
        const Paint_film loosened = fresh * paints.loose();
        const Paint_film pigment = fresh - loosened + loosened * paint_resting(paints, rise, sheet.pixel, fresh, laid, 1.0F, liquid);

        const auto taken = [&] {
            constexpr uint taps = 4U;
            const float span = metal::min(mark.begun, 3.0F * brush.carrying);
            const float total = float(taps + 1U);
            const Wet_paint own{held.paint.floating * (1.0F / total), held.paint.water / total};
            return fold(Steps<taps>(), own, [&](const uint tap, const Wet_paint sum) {
                const float distance = span * (float(tap) + 0.5F) / float(taps);
                const float2 place = point - distance * mark.heading + 0.5F * mark.bow * distance * distance * float2(-mark.heading.y, mark.heading.x);
                const Painted there = Painted::of(painting, texel_of(place));
                const float weight = metal::exp(-distance / brush.carrying) / total;
                return Wet_paint{sum.pigment + there.floating * weight, sum.water + there.water * weight};
            });
        };
        const float pickup = metal::mix(brush.pickup[0], brush.pickup[1], pressed);
        const float mingling = metal::mix(brush.mingling[0], brush.mingling[1], pressed);
        const Wet_paint carried = pickup * mingling > 0.0F ? taken() : Wet_paint{{}, 0.0F};
        const float returned = pickup * mingling * -expm1(-metal::max(mark.begun, 0.0F) / brush.carrying) * ploughed;
        const float kept = 1.0F - pickup * touching;
        const float buried = brush.stacking * touching;
        const Paint_film above = held.paint.floating * kept;
        const Paint_film covered = (above + held.paint.settled) * buried;
        const float depth = buried > 0.0F ? paints.depth(covered) : 0.0F;
        return Paint_layer{
            Painted{
                above * (1.0F - buried) + pigment * touching + carried.pigment * (touching * returned),
                held.paint.settled * (1.0F - buried),
                held.paint.height + metal::max(depth, buried * held.paint.water * kept),
                held.paint.water * kept * (1.0F - buried) + touching * (laid * ploughed + carried.water * returned),
                metal::max(held.paint.wet, touching),
                paints.roughness(depth, held.paint.roughness)
            },
            buried > 0.0F ? paints.coated(covered, held.ground, point * micrometers, sheet.pixel * micrometers) : held.ground
        };
    };

    const auto followed = [&]() __attribute__((always_inline)) {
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
        const auto drawn = [&]() __attribute__((always_inline)) {
            const float solid = film * brush.pigment;
            const float left = metal::is_null_texture(contact) ? endless : ending();
            const Paint_mark mark{place.x, place.x + reach, left, metal::clamp(place.y, -1.0F, 1.0F), place.z, laid.w, laid.z, bearing(place.w), 0.0F, brush.seed};
            return marked(start, mark, {{paint_mix(brush.mix, paints.planes) * solid, paint_mix(brush.second_mix, paints.planes) * solid}});
        };
        return laid.w > 0.0F ? by_reference(drawn) : start;
    };
    const auto painted = [&]() __attribute__((always_inline)) {
        const float farthest = float(imaging_paint_limit_reach) * side;
        const int2 first = int2(metal::floor(point / side)) + int(imaging_paint_limit_margin) - int(imaging_paint_limit_reach);
        const auto cell = [&](const uint visit) { return first + int2(uint2(visit % stroke_side, visit / stroke_side)); };
        const auto connected = same_chart(at, labels, numbers);
        const auto crossing = fold(Steps<stroke_side * stroke_side>(), Ranking<most_marks>{}, [&](const uint visit, const thread Ranking<most_marks>& held) {
            const int2 place = cell(visit);
            const float4 placed = metal::all(place >= 0 && place < int2(texture_extent(strokes))) ? strokes.read(uint2(place), 0U) : float4(0.0F);
            const auto met = [&] {
                const Paint_stroke stroke = Paint_stroke::of(placed, strokes.read(uint2(place), 1U));
                const float2 local = stroke.place(point);
                const uint2 middle = texel_of(stroke.center);
                const bool covers = local.x > -stroke.behind && local.x < stroke.ahead && metal::abs(local.y) < reach + 0.5F * sheet.pixel;
                return covers && connected(middle) ? held.met(-stroke.order, visit) : held;
            };
            return placed.w > 0.0F && metal::distance_squared(placed.xy, point) < farthest * farthest ? met() : held;
        });
        return fold(Steps<most_marks>(), start, [&](const uint turn, const thread Paint_layer& held) __attribute__((always_inline)) {
            const uint rank = most_marks - 1U - turn;
            const auto painted_by = [&]() __attribute__((always_inline)) {
                const uint2 place = uint2(cell(crossing.visit(rank)));
                const Paint_stroke stroke = Paint_stroke::of(strokes.read(place, 0U), strokes.read(place, 1U));
                const float2 local = stroke.place(point);
                const float across = local.y / reach;
                const float rounded = brush.rounding * reach * (1.0F - metal::sqrt(metal::saturate(1.0F - across * across)));
                const float begun = local.x + stroke.behind;
                const float load = stroke.load * metal::exp(-begun / brush.spending);
                const float2 heading = rotation(stroke.bow * local.x) * stroke.along();
                const Paint_mark mark{local.x, begun - rounded, stroke.ahead - local.x - rounded, across, 1.0F, 1.0F, load, heading, stroke.bow, as_type<uint>(stroke.order)};
                const auto color = [&](const uint index) { return Paint_film::of(strokes, place, stroke_planes + index * paints.planes, paints.planes); };
                return marked(held, mark, {{color(0U), brush.second > 0.0F ? color(1U) : Paint_film{}}});
            };
            return crossing.order(rank) < 0.0F ? by_reference(painted_by) : held;
        });
    };

    const Paint_layer finished = metal::is_null_texture(strokes) ? by_reference(followed) : by_reference(painted);
    finished.paint.write(output, at);
    write_ground(under, paints.seen(finished.ground, paints.binder()), at);
}

// --- [SPRAY]

[[kernel]] void imaging_paint_mist_laid(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> before [[texture(1)]],
    const device packed_ushort2* storage [[buffer(0)]],
    const constant imaging_distance_transform& transform [[buffer(1)]],
    const constant imaging_paint_mist& mist [[buffer(2)]]) {
    const uint2 at = grid_position();
    const Nearest_sites sites{storage, texture_extent(output), transform};
    const auto away = [&](const uint set) {
        const int2 site = sites(at, set);
        return site.x >= 0 ? metal::max(metal::distance(float2(at), float2(site)) - 0.5F, 0.0F) * mist.pixel : INFINITY;
    };
    const float past = away(0U);
    const auto fallen = [&] {
        const float share = past / mist.reach;
        return 1.0F / (1.0F + share * share);
    };
    const auto opened = [&] {
        const float inside = past > 0.0F ? -past : away(1U);
        const float width = 0.5F * metal::max(mist.reach, mist.pixel);
        return metal::smoothstep(-width, width, inside);
    };
    output.write(float4(read_or(before, at, float4(1.0F)).x * (transform.complement != 0U ? opened() : fallen()), 0.0F, 0.0F, 1.0F), at);
}

[[kernel]] void imaging_paint_sprayed(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::write> under [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(2)]],
    metal::texture2d_array<float, metal::access::read> ground [[texture(3)]],
    metal::texture2d<float, metal::access::read> mist [[texture(4)]],
    metal::texture2d<float, metal::access::read> table [[texture(5)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(6)]],
    metal::texture2d<float, metal::access::read> numbers [[texture(7)]],
    const constant imaging_paint_spray& spray [[buffer(0)]],
    const constant imaging_paint_sheet& sheet [[buffer(1)]]) {
    struct Landed {
        float depth MEANING("Meters of paint from the drops a pixel shows");
        float number MEANING("Finer drops over the pixel");
        float volume MEANING("Meters of paint in them");
    };

    constexpr float most_drops MEANING("Drops over a point past which they run into an even film") = 6.0F;
    constexpr float cap MEANING("Mean height of a drop over that of its middle") = 0.5F;
    const uint2 at = grid_position();
    const uint2 last = texture_extent(painting) - 1U;
    const Paints paints{table, paint_planes(output)};
    const float2 point = graphics::shading::sample_position(at) * sheet.pixel;
    const auto connected = same_chart(at, labels, numbers);
    const float share = read_or(mist, at, float4(1.0F)).x;
    const uint octaves = metal::clamp(uint(metal::rint(metal::log2(spray.coarsest / spray.finest))), 1U, uint(Boolean_model::most_levels));
    const Boolean_model sizes{.share = 1.0F, .size = spray.coarsest, .least = 0.5F, .falloff = 2.0F, .levels = octaves};
    const float2 moments = sizes.moments();
    const float height = cap * spray.flatness * spray.coarsest * moments.y / moments.x;
    const float wanted = spray.film / (float(octaves) * height) * float((1U << octaves) - 1U);
    const Surface_location place{float3(point, 0.0F), float3(sheet.pixel, 0.0F, 0.0F), float3(0.0F, sheet.pixel, 0.0F)};
    const Boolean_model law = with<&Boolean_model::share>(sizes, metal::min(wanted, most_drops)).within(boolean_visits, place);
    const float apart = safe_div(law.share, wanted);
    const auto thrown = [&](const float reached) __attribute__((always_inline)) { return metal::saturate(safe_div(reached, apart)); };
    const float kept = thrown(share);

    const auto drop = [&](const Landed held, const Boolean_element<2>& element) {
        const float2 local(element.local[0].value, element.local[1].value);
        const uint2 middle = uint2(metal::clamp((point - local * element.radius) / sheet.pixel, float2(0.0F), float2(last)));
        const bool lands = element.draw.y < thrown(read_or(mist, middle, float4(1.0F)).x) && connected(middle);
        const float rise = 2.0F * element.radius * spray.flatness * metal::max(1.0F - metal::length_squared(local), 0.0F);
        return Landed{held.depth + (lands ? rise : 0.0F), held.number, held.volume};
    };
    const auto joined = [&](const Landed held, const Landed drawn, const Boolean_level level) {
        const float open = 1.0F - level.seen;
        const float finer = level.share * kept * open;
        return Landed{held.depth + level.seen * drawn.depth, held.number + kept * level.laid(open), held.volume + finer * cap * spray.flatness * level.size * moments.y / moments.x};
    };
    const Landed landed = share > 0.0F && spray.film > 0.0F ? boolean_fold<2>(with<&Boolean_model::kept>(law, metal::max(kept, 1.0e-3F)), place, spray.seed, Landed{0.0F, 0.0F, 0.0F}, drop, joined)
                                                            : Landed{0.0F, 0.0F, 0.0F};

    const Painted before = Painted::of(painting, at);
    const bool dry = before.water < driest;
    const float covered = dry ? -expm1(-landed.number) : 0.0F;
    const float even = metal::max(share - apart, 0.0F) * spray.film + (dry ? 0.0F : landed.volume);
    const float depth = micrometers * (landed.depth + even);
    const Paint_film mix = paint_mix(spray.mix, paints.planes) * spray.pigment;
    const Paint_film fresh = mix * depth;
    const Paint_film loosened = fresh * paints.loose();
    const Paint_film veil = mix * (micrometers * landed.volume);
    const Paint_ground bare = paint_ground(ground, at);
    const float index = paints.binder();
    const auto misted = [&] {
        const Paint_ground held = paints.over(before.film(), bare, index, point * micrometers, sheet.pixel * micrometers);
        const Paint_ground hidden = paints.over(veil * (1.0F / covered), held, index, point * micrometers, sheet.pixel * micrometers);
        return held.misted(hidden, covered);
    };
    const bool buries = covered > 0.0F;
    const Paint_film settled = buries ? Paint_film{} : dry ? before.film() : before.settled;
    const Paint_film floating = dry ? Paint_film{} : before.floating;
    const float water = (dry ? 0.0F : before.water) + depth;
    const float below = buries ? paints.depth(before.film() + veil) : 0.0F;
    const float roughness = buries ? paints.roughness(below, before.roughness) : before.roughness;
    Painted{floating + loosened, settled + (fresh - loosened), before.height + below, water, depth > 0.0F ? 1.0F : before.wet, roughness}.dried().write(output, at);
    write_ground(under, buries ? misted() : bare, at);
}

// --- [RUBBING]

[[kernel]] void imaging_paint_rubbed(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(1)]],
    metal::texture2d<float, metal::access::read> drawing [[texture(2)]],
    metal::texture2d<float, metal::access::read> contact [[texture(3)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(4)]],
    metal::texture2d<float, metal::access::read> numbers [[texture(5)]],
    const constant imaging_paint_rub& rub [[buffer(0)]],
    const constant float& pixel [[buffer(1)]]) {
    struct Touch {
        float2 way;
        float pressure;
        float height;
    };

    constexpr uint bearings = 8U;
    constexpr uint rings = 6U;
    constexpr float total MEANING("Sum of positive fourth powers of the cosines at eight equally spaced bearings") = 1.5F;
    const uint2 at = grid_position();
    const float2 extent = float2(texture_extent(painting));
    const Painted held = Painted::of(painting, at);
    const auto connected = same_chart(at, labels, numbers);
    const auto touch = [&](const uint2 place, const thread Painted& state) {
        const float cover = read_or(drawing, place, float4(1.0F)).w;
        const float4 stroke = read_or(contact, place, float4(0.0F, 0.0F, 1.0F, 0.0F));
        const float force = rub.pressure * cover * stroke.z * metal::saturate(1.0F - stroke.y * stroke.y);
        return Touch{bearing(stroke.w + rub.direction), state.water < driest ? metal::saturate(force) : 0.0F, state.height};
    };
    const Touch own = touch(at, held);
    const auto moved = [&] {
        const auto passed = [&](const Touch from, const Touch to, const float2 axis, const float distance) {
            const float cosine = metal::saturate(metal::dot(axis, from.way));
            const float across = distance * wedge(axis, from.way);
            const float near = metal::saturate(1.0F - 4.0F * across * across / (rub.width * rub.width));
            const float down = metal::mix(1.0F, float(from.height > to.height), rub.settling);
            const float carried = metal::min(from.pressure, to.pressure) * (1.0F - rub.removal);
            return carried * down * near * cosine * cosine * cosine * cosine / (total * float(rings));
        };
        return fold(Steps<bearings * rings>(), Paint_film{}, [&](const uint tap, const Paint_film change) {
            const uint side = tap % bearings;
            const float2 direction = bearing(math_tau * float(side % (bearings / 2U)) / float(bearings));
            const float2 axis = side < bearings / 2U ? direction : -direction;
            const float distance = rub.reach * (float(tap / bearings) + 0.5F) / float(rings);
            const float2 cell = float2(at) + metal::rint(axis * (distance / pixel));
            const uint2 other = uint2(metal::clamp(cell, float2(0.0F), extent));
            const auto exchanged = [&] {
                const Painted there = Painted::of(painting, other);
                const Touch beside = touch(other, there);
                return change + there.film() * passed(beside, own, -axis, distance) - held.film() * passed(own, beside, axis, distance);
            };
            return metal::all(cell >= 0.0F && cell < extent) && metal::any(other != at) && connected(other) ? exchanged() : change;
        });
    };
    const auto rubbed = [&] {
        const Paint_film change = rub.reach > 0.0F && rub.removal < 1.0F ? moved() : Paint_film{};
        const Paint_film dry = (held.film() * (1.0F - own.pressure * rub.removal) + change).positive();
        return Painted{{}, dry, held.height, held.water, held.wet, held.roughness};
    };
    const Painted result = own.pressure > 0.0F ? rubbed() : held;
    result.write(output, at);
}

// --- [LAYERS]

[[kernel]] void imaging_paint_glaze(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::write> under [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(2)]],
    metal::texture2d_array<float, metal::access::read> ground [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]],
    const constant imaging_paint_sheet& sheet [[buffer(0)]]) {
    const uint2 at = grid_position();
    const Paints paints{table, paint_planes(painting)};
    const Painted held = Painted::of(painting, at);
    const float depth = paints.depth(held.film());
    Painted{{}, {}, held.height + depth, 0.0F, 0.0F, paints.roughness(depth, held.roughness)}.write(output, at);
    write_ground(under, paints.over(held.film(), paint_ground(ground, at), paints.binder(), graphics::shading::sample_position(at) * (sheet.pixel * micrometers), sheet.pixel * micrometers), at);
}

// --- [PICTURE]

[[kernel]] void imaging_paint_show(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> surface [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(2)]],
    metal::texture2d_array<float, metal::access::read> ground [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]],
    metal::texture2d<float, metal::access::read> picture [[texture(5)]],
    const constant imaging_sheet_light& lamp [[buffer(0)]],
    const constant imaging_paint_sheet& sheet [[buffer(1)]],
    const constant imaging_paint_map& map [[buffer(2)]]) {
    constexpr float water_index = 1.333F;
    constexpr float water_roughness = 0.05F;
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(painting);
    const Paints paints{table, paint_planes(painting)};
    const Painted held = Painted::of(painting, at);
    const Paint_film film = held.film();
    const float depth = paints.depth(film);
    const float center = held.height + metal::max(depth, held.water);
    const auto height = [&](const int2 step) {
        const uint2 place = uint2(int2(at) + step);
        const auto standing = [&] {
            const Painted paint = Painted::of(painting, place);
            return paint.height + metal::max(paints.depth(paint.film()), paint.water);
        };
        return metal::all(place < extent) ? standing() : float(NAN);
    };
    const bool shown = !metal::is_null_texture(output);
    const bool relief = map == imaging_paint_map_relief;
    const float shining = metal::smoothstep(driest, 20.0F * driest, held.water);
    const float binder = paints.binder();
    const float pixel = micrometers * sheet.pixel;
    const float2 point = graphics::shading::sample_position(at) * pixel;
    const Paint_ground face = shown || !relief ? paints.over(film, paint_ground(ground, at), metal::mix(binder, metal::max(binder, water_index), shining), point, pixel) : Paint_ground{};
    const float2 slope = shown || relief ? height_slope(center, height) / pixel : float2(0.0F);
    const float roughness = metal::mix(paints.roughness(depth, held.roughness), water_roughness, shining);
    const float reflected = dielectric_fresnel(1.0F, binder);
    const auto lit = [&] {
        const imaging_sheet_light light = lamp;
        const float alpha = metal::saturate(read_or(picture, at, float4(1.0F)).a);
        const float3 base = light(face.diffuse.color(), slope, float4(float3(reflected), roughness));
        const float3 glints = paint_flakes() && face.facing.w > 0.0F ? face.lit(light, slope, point, pixel) : float3(0.0F);
        return float4((base + glints) * alpha, alpha);
    };
    const auto unlit = [&] {
        switch (map) {
        case imaging_paint_map_diffuse:
            return float4(face.diffuse.color(), reflected);
        case imaging_paint_map_facing:
            return face.facing;
        case imaging_paint_map_edge:
            return float4(face.edge.rgb, face.roughness());
        case imaging_paint_map_middle:
            return float4(face.middle.rgb, face.grain());
        case imaging_paint_map_relief:
            return float4(center / micrometers, slope, roughness);
        }
    };
    shown ? output.write(lit(), at) : void();
    metal::is_null_texture(surface) ? void() : surface.write(unlit(), at);
}
