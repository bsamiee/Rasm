#include "lighting.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/rigs.h"
#include "measurement.h"
#include "measurement.hxx"
#include "pyramids.h"
#include "pyramids.hxx"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::includes;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array shares{0.0F, 0.05F, 0.15F, 0.35F, 0.6F, 0.85F, 0.95F, 1.0F};
constexpr std::array half_angles{0.02F, 0.1F, 0.2F, 0.3F, 0.45F, 0.6F, 0.8F};
constexpr auto half_turn = std::numbers::pi_v<float>;
constexpr auto faintest = 0x1p-16F;
constexpr auto outer_share = 0.5F;
constexpr auto backlit = 0.4329594F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [READINGS]

struct Reading {
    simd_float4 mean;
    simd_float4 deviation;
    simd_float4 least;
    simd_float4 greatest;
    simd_float4 place;
    float weight;
    float pixels;

    auto light() const -> float { return mean.w; }
};

struct Part {
    simd_float4 sum;
    float weight;
    float whole;

    auto mean(simd_float4 empty) const -> simd_float4 {
        constexpr auto rounding = 1e-4F;
        return weight > rounding * whole ? simd_max(sum / weight, simd_float4{}) : empty;
    }
};

struct Parts {
    Part inner;
    Part outer;
};

struct Light_gradient {
    simd_float2 slope;
    float explained;
    float split;
};

struct Light_direction {
    simd_float3 toward;
    float spread;
    float turn_spread;
    float height_spread;
};

struct Warmth {
    float temperature;
    float tint;
};

// --- [FITTING]

struct Knot {
    float at;
    float degrees;
};

struct Facing {
    simd_float3 way;
    simd_float3 color;
    float light;
    float weight;
};

struct Equation {
    simd_float3 factors;
    float value;
    float weight;
};

struct Equations {
    std::array<simd_float3, 3> rows;
    simd_float3 values;
};

struct Cap {
    float light;
    float slope;
};

struct Line {
    float slope;
    float base;
};

struct Fitted {
    simd_float3 way;
    float half_angle;
    float error;
};

struct Shaded {
    simd_float3 toward;
    float spread;
    float half_angle;
    simd_float3 lamp;
    simd_float3 surround;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NUMBERS]

consteval auto rank_of(float share) -> std::uint32_t { return static_cast<std::uint32_t>(std::ranges::distance(shares.begin(), std::ranges::find(shares, share))); }

auto over(float part, float whole) -> float { return whole > 0.0F ? part / whole : 0.0F; }

auto stops_between(float bright, float dark) -> float { return std::log2(std::max(bright, faintest) / std::max(dark, faintest)); }

auto unit(auto way) -> decltype(way) {
    const auto length = simd_length(way);
    return length > 0.0F ? way / length : decltype(way){};
}

auto packed(simd_float3 held) -> packed_float3 { return {.x = held.x, .y = held.y, .z = held.z}; }

auto unpacked(packed_float3 held) -> simd_float3 { return simd_make_float3(held.x, held.y, held.z); }

auto within_degrees(std::span<const Knot> knots, float at) -> float {
    const auto above = std::ranges::upper_bound(knots, at, {}, &Knot::at);
    const auto& next = above == knots.end() ? knots.back() : *above;
    const auto& last = above == knots.begin() ? knots.front() : *std::prev(above);
    return std::lerp(last.degrees, next.degrees, over(at - last.at, next.at - last.at)) * half_turn / 180.0F;
}

// --- [READINGS]

auto read(std::span<const float> table, imaging_light_row row) -> Reading {
    const auto texel = [&](imaging_measured_column column) {
        const auto lanes = table.subspan((std::size_t{row} * imaging_measured_columns + column) * 4U).first<4>();
        return simd_make_float4(lanes[0], lanes[1], lanes[2], lanes[3]);
    };
    const auto amount = texel(imaging_measured_column_amount);
    return {
        .mean = texel(imaging_measured_column_mean),
        .deviation = texel(imaging_measured_column_deviation),
        .least = texel(imaging_measured_column_least),
        .greatest = texel(imaging_measured_column_greatest),
        .place = texel(imaging_measured_column_place),
        .weight = amount.x,
        .pixels = over(amount.y, amount.z)
    };
}

auto parted(const Reading& all, const Reading& inward) -> Parts {
    const simd_float4 sum = all.weight * all.mean;
    const simd_float4 outer = (sum - inward.weight * inward.mean) / outer_share;
    const auto weight = (all.weight - inward.weight) / outer_share;
    return {.inner = {.sum = sum - outer, .weight = all.weight - weight, .whole = all.weight}, .outer = {.sum = outer, .weight = weight, .whole = all.weight}};
}

// --- [PICTURE_ALONE]

auto light_gradient(const Reading& present, const Reading& place) -> Light_gradient {
    constexpr auto narrowest = 1e-6F;
    const simd_float2 spread = 2.0F * present.place.zw;
    const simd_float2 variance = simd_max(spread * spread, simd_make_float2(narrowest, narrowest));
    const simd_float2 shared = 2.0F * present.light() * (place.place.xy - present.place.xy) * simd_make_float2(1.0F, -1.0F);
    const simd_float2 slope = shared / variance;
    return {
        .slope = slope,
        .explained = std::clamp(over(simd_dot(slope, shared), present.deviation.w * present.deviation.w), 0.0F, 1.0F),
        .split = std::min(over(0.5F * simd_length(slope), present.light()), 1.0F)
    };
}

auto picture_direction(const imaging_lighting& settings, const Light_gradient& layout, const Reading& slopes) -> Light_direction {
    constexpr std::array turns{
        Knot{.at = 0.0F, .degrees = 180.0F}, Knot{.at = 0.05F, .degrees = 38.0F}, Knot{.at = 0.1F, .degrees = 23.0F}, Knot{.at = 0.14F, .degrees = 13.0F}, Knot{.at = 0.21F, .degrees = 10.0F}
    };
    constexpr std::array ways{Knot{.at = 0.0F, .degrees = 85.0F}, Knot{.at = 0.05F, .degrees = 31.0F}, Knot{.at = 0.1F, .degrees = 22.0F}, Knot{.at = 0.37F, .degrees = 19.0F}};
    constexpr auto height_spread = 0.35F;
    constexpr auto layout_share = 0.8F;
    constexpr auto telling = 8.0F;
    constexpr auto measured_pixels = 96.0F * 96.0F;
    const simd_float2 rise = slopes.mean.xy;
    const auto steepness = simd_length_squared(rise);
    const auto agreeing = over(steepness * slopes.weight, steepness + simd_length_squared(simd_make_float2(slopes.deviation))) * over(measured_pixels, slopes.pixels);
    const auto shaded = 1.0F - std::exp(-0.5F * agreeing / (telling * telling));
    const simd_float2 pull = (shaded * unit(rise) + layout_share * std::sqrt(layout.explained) * unit(layout.slope)) / (1.0F + layout_share);
    const auto strength = simd_length(pull);
    const simd_float2 turned = std::cos(settings.height) * unit(pull);
    return {
        .toward = unit(simd_make_float3(turned, std::sin(settings.height))), .spread = within_degrees(ways, strength), .turn_spread = within_degrees(turns, strength), .height_spread = height_spread
    };
}

// --- [FACINGS]

auto weighed(std::span<const Facing> faces, std::invocable<const Facing&> auto value) -> float {
    return std::ranges::fold_left(faces, 0.0F, [&](float held, const Facing& face) { return held + face.weight * std::invoke(value, face); });
}

auto faces_of(const imaging_light_weights& light, std::span<const float> facings) -> std::vector<Facing> {
    constexpr auto side = std::size_t{imaging_light_facing_side};
    const auto lanes = [&](std::size_t index) { return facings.subspan(4U * index).first<4>(); };
    const auto seen = std::views::indices(facings.size() / 4U) | std::views::filter([&](std::size_t index) { return lanes(index)[3] > 0.0F; }) | std::ranges::to<std::vector>();
    const auto total = std::ranges::fold_left(seen, 0.0F, [&](float held, std::size_t index) { return held + lanes(index)[3]; });
    const auto faces = seen | std::views::transform([&](std::size_t index) {
        const auto texel = lanes(index);
        const auto along = [](std::size_t cell) static { return static_cast<float>(2U * cell + 1U) / static_cast<float>(side) - 1.0F; };
        const auto across = simd_make_float2(along(index % side), -along(index / side));
        const auto squared = simd_length_squared(across);
        const auto color = simd_make_float3(texel[0], texel[1], texel[2]);
        return Facing{.way = simd_make_float3(2.0F * across, 1.0F - squared) / (1.0F + squared), .color = color, .light = simd_dot(color, unpacked(light.rgb)), .weight = texel[3] / total};
    }) | std::ranges::to<std::vector>();
    const auto mean = weighed(faces, &Facing::light);
    return faces | std::views::transform([mean](Facing face) {
        face.light = over(face.light, mean);
        return face;
    }) | std::ranges::to<std::vector>();
}

auto lit_by_cap(float cosine, float half_angle) -> Cap {
    const auto edge = std::sin(half_angle);
    const auto past = std::clamp((cosine + edge) / (2.0F * edge), 0.0F, 1.0F);
    return {.light = cosine > edge ? cosine : edge * past * past, .slope = past};
}

auto cap_toward(simd_float3 way, float half_angle) {
    return [way, half_angle](const Facing& face) { return lit_by_cap(simd_dot(face.way, way), half_angle).light; };
}

auto line(std::span<const Facing> faces, std::invocable<const Facing&> auto given, std::invocable<const Facing&> auto wanted) -> Line {
    const auto middle = weighed(faces, given);
    const auto level = weighed(faces, wanted);
    const auto varied = weighed(faces, [&](const Facing& face) { return (std::invoke(given, face) - middle) * (std::invoke(given, face) - middle); });
    const auto shared = weighed(faces, [&](const Facing& face) { return (std::invoke(given, face) - middle) * (std::invoke(wanted, face) - level); });
    const auto slope = over(shared, varied);
    return {.slope = slope, .base = level - slope * middle};
}

auto solved(std::ranges::input_range auto equations) -> simd_float3 {
    constexpr auto ridge = 1e-4F;
    const Equations start{.rows = {simd_make_float3(ridge, 0.0F, 0.0F), simd_make_float3(0.0F, ridge, 0.0F), simd_make_float3(0.0F, 0.0F, ridge)}, .values = {}};
    const auto [rows, values] = std::ranges::fold_left(equations, start, [](const Equations& held, const Equation& equation) static {
        const simd_float3 part = equation.weight * equation.factors;
        return Equations{
            .rows = {held.rows[0] + part.x * equation.factors, held.rows[1] + part.y * equation.factors, held.rows[2] + part.z * equation.factors}, .values = held.values + equation.value * part
        };
    });
    const auto first = simd_cross(rows[1], rows[2]);
    return (values.x * first + values.y * simd_cross(rows[2], rows[0]) + values.z * simd_cross(rows[0], rows[1])) / simd_dot(rows[0], first);
}

auto fitted(std::span<const Facing> faces, simd_float3 start, float half_angle) -> Fitted {
    constexpr auto turns = 25U;
    constexpr auto weakest = 1e-4F;
    const auto way = std::ranges::fold_left(std::views::indices(turns), start, [&](simd_float3 held, std::uint32_t) {
        const auto found = line(faces, cap_toward(held, half_angle), &Facing::light);
        const auto step = solved(faces | std::views::transform([&](const Facing& face) {
            const auto cosine = simd_dot(face.way, held);
            const auto seen = lit_by_cap(cosine, half_angle);
            return Equation{.factors = std::max(found.slope, weakest) * seen.slope * (face.way - cosine * held), .value = face.light - found.slope * seen.light - found.base, .weight = face.weight};
        }));
        return unit(held + step);
    });
    const auto found = line(faces, cap_toward(way, half_angle), &Facing::light);
    const auto missed = [&, toward = cap_toward(way, half_angle)](const Facing& face) {
        const auto apart = face.light - found.slope * toward(face) - found.base;
        return apart * apart;
    };
    return {.way = way, .half_angle = half_angle, .error = weighed(faces, missed)};
}

auto shaded_by(std::span<const Facing> faces) -> Shaded {
    constexpr std::array spreads{
        Knot{.at = 0.0F, .degrees = 180.0F},
        Knot{.at = 0.66F, .degrees = 24.0F},
        Knot{.at = 0.81F, .degrees = 17.0F},
        Knot{.at = 0.88F, .degrees = 15.0F},
        Knot{.at = 0.94F, .degrees = 12.0F},
        Knot{.at = 0.98F, .degrees = 7.0F},
        Knot{.at = 0.995F, .degrees = 5.0F}
    };
    constexpr auto sharpness = 3.0F;
    constexpr auto rounding = 1e-6F;
    const auto level = weighed(faces, &Facing::light);
    const auto start = unit(solved(faces | std::views::transform([level](const Facing& face) { return Equation{.factors = face.way, .value = face.light - level, .weight = face.weight}; })));
    const auto fits = half_angles | std::views::transform([&](float half_angle) { return fitted(faces, start, half_angle); }) | std::ranges::to<std::vector>();
    const auto total = weighed(faces, [level](const Facing& face) { return (face.light - level) * (face.light - level); });
    const auto least = std::ranges::min(fits, {}, &Fitted::error).error;
    const auto trust = [&, scale = std::max({least, rounding * total, std::numeric_limits<float>::min()})](const Fitted& fit) { return std::exp(sharpness * (least - fit.error) / scale); };
    const auto way = unit(std::ranges::fold_left(fits, simd_float3{}, [&](simd_float3 held, const Fitted& fit) { return held + trust(fit) * fit.way; }));
    const auto trusted = std::ranges::fold_left(fits, 0.0F, [&](float held, const Fitted& fit) { return held + trust(fit); });
    const auto half_angle = std::ranges::fold_left(fits, 0.0F, [&](float held, const Fitted& fit) { return held + trust(fit) * fit.half_angle; }) / trusted;
    const auto lane = [&](auto channel) { return line(faces, cap_toward(way, half_angle), channel); };
    const auto red = lane([](const Facing& face) static { return face.color.x; });
    const auto green = lane([](const Facing& face) static { return face.color.y; });
    const auto blue = lane([](const Facing& face) static { return face.color.z; });
    return {
        .toward = way,
        .spread = within_degrees(spreads, over(total - least, total)),
        .half_angle = half_angle,
        .lamp = simd_max(simd_make_float3(red.slope, green.slope, blue.slope), simd_float3{}),
        .surround = simd_max(simd_make_float3(red.base, green.base, blue.base), simd_float3{})
    };
}

auto joined(const Light_direction& picture, const Shaded& shape) -> Light_direction {
    constexpr auto flattest = 0.1F;
    const auto trust = [](float spread) static { return 1.0F / (spread * spread); };
    const auto toward = unit(trust(picture.spread) * picture.toward + trust(shape.spread) * shape.toward);
    const auto spread = 1.0F / std::sqrt(trust(picture.spread) + trust(shape.spread));
    return {.toward = toward, .spread = spread, .turn_spread = std::min(spread / std::max(simd_length(simd_make_float2(toward)), flattest), half_turn), .height_spread = spread};
}

// --- [WARMTH]

auto chromaticity(const packed_float3x3& to_xyz, simd_float4 color) -> simd_float2 {
    const simd_float3 mixed = color.x * unpacked(to_xyz.c0) + color.y * unpacked(to_xyz.c1) + color.z * unpacked(to_xyz.c2);
    const auto total = simd_dot(mixed, simd_make_float3(1.0F, 15.0F, 3.0F));
    return simd_make_float2(over(4.0F * mixed.x, total), over(6.0F * mixed.y, total));
}

auto glowing(float mired) -> simd_float2 {
    const auto kelvin = 1e6F / mired;
    const auto squared = kelvin * kelvin;
    return simd_make_float2((0.860117757F + 1.54118254e-4F * kelvin + 1.28641212e-7F * squared) / (1.0F + 8.42420235e-4F * kelvin + 7.08145163e-7F * squared),
        (0.317398726F + 4.22806245e-5F * kelvin + 4.20481691e-8F * squared) / (1.0F - 2.89741816e-5F * kelvin + 1.61456053e-7F * squared));
}

auto warmth(simd_float2 color) -> Warmth {
    constexpr auto coolest = 1e6F / 15000.0F;
    constexpr auto warmest = 1e6F / 1000.0F;
    constexpr auto farthest = 0.05F;
    constexpr auto steps = 8U;
    constexpr auto rounds = 9U;
    const auto apart = [color](float mired) { return simd_length(color - glowing(mired)); };
    const auto nearest = std::ranges::fold_left(std::views::indices(rounds), simd_make_float2(0.5F * (coolest + warmest), 0.5F * (warmest - coolest)), [&](simd_float2 held, std::uint32_t) {
        const auto tried = std::views::indices(steps + 1U) | std::views::transform([=](std::uint32_t step) {
            return std::clamp(held.x + held.y * (2.0F * static_cast<float>(step) / static_cast<float>(steps) - 1.0F), coolest, warmest);
        });
        return simd_make_float2(*std::ranges::min_element(tried, {}, apart), 0.3F * held.y);
    }).x;
    const auto distance = apart(nearest);
    return color.y > 0.0F && distance <= farthest ? Warmth{.temperature = 1e6F / nearest, .tint = std::copysign(distance, color.y - glowing(nearest).y)} : Warmth{};
}

// --- [ANSWER]

auto styled(float mean, float ratio, float split) -> imaging_light_style {
    constexpr auto high = 0.1706F;
    constexpr auto middle = 0.0396F;
    constexpr auto even = 0.42F;
    return mean >= high && ratio <= 2.0F ? imaging_light_style_high_key : mean >= middle && ratio <= 3.0F && split <= even ? imaging_light_style_middle_key : imaging_light_style_low_key;
}

auto answered(const imaging_lighting& settings, std::span<const float> table, std::span<const float> facings) -> imaging_light {
    constexpr auto middle_gray = 0.18F;
    constexpr auto deep_range = 2.5849625F;
    constexpr auto size_spread = 0.19F;
    const auto whole = read(table, imaging_light_row_whole);
    const auto key = read(table, imaging_light_row_key);
    const auto fill = read(table, imaging_light_row_fill);
    const auto span = read(table, imaging_light_row_span);
    const auto [inner, outer] = parted(whole, read(table, imaging_light_row_middle));
    const auto slopes = read(table, imaging_light_row_slopes);
    const auto layout = light_gradient(read(table, imaging_light_row_present), read(table, imaging_light_row_place));
    const auto picture = picture_direction(settings, layout, slopes);
    const auto faces = faces_of(settings.light, facings);
    const auto shape = faces.empty() ? Shaded{.half_angle = std::ranges::fold_left(half_angles, 0.0F, std::plus{}) / static_cast<float>(half_angles.size()),
                                           .lamp = simd_max(simd_make_float3(key.mean - fill.mean), simd_float3{}),
                                           .surround = simd_make_float3(fill.mean)}
                                     : shaded_by(faces);
    const auto way = faces.empty() ? picture : joined(picture, shape);
    const auto seen = chromaticity(settings.to_xyz, key.mean);
    const auto [temperature, tint] = warmth(seen);
    const auto ratio = stops_between(key.light(), fill.light());
    const auto range = stops_between(span.greatest.w, span.least.w);
    const auto split = layout.split * std::min(range / deep_range, 1.0F);
    return {
        .direction = packed(way.toward),
        .turn_spread = way.turn_spread,
        .height_spread = way.height_spread,
        .angular_radius = shape.half_angle,
        .size_spread = faces.empty() ? 0.5F * half_turn : size_spread,
        .lamp = packed(shape.lamp),
        .surround = packed(shape.surround),
        .key = packed(simd_make_float3(key.mean)),
        .fill = packed(simd_make_float3(fill.mean)),
        .ambient = packed(simd_make_float3(read(table, imaging_light_row_ambient).mean)),
        .rim = packed(simd_make_float3(parted(key, read(table, imaging_light_row_middle_key)).outer.mean(simd_float4{}))),
        .temperature = temperature,
        .tint = tint,
        .color_gap = simd_length((seen - chromaticity(settings.to_xyz, whole.mean)) * simd_make_float2(1.0F, 1.5F)),
        .ratio = ratio,
        .range = range,
        .exposure = std::log2(middle_gray) - read(table, imaging_light_row_stops).light(),
        .mean = whole.light(),
        .split = split,
        .backlight = stops_between(outer.mean(whole.mean).w, inner.mean(whole.mean).w),
        .steepest = slopes.greatest.z,
        .style = styled(whole.light(), ratio, split),
        .found = 1U
    };
}

// --- [FOLLOWING]

auto brightest(packed_float3 color) -> float { return std::max({color.x, color.y, color.z}); }

auto gel_through(const shading_light_rig& rig, packed_float3 color) -> shading_light_gel {
    const auto tint = simd_length(unpacked(rig.tint)) > 0.0F ? unpacked(rig.tint) : simd_float3{1.0F, 1.0F, 1.0F};
    const simd_float3 seen = (1.0F - rig.keeps_color) / std::max(brightest(color), faintest) * unpacked(color) * tint;
    return {.color = packed(simd_max(seen + simd_float3{rig.keeps_color, rig.keeps_color, rig.keeps_color}, simd_float3{}))};
}

auto lamps_of(const shading_light_rig& rig, const shading_light_daylight& daylight) -> std::vector<shading_light_rig_lamp> {
    const auto own = data::outcomes::borrowed(rig.lamps.first, rig.lamps.count);
    const auto sun = shading_light_rig_lamp_at(&rig, &daylight, rig.lamps.count);
    const bool sunlit = std::isfinite(sun.stops) && !std::ranges::contains(own, shading_light_rig_role_key, &shading_light_rig_lamp::role);
    const auto sided = [side = rig.mirrored != 0U ? -1.0F : 1.0F](shading_light_rig_lamp lamp) {
        lamp.azimuth *= side;
        return lamp;
    };
    return std::views::concat(std::views::single(sun) | std::views::take(sunlit ? 1 : 0), own | std::views::transform(sided)) | std::ranges::to<std::vector>();
}

auto followed_by(const shading_light_rig& rig, std::span<const shading_light_rig_lamp> own, const imaging_light& light, std::span<const imaging_light_accent> accents)
    -> std::vector<shading_light_rig_lamp> {
    const auto in_role = [&](shading_light_rig_role role) { return data::outcomes::borrowed(std::ranges::find(own, role, &shading_light_rig_lamp::role), own.end()); };
    const auto level = in_role(shading_light_rig_role_key).transform([](const shading_light_rig_lamp& key) static { return key.stops; }).value_or(0.0F);
    const auto stood = [&](shading_light_rig_lamp lamp, simd_float3 toward, float stops, packed_float3 color) {
        lamp.azimuth = std::atan2(toward.x, toward.z);
        lamp.elevation = std::asin(std::clamp(toward.y, -1.0F, 1.0F));
        lamp.stops = stops;
        lamp.temperature = 0.0F;
        lamp.gel = gel_through(rig, color);
        return lamp;
    };
    const auto way = unpacked(light.direction);
    auto standing = own
                    | std::views::transform([&](shading_light_rig_lamp lamp) -> std::optional<shading_light_rig_lamp> {
                          lamp.stops -= level;
                          switch (lamp.role) {
                          case shading_light_rig_role_key:
                              return stood(lamp, way, 0.0F, light.key);
                          case shading_light_rig_role_fill:
                              return stood(lamp, simd_float3{-way.x, 0.0F, way.z}, std::lerp(-light.ratio, lamp.stops, rig.keeps_fill), light.fill);
                          case shading_light_rig_role_rim:
                              return brightest(light.rim) > 0.0F && light.backlight >= backlit ? std::optional{stood(lamp, simd_float3{-way.x, way.y, -way.z}, lamp.stops + light.backlight, light.rim)}
                                                                                               : std::nullopt;
                          case shading_light_rig_role_top:
                              return lamp;
                          case shading_light_rig_role_accent:
                              return std::nullopt;
                          }
                          __builtin_verbose_trap("imaging", "a lamp in no role");
                      })
                    | std::views::join
                    | std::ranges::to<std::vector>();
    standing.append_range(
        accents | std::views::filter([](const imaging_light_accent& accent) static { return brightest(accent.color) > 0.0F; }) | std::views::transform([&](const imaging_light_accent& accent) {
            constexpr auto narrow = 0.296706F;
            const auto form = in_role(shading_light_rig_role_accent).or_else([&] { return in_role(shading_light_rig_role_rim); });
            auto lamp = form ? *form : shading_light_lamp_of(packed_float2{0.0F, 0.0F}, 0.0F, {.x = 1.0F, .y = 1.0F, .z = 1.0F});
            const auto raised = form && form->role == shading_light_rig_role_accent ? form->stops - level : 0.0F;
            const auto across = half_turn * (accent.place.x - 0.5F);
            const auto up = half_turn * (0.5F - accent.place.y);
            lamp.role = shading_light_rig_role_accent;
            lamp.size = form ? form->size : narrow;
            lamp.focus = form ? form->focus : 0.0F;
            return stood(lamp,
                simd_float3{std::cos(up) * std::sin(across), std::sin(up), std::cos(up) * std::cos(across)},
                raised + stops_between(shading_luminance(accent.color), shading_luminance(light.key)),
                accent.color);
        }));
    return standing;
}

// --- [PASSES]

auto accepted(const imaging_lighting& lighting, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto [left, top, right, bottom] = region_of(lighting.region, request.width, request.height);
    const bool shaped =
        std::ranges::any_of(std::array{imaging_light_role_subject, imaging_light_role_normals, imaging_light_role_depth}, [&](imaging_light_role role) { return includes(request.held, role); });
    return sized(request)
        .and_then([&] {
            return every(within("region.left", left, 0.0, right - 1.0),
                within("region.top", top, 0.0, bottom - 1.0),
                within("region.right", right, 1.0, request.width),
                within("region.bottom", bottom, 1.0, request.height));
        })
        .and_then([&] { return supplies(request, imaging_light_role_scene, "scene"); })
        .and_then([&] { return within("facings", shaped ? 1.0 : 0.0, includes(request.wanted, imaging_light_role_facings) ? 1.0 : 0.0, 1.0); })
        .and_then([&] { return within_limits(lighting, lighting.likeness, lighting.settling); });
}

auto scene_rows(const imaging_light_weights& light, std::uint32_t width, std::uint32_t height) -> std::array<imaging_measured, imaging_light_row_count> {
    const auto right = static_cast<std::int32_t>(width);
    const auto bottom = static_cast<std::int32_t>(height);
    const imaging_measured whole{
        .reading = imaging_reading_measures,
        .measures = {.x = imaging_measure_red, .y = imaging_measure_green, .z = imaging_measure_blue, .w = imaging_measure_light},
        .ranged = imaging_measure_light,
        .alpha = shading_color_alpha_premultiplied,
        .light = light,
        .floor = 0x1p-24F,
        .coverage = 1U
    };
    const auto ranked_within = [](imaging_measured row, std::uint32_t low, std::uint32_t high) static {
        row.band = imaging_measured_band_ranks;
        row.low_rank = low;
        row.high_rank = high;
        return row;
    };
    const auto inward = [&](imaging_measured row) {
        row.center = {.left = right / 4, .top = bottom / 4, .right = right - right / 4, .bottom = bottom - bottom / 4};
        row.surround = 1.0F - outer_share;
        return row;
    };
    const auto key = ranked_within(whole, rank_of(0.85F), rank_of(1.0F));
    auto stops = whole;
    stops.stops = 1U;
    auto place = whole;
    place.gain = 1.0F;
    place.ranged_power = 1.0F;
    auto slopes = whole;
    slopes.measures = {.x = imaging_measure_red, .y = imaging_measure_green, .z = imaging_measure_blue, .w = imaging_measure_coverage};
    slopes.ranged = imaging_measure_coverage;
    slopes.alpha = shading_color_alpha_straight;
    return {
        whole,
        key,
        ranked_within(whole, rank_of(0.35F), rank_of(0.6F)),
        ranked_within(whole, rank_of(0.0F), rank_of(0.15F)),
        ranked_within(whole, rank_of(0.05F), rank_of(0.95F)),
        inward(whole),
        inward(key),
        stops,
        whole,
        place,
        slopes
    };
}

auto planned(const imaging_lighting& lighting, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_light_role_readings};
    const auto region = region_of(lighting.region, request.width, request.height);
    const auto [across, down] = region_extent(region);
    const auto halvings = static_cast<std::uint32_t>(std::bit_width((std::max(across, down) - 1U) / std::uint32_t{imaging_light_longest_side}));
    const auto& [width, height, _] = level_of(plane(scheduling_format_any, across, down), halvings).extent;
    const bool kept = halvings == 0U && across == request.width && down == request.height;
    const auto share = [](auto pixels, std::uint32_t side) static { return static_cast<float>(pixels) / static_cast<float>(side); };
    const std::array part{share(region.left, request.width), share(region.top, request.height), share(across, request.width), share(down, request.height)};
    const Record record{lighting};
    const auto small = [&](imaging_light_role role, scheduling_format format) {
        const auto held = plan.supplied(role);
        const auto cut = [&] {
            const auto smaller = plan.scratch(plane(format, width, height));
            fill_levels(plan, held, plane(format, across, down), {{.halvings = halvings, .target = smaller, .mip = 0U}}, {.reduction = imaging_pyramid_reduction_mean, .region = region});
            return smaller;
        };
        return kept || held == Resource::none ? held : cut();
    };
    const auto steadied = [&](imaging_light_role role, std::uint32_t pair, const scheduling_resource& content, std::invocable<const scheduling_resource&> auto made) -> void {
        const auto finished = as_role(role, content);
        const imaging_followed following{
            .elapsed = lighting.elapsed,
            .rise = lighting.settling,
            .fall = lighting.settling,
            .least = std::numeric_limits<float>::lowest(),
            .most = std::numeric_limits<float>::max(),
            .picture = role == imaging_light_role_facings ? 1U : 0U
        };
        plan.deliver(role, lighting.settling > 0.0F ? followed(plan, std::invoke(made, content), finished, pair, following) : std::invoke(made, finished));
    };
    const auto scene = small(imaging_light_role_scene, scheduling_format_rgba16_float);
    const auto subject = small(imaging_light_role_subject, scheduling_format_r16_float);
    const auto present = plan.holds(imaging_light_role_present) ? small(imaging_light_role_present, scheduling_format_rgba16_float) : scene;
    const auto placed_here = [=](const imaging_measured& row) { return placed(row, width, height); };
    const auto rows = scene_rows(lighting.light, width, height) | std::views::transform(placed_here) | std::ranges::to<std::vector>();
    const auto readings = [&](const scheduling_resource& content) {
        const auto pixels = plane(scheduling_format_rgba32_float, width, height);
        const imaging_ranks wanted{.shares = shares.data(), .count = shares.size(), .order = imaging_ranks_order_first, .lanes = 0U};
        auto light_alone = rows.front();
        light_alone.settings.measures = {.x = imaging_measure_light, .y = imaging_measure_light, .z = imaging_measure_light, .w = imaging_measure_light};
        const auto ranks = ranked(plan, {.pictures = {.picture = scene, .selection = subject}, .reading = light_alone}, pixels, wanted, rank_table(wanted));
        const auto slopes = plan.run({.function = "imaging_light_slopes"}, plane(scheduling_format_rgba16_float, width, height), {.resources = {present}, .records = {record}});
        const std::span all{rows};
        const auto taken = [&](const Measured_pictures& pictures, Resource table, std::uint32_t first, std::uint32_t count) {
            return measured_rows(plan, pictures, all.subspan(first, count), table, first);
        };
        const auto lit = taken({.picture = scene, .ranks = ranks, .selection = subject}, plan.result(content), 0U, imaging_light_row_present);
        const auto standing = taken({.picture = present, .selection = subject}, lit, imaging_light_row_present, 2U);
        return taken({.picture = slopes, .selection = subject}, standing, imaging_light_row_slopes, 1U);
    };
    const auto facings = [&](const scheduling_resource& content) {
        const auto shape = [&](imaging_light_role role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
        const auto normals = plan.run({.function = "imaging_light_normals"},
            plane(scheduling_format_rgba16_float, width, height),
            {.resources = {scene, subject, shape(imaging_light_role_normals), shape(imaging_light_role_depth)}, .records = {record, Record{part}}});
        return plan.run({.function = "imaging_light_facings", .weight = static_cast<float>(width * height)}, content, {.resources = {scene, normals}});
    };
    steadied(imaging_light_role_readings, 0U, plane(scheduling_format_rgba32_float, imaging_measured_columns, imaging_light_row_count), readings);
    std::ranges::for_each(std::views::repeat(plane(scheduling_format_rgba32_float, imaging_light_facing_side, imaging_light_facing_side), plan.wants(imaging_light_role_facings) ? 1U : 0U),
        [&](const scheduling_resource& content) { steadied(imaging_light_role_facings, 1U, content, facings); });
    return plan;
}

}

#pragma clang assume_nonnull end

// --- [INTERFACE]

extern "C" auto imaging_lighting_plan(const imaging_lighting* lighting, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return accepted(*lighting, *request).transform([&] { return planned(*lighting, *request); }); }, storage, size, refusal);
}

extern "C" auto imaging_light_read(const imaging_lighting* lighting, const float* readings, const float* facings, imaging_light* light) noexcept -> void {
    constexpr auto lanes = 4UZ;
    const auto table = data::outcomes::borrowed(readings, lanes * imaging_measured_columns * imaging_light_row_count);
    const auto faces = data::outcomes::borrowed(facings, lanes * imaging_light_facing_side * imaging_light_facing_side);
    *light = read(table, imaging_light_row_whole).weight > 0.0F
                 ? answered(*lighting, table, faces)
                 : imaging_light{.direction = {.x = 0.0F, .y = 0.0F, .z = 1.0F}, .turn_spread = half_turn, .height_spread = 0.5F * half_turn, .size_spread = 0.5F * half_turn};
}

extern "C" auto imaging_rig_follow(const shading_light_rig* rig,
    const shading_light_daylight* daylight,
    const imaging_light* light,
    const imaging_light_accent* accents,
    std::size_t accent_count,
    std::uint32_t most,
    shading_light_rig_lamp* lamps,
    shading_light_rig_card* cards) noexcept -> shading_light_rig {
    return scheduling::contain([&] -> std::expected<shading_light_rig, scheduling::Failure> {
        const auto own = lamps_of(*rig, *daylight);
        const bool turned = light->steepest > 0.0F;
        const auto standing = turned ? followed_by(*rig, own, *light, data::outcomes::borrowed(accents, accent_count)) : std::vector<shading_light_rig_lamp>{};
        const auto count = std::min(standing.size(), std::size_t{most});
        std::ranges::copy_n(standing.begin(), static_cast<std::ptrdiff_t>(count), data::outcomes::borrowed(lamps, count).begin());
        const auto key = data::outcomes::borrowed(std::ranges::find(own, shading_light_rig_role_key, &shading_light_rig_lamp::role), own.end());
        const auto side = rig->mirrored != 0U ? -1.0F : 1.0F;
        const auto turn = turned ? std::atan2(light->direction.x, light->direction.z) - key.transform([](const shading_light_rig_lamp& lamp) static { return lamp.azimuth; }).value_or(0.0F) : 0.0F;
        std::ranges::transform(data::outcomes::borrowed(rig->cards.first, rig->cards.count), data::outcomes::borrowed(cards, rig->cards.count).begin(), [=](shading_light_rig_card card) {
            card.azimuth = side * card.azimuth + turn;
            return card;
        });
        const auto even = [&] { return shading_light_sky{.level = 1.0F, .horizon = 1.0F, .ground = 1.0F, .gel = gel_through(*rig, light->key)}; };
        const auto around = [&] {
            const auto level = over(shading_luminance(light->ambient), shading_luminance(light->key));
            return shading_light_sky{.level = level, .horizon = rig->sky.horizon, .ground = rig->sky.ground, .gel = gel_through(*rig, light->ambient)};
        };
        auto followed = *rig;
        followed.illuminance = shading_light_rig_exposed(rig, daylight).illuminance;
        followed.mirrored = 0U;
        followed.sky = !turned ? even() : rig->sky.level > 0.0F ? around() : rig->sky;
        followed.sky.sun = 0.0F;
        followed.lamps = {.first = lamps, .count = static_cast<std::uint32_t>(count)};
        followed.cards = {.first = cards, .count = rig->cards.count};
        followed.gradient = {};
        followed.rim.amount = 0.0F;
        return followed;
    }).value_or(*rig);
}

}
