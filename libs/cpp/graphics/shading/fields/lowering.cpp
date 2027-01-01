#include "lowering.h"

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
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/vectors.hxx"

#include "control.h"
#include "evaluation.h"
#include "field.h"
#include "members.hxx"
#include "noise.h"
#include "ornament.h"
#include "paths.h"
#include "pictures.h"
#include "preparation.h"
#include "scatter.h"
#include "section.h"
#include "shapes.h"
#include "values.h"
#include "visits.hxx"

#pragma clang assume_nonnull begin

namespace {

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::find;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;
using graphics::shading::bytes_in;
using graphics::shading::Field_rows;
using graphics::shading::store;
using graphics::shading::stored_at;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array reaches{field_reach_texel, field_reach_piece, field_reach_surface};

// --- [TYPES] ---------------------------------------------------------------------------

struct Followed {
    field_control control;
    std::vector<field_knot> measured;

    auto knots() const [[clang::lifetimebound]] -> std::span<const field_knot> {
        const auto& rows = control.response.knots;
        return measured.empty() ? borrowed(rows) : std::span{measured};
    }

    auto field() const -> std::size_t { return control.field - 1UZ; }
};

struct Planned {
    std::vector<std::byte> record;
    std::vector<std::vector<std::byte>> lists;
    std::vector<std::size_t> inputs;
    std::vector<Followed> own;
    std::expected<void, field_lowered> valid;
    std::size_t source;
    std::optional<field_value> constant;
    std::uint32_t type;
    std::reference_wrapper<const field_type> layout;
    std::uint32_t result{};
    std::size_t followers{};
    bool pieces{};
    bool moving{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BYTES]

auto bytes_of(const void* _Nullable first [[clang::lifetimebound]], std::size_t length) -> std::span<const std::byte> { return borrowed(static_cast<const std::byte*>(first), length); }

auto bytes_of(void* _Nullable first [[clang::lifetimebound]], std::size_t length) -> std::span<std::byte> { return borrowed(static_cast<std::byte*>(first), length); }

template <typename Record>
constexpr auto loaded = [](const void* record) static -> Record { return stored_at<Record>(bytes_of(record, sizeof(Record))); };

auto place_in(const auto& rows, auto found) -> std::size_t { return static_cast<std::size_t>(std::ranges::distance(std::ranges::begin(rows), found)); }

auto per_lane(auto fn) -> packed_float4 { return {fn(0UZ), fn(1UZ), fn(2UZ), fn(3UZ)}; }

auto nonzero(packed_float2 value) -> bool { return value.x != 0.0F || value.y != 0.0F; }

auto nonzero(packed_float3 value) -> bool { return value.x != 0.0F || value.y != 0.0F || value.z != 0.0F; }

// --- [CONSTANTS]

auto routed(packed_float4 levels, field_lane lane) -> packed_float4 {
    const auto alone = [](float level) static { return packed_float4{level, level, level, level}; };
    switch (lane) {
    case field_lane_x:
    case field_lane_y:
    case field_lane_z:
    case field_lane_w:
        return alone(levels[std::to_underlying(lane)]);
    case field_lane_each:
        return levels;
    case field_lane_luminance:
        return alone(shading_luminance({.x = levels.x, .y = levels.y, .z = levels.z}));
    }
    __builtin_verbose_trap("fields", "a control follows a lane no case names");
}

auto passed(field_repeat past, float share) -> float {
    switch (past) {
    case field_repeat_continued:
        return share;
    case field_repeat_held:
        return std::clamp(share, 0.0F, 1.0F);
    case field_repeat_repeated:
        return share - std::floor(share);
    case field_repeat_mirrored:
        return 1.0F - std::fabs(share - 2.0F * std::floor(0.5F * share) - 1.0F);
    }
    __builtin_verbose_trap("fields", "a ramp goes on past its ends in a way no case names");
}

auto ramped(const field_ramp& ramp, float level) -> packed_float4 {
    const float whole = std::hypot(ramp.end.x - ramp.start.x, ramp.end.y - ramp.start.y, ramp.end.z - ramp.start.z);
    const float share = passed(ramp.past, whole > 0.0F ? level / whole : level >= 0.0F ? 1.0F : 0.0F);
    return {ramp.past == field_repeat_continued || whole <= 0.0F ? level : share * whole, share, 0.0F, 0.0F};
}

// --- [KINDS]

template <typename Record>
auto kind_of(const auto& name) -> field_type {
    const auto members = field_members<Record>();
    return {.name = std::data(name), .size = sizeof(Record), .members = members.data(), .member_count = members.size()};
}

auto farthest(packed_float2 extent) -> float { return extent.x > 0.0F && extent.y > 0.0F ? std::hypot(extent.x, extent.y) : std::numeric_limits<float>::infinity(); }

auto layout_of(field_kind selected) -> const field_type& {
    [[clang::no_destroy]] static const auto listed = [] static {
#define FIELD_LAYOUT(name) kind_of<field_##name>("field_" #name),
        std::array layouts{FIELD_KINDS(FIELD_LAYOUT)};
#undef FIELD_LAYOUT
        const auto type = [&](field_kind kind) -> field_type& { return layouts[std::to_underlying(kind) - 1U]; };
        type(field_kind_value).constant = [](const void* record, const packed_float4*, std::size_t, packed_float4* value) -> std::uint32_t {
            *value = loaded<field_value>(record).value;
            return 1U;
        };
        type(field_kind_time).derived = 1U;
        type(field_kind_time).constant = [](const void* record, const packed_float4* inputs, std::size_t count, packed_float4* value) -> std::uint32_t {
            const packed_float4 clock = borrowed(inputs, count)[0];
            const auto moved = field_time_moved(loaded<field_time>(record), clock.x, clock.z);
            *value = moved;
            return moved.z == 0.0F;
        };
        type(field_kind_time).moving = [](const void* record) -> std::uint32_t { return loaded<field_time>(record).pace != 0.0F; };
        type(field_kind_ramp).constant = [](const void* record, const packed_float4* inputs, std::size_t count, packed_float4* value) -> std::uint32_t {
            const auto held = loaded<field_ramp>(record);
            *value = ramped(held, borrowed(inputs, count)[0].x);
            return held.along != 0U;
        };
        type(field_kind_combination).derived = 1U;
        type(field_kind_combination).constant = [](const void* record, const packed_float4* inputs, std::size_t count, packed_float4* value) -> std::uint32_t {
            const auto held = loaded<field_combination>(record);
            const auto given = borrowed(inputs, count);
            const auto first = routed(given[0], held.first_lane);
            const auto second = held.second != 0U ? routed(given[1], held.second_lane) : held.other;
            const auto mask = held.mask != 0U ? routed(given[2], held.mask_lane) : packed_float4{1.0F, 1.0F, 1.0F, 1.0F};
            *value =
                per_lane([&](std::size_t index) { return std::lerp(first[index], field_combination_joined(held.operation, first[index], second[index], held.softness), held.share * mask[index]); });
            return 1U;
        };
        type(field_kind_picture).reach = [](const void* record, packed_float2 extent) -> float {
            const auto held = loaded<field_picture>(record);
            const bool plain = held.picture.form != field_picture_form_volume && !nonzero(held.place.turn) && held.sampling != field_sampling_fixed && (held.extent.x <= 0.0F || held.extent.y <= 0.0F);
            const float anywhere = farthest(extent);
            const float moved = !nonzero(packed_float2{held.place.origin.x, held.place.origin.y}) ? 0.0F
                                : std::isfinite(anywhere)                                         ? std::hypot(held.place.origin.x * extent.x, held.place.origin.y * extent.y)
                                                                                                  : anywhere;
            return plain ? std::min(moved, anywhere) : anywhere;
        };
        type(field_kind_touches).moving = [](const void* record) -> std::uint32_t { return loaded<field_touches>(record).touches.count != 0U; };
        type(field_kind_shape).pictured = [](const void* record) -> std::uint32_t {
            const auto figures = loaded<field_shape>(record).figures;
            return std::ranges::any_of(borrowed(figures), [](const field_figure& figure) static { return figure.shape.operation == shading_distance_field_picture; });
        };
        static constexpr std::array stroke_members{field_member{.kind = field_member_kind_made, .offset = offsetof(field_stroke, waypoints), .size = sizeof(field_waypoint)}};
        auto& path = type(field_kind_stroke);
        path.members = stroke_members.data();
        path.member_count = stroke_members.size();
        path.made = [](const void* record, void* _Nullable bytes) -> field_made {
            const auto stroke = loaded<field_stroke>(record);
            const std::size_t length = field_tree_size(stroke.waypoints.first, stroke.waypoints.count);
            std::ranges::for_each(borrowed(static_cast<field_tree*>(bytes), length == 0UZ ? 0UZ : 1UZ),
                [&](field_tree& tree) { field_tree_write(stroke.waypoints.first, stroke.waypoints.count, stroke.corner, &tree); });
            return {.bytes = length, .reason = length == 0UZ && stroke.waypoints.count != 0U ? std::uint32_t{field_refusal_capacity} : 0U, .count = stroke.waypoints.count};
        };
        type(field_kind_noise).moving = [](const void* record) -> std::uint32_t {
            const auto noise = loaded<field_noise>(record);
            return noise.evolution != 0.0F || nonzero(noise.drift);
        };
        type(field_kind_scatter).moving = [](const void* record) -> std::uint32_t {
            const auto scatter = loaded<field_scatter>(record);
            const auto& elements = scatter.elements;
            return nonzero(elements.attitude.rate) || (elements.wander != 0.0F && elements.wander_rate != 0.0F) || elements.lifetime > 0.0F || nonzero(scatter.drift);
        };
        type(field_kind_ornament).made = field_ornament_made;
        return layouts;
    }();
    return listed[std::to_underlying(selected) - 1U];
}

// --- [ANSWERS]

auto stirred(packed_float4 from, packed_float4 to, float share, field_blend blend) -> packed_float4 {
    const auto even = [&] {
        const auto start = shading_rgb_to_oklab({.x = from.x, .y = from.y, .z = from.z});
        const auto end = shading_rgb_to_oklab({.x = to.x, .y = to.y, .z = to.z});
        return shading_oklab_to_rgb({.x = std::lerp(start.x, end.x, share), .y = std::lerp(start.y, end.y, share), .z = std::lerp(start.z, end.z, share)});
    };
    const auto pigment = [&] {
        const auto add = [&](simd_float3 sum, const auto& band) {
            const auto& [color, weight] = band;
            const auto reflected = [&](packed_float4 value) {
                const float light = simd_dot(graphics::shading::unpacked(color), value.xyz);
                const float held = std::clamp(light, 1.0e-3F, 1.0F);
                return std::pair{(1.0F - held) * (1.0F - held) / (2.0F * held), light - held};
            };
            const auto [start, low] = reflected(from);
            const auto [end, high] = reflected(to);
            const float ratio = std::lerp(start, end, share);
            const float level = 1.0F / (ratio + 1.0F + std::sqrt(ratio * (ratio + 2.0F))) + std::lerp(low, high, share);
            return sum + level * graphics::shading::unpacked(weight);
        };
        const auto bands = std::views::zip(std::span{shading_band_colors}, std::span{shading_band_weights});
        return graphics::shading::packed(std::ranges::fold_left(bands, simd_float3{}, add));
    };
    const auto color = blend == field_blend_pigment ? pigment() : even();
    return {color.x, color.y, color.z, std::lerp(from.w, to.w, share)};
}

auto between(std::span<const field_knot> knots, field_blend blend, float at) -> packed_float4 {
    const std::size_t after = place_in(knots, std::ranges::upper_bound(knots, at, {}, &field_knot::at));
    const auto drawn = [&] -> packed_float4 {
        const auto& from = knots[after - 1UZ];
        const auto& to = knots[after];
        const float span = to.at - from.at;
        const float share = (at - from.at) / span;
        const auto joined = [&](const field_knot& left, const field_knot& right) -> simd_float4 {
            const float reach = right.at - left.at;
            const auto tangent = [&] -> simd_float4 {
                const float scale = span / reach;
                const float weight = 1.0F / (1.0F + scale);
                const simd_float4 rise = to.value - from.value;
                const simd_float4 delta = right.value - left.value;
                const auto magnitude = simd_abs(rise);
                const auto other = simd_abs(delta) * scale;
                const auto limit = simd_min(simd_min(magnitude, other), 0.5F * (other * (1.0F - weight) + magnitude * weight));
                return per_lane([&](std::size_t lane) {
                    const float slope = std::isfinite(other[lane]) ? limit[lane] : magnitude[lane];
                    const bool same = (rise[lane] > 0.0F && delta[lane] > 0.0F) || (rise[lane] < 0.0F && delta[lane] < 0.0F);
                    return (same ? std::copysign(2.0F * slope, rise[lane]) : 0.0F) - rise[lane];
                });
            };
            return reach > 0.0F ? tangent() : simd_float4{};
        };
        const auto smooth = [&] {
            const auto entering = joined(knots[after > 1UZ ? after - 2UZ : 0UZ], from);
            const auto leaving = joined(to, knots[std::min(after + 1UZ, knots.size() - 1UZ)]);
            return share * (1.0F - share) * (entering - share * (entering + leaving));
        };
        const auto linear = [&] { return (1.0F - share) * from.value + share * to.value; };
        switch (blend) {
        case field_blend_step:
            return from.value;
        case field_blend_linear:
            return linear();
        case field_blend_smooth:
            return linear() + smooth();
        case field_blend_perceptual:
        case field_blend_pigment:
            return share <= 0.0F ? from.value : share >= 1.0F ? to.value : stirred(from.value, to.value, share, blend);
        }
        __builtin_verbose_trap("fields", "a response blends in a way no case names");
    };
    return after == 0UZ ? knots.front().value : after == knots.size() ? knots.back().value : drawn();
}

auto store(std::span<std::byte> record, const field_control& control, packed_float4 values) -> void {
    const auto word = [&](float value) -> std::uint32_t {
        switch (control.scalar) {
        case parameter_scalar_float32:
            return std::bit_cast<std::uint32_t>(value);
        case parameter_scalar_int32:
            return std::bit_cast<std::uint32_t>(static_cast<std::int32_t>(std::rint(value)));
        case parameter_scalar_uint32:
        case parameter_scalar_uint16:
        case parameter_scalar_uint8:
            return static_cast<std::uint32_t>(std::max(std::rint(value), 0.0F));
        case parameter_scalar_float16:
            return std::bit_cast<std::uint16_t>(static_cast<_Float16>(value));
        }
        __builtin_verbose_trap("fields", "a control holds a number no case names");
    };
    const auto bounded = [&](float value) { return control.mask != 0U ? combined_answer(value, control) : control.least < control.most ? std::clamp(value, control.least, control.most) : value; };
    const std::size_t size = parameter_scalar_size(control.scalar);
    std::ranges::for_each(std::views::indices(std::size_t{control.lanes}), [&](std::size_t lane) {
        const std::uint32_t encoded = word(bounded(values[lane]));
        std::ranges::copy(bytes_in(encoded).first(size), record.subspan(control.offset + lane * size).begin());
    });
}

auto answered(const Followed& found, packed_float4 levels) -> packed_float4 {
    const field_control& control = found.control;
    auto response = control.response;
    response.knots.first = found.knots().data();
    const auto level = response.measure == field_measure_value || response.knots.count == 0U ? routed(levels, control.lane) : packed_float4{0.5F, 0.5F, 0.5F, 0.5F};
    return field_response_at(response, level);
}

// --- [LAYOUTS]

auto members_of(const field_type& type [[clang::lifetimebound]]) -> std::span<const field_member> { return borrowed(type.members, type.member_count); }

auto members_of(const field_type& type [[clang::lifetimebound]], field_member_kind kind) {
    return members_of(type) | std::views::filter([kind](const field_member& held) { return held.kind == kind; });
}

// --- [CONTROLS]

auto laned(const field_control& control) -> bool {
    const auto& knots = control.response.knots;
    return control.lanes - 1U < 4U && parameter_scalar_size(control.scalar) != 0U && control.lane <= field_lane_luminance && control.reach <= field_reach_surface
           && control.response.blend <= field_blend_perceptual && control.response.measure <= field_measure_piece && (knots.count == 0U || knots.first != nullptr);
}

template <typename Byte>
auto row_of(std::span<Byte> record, std::span<const field_list> lists, const field_control& control) -> std::optional<std::span<Byte>> {
    const auto row = [&](const field_list& list) -> std::span<Byte> {
        const auto first = std::size_t{control.row} * list.size;
        const auto rows = bytes_of(list.rows, control.row < list.count ? first + list.size : 0UZ);
        return first < rows.size() ? rows.subspan(first) : std::span<std::byte>{};
    };
    const auto held = control.rows == 0U ? record : find(lists, control.rows, &field_list::place).transform(row).value_or(std::span<Byte>{});
    return laned(control) && control.end() <= held.size() ? std::optional{held} : std::nullopt;
}

struct Quantiles {
    std::array<double, field_distribution_bins + 1UZ> counts{};
    double least;
    double most;

    explicit Quantiles(const field_distribution& source)
        : least{source.count != 0U ? double{float_of(~source.below)} : 0.0}, most{source.count != 0U ? double{float_of(source.above)} : 0.0} {
        const auto bins = std::span{source.bins}.first(source.count != 0U ? std::size_t{field_distribution_bins} : 0UZ);
        std::inclusive_scan(bins.begin(), bins.end(), std::next(counts.begin()), std::plus<double>{}, 0.0);
    }

    auto operator()(float share) const -> float {
        const double wanted = std::clamp(double{share}, 0.0, 1.0) * counts.back();
        const auto through = std::span{counts}.subspan<1>();
        const auto bin = place_in(through, std::ranges::lower_bound(through, wanted));
        const double width = through[bin] - counts[bin];
        const double inside = width > 0.0 ? (wanted - counts[bin]) / width : 0.0;
        return static_cast<float>(std::lerp(least, most, (static_cast<double>(bin) + inside) / static_cast<double>(through.size())));
    }
};

auto following(const field_graph& graph, field_control control) -> Followed {
    const auto matches = [&](const field_measurement& held) { return held.field == control.field && held.measure == control.response.measure && borrowed(held.distribution).has_value(); };
    const auto resolved = [&](const field_measurement& held) {
        const Quantiles value{*held.distribution};
        const auto knots = borrowed(control.response.knots);
        control.response.measure = field_measure_value;
        const auto mapped = [&](const field_knot& knot) { return field_knot{.at = value(knot.at), .value = knot.value}; };
        return Followed{.control = control, .measured = knots | std::views::transform(mapped) | std::ranges::to<std::vector>()};
    };
    control.response.measure = control.response.knots.count > 1U ? control.response.measure : field_measure_value;
    const auto measured = control.response.measure != field_measure_value ? find(borrowed(graph.measurements, graph.measurement_count), matches) : std::nullopt;
    return measured ? resolved(*measured) : Followed{.control = control};
}

auto check_followed(const Followed& found) -> std::expected<void, field_lowered> {
    const field_control& control = found.control;
    return require(control.rows == 0U, field_lowered{.refusal = field_refusal_list, .field = control.field, .entry = control.rows, .part = control.row}).and_then([&] {
        return require(
            control.response.measure == field_measure_value, field_lowered{.refusal = field_refusal_distribution, .field = control.field, .reason = std::to_underlying(control.response.measure)});
    });
}

// --- [PLANNING]

auto planned(const field_graph& graph [[clang::lifetimebound]], const std::vector<Planned>& before, std::size_t index) -> std::expected<Planned, field_lowered> {
    const field_node& node = borrowed(graph.fields, graph.field_count)[index];
    const auto refused = [index](field_refusal cause) { return field_lowered{.refusal = cause, .field = static_cast<std::uint32_t>(index + 1UZ)}; };
    const auto check = [&](const field_type& type) -> std::expected<Planned, field_lowered> {
        const auto raw = bytes_of(node.record, type.size);
        const auto members = members_of(type);
        const auto controls = borrowed(node.controls, node.control_count);
        const auto supplied = [&](const field_member& member) {
            return member.kind == field_member_kind_rows || member.kind == field_member_kind_authored || (member.kind == field_member_kind_made && node.type == field_kind_stroke);
        };
        const auto contained = [&](const field_member& member) {
            const auto fits = [&](std::size_t width) {
                const auto end = member.offset + width;
                const auto overwrites = [&](const field_control& control) { return control.rows == 0U && control.offset < end && member.offset < control.end(); };
                return end <= raw.size() && std::ranges::none_of(controls, overwrites);
            };
            switch (member.kind) {
            case field_member_kind_field:
                return fits(sizeof(std::uint32_t)) && stored_at<std::uint32_t>(raw, member.offset) <= index;
            case field_member_kind_basis:
            case field_member_kind_surface:
                return member.offset + sizeof(std::uint32_t) <= raw.size();
            case field_member_kind_laid:
                return member.offset + std::size_t{member.size} <= raw.size();
            case field_member_kind_picture:
                return fits(sizeof(field_picture_slot));
            case field_member_kind_made:
            case field_member_kind_rows:
            case field_member_kind_authored: {
                const auto available = [&] {
                    const auto list = stored_at<Field_rows>(raw, member.offset);
                    return list.count == 0U || (member.size != 0U && list.first != nullptr);
                };
                return fits(sizeof(Field_rows)) && (member.kind != field_member_kind_made || type.made != nullptr) && (!supplied(member) || available());
            }
            }
        };
        const auto listed = [&](const field_member& member) {
            const auto list = stored_at<Field_rows>(raw, member.offset);
            return borrowed(list.first).transform([&](std::byte& first) { return field_list{.rows = &first, .place = member.offset + 1U, .count = list.count, .size = member.size}; });
        };
        const bool complete = raw.size() == type.size && members.size() == type.member_count && controls.size() == node.control_count && std::ranges::all_of(members, contained);
        const auto needed = [&](const field_member& member) { return supplied(member) && std::ranges::contains(controls, member.offset + 1U, &field_control::rows); };
        auto lists = complete ? members | std::views::filter(needed) | std::views::transform(listed) | std::views::join | std::ranges::to<std::vector>() : std::vector<field_list>{};
        const auto ordered = [&](const field_control& control) { return control.field - 1U < index && row_of(raw, lists, control).has_value(); };
        const auto build = [&] {
            Planned plan{.record = std::ranges::to<std::vector>(raw), .source = index, .type = node.type, .layout = type};
            const auto written = [&](const field_list& list) {
                return std::ranges::any_of(controls, [&](const field_control& control) { return control.rows == list.place && before[control.field - 1UZ].constant.has_value(); });
            };
            std::ranges::for_each(lists | std::views::filter(written), [&](field_list& list) {
                plan.lists.push_back(std::ranges::to<std::vector>(bytes_of(list.rows, std::size_t{list.count} * list.size)));
                list.rows = plan.lists.back().data();
                store(plan.record, list.place - 1U, list.rows);
            });
            const auto number = [&](const field_member& held) { return stored_at<std::uint32_t>(plan.record, held.offset); };
            const bool in_piece =
                std::ranges::any_of(members_of(type, field_member_kind_basis), [&](const field_member& held) { return number(held) == field_basis_stock || number(held) == field_basis_piece; });
            const auto reach_of = [&](const field_control& control) {
                const auto lays = [&](const field_member& held) { return control.rows == 0U && control.offset - held.offset < held.size; };
                const bool laid = control.reach == field_reach_piece || std::ranges::any_of(members_of(type, field_member_kind_laid), lays);
                const auto once = in_piece || before[control.field - 1UZ].pieces ? field_reach_piece : field_reach_surface;
                return control.reach == field_reach_surface ? field_reach_surface : laid ? once : field_reach_texel;
            };
            const auto settle = [&](const Followed& found, packed_float4 value) {
                std::ranges::for_each(row_of(std::span{plan.record}, lists, found.control), [&](std::span<std::byte> row) { store(row, found.control, answered(found, value)); });
            };
            std::ranges::for_each(controls, [&](const field_control& control) {
                const Planned& source = before[control.field - 1UZ];
                Followed found = following(graph, control);
                found.control.reach = reach_of(control);
                source.constant.has_value() ? settle(found, source.constant->value) : plan.own.push_back(std::move(found));
            });
            plan.inputs = members_of(type, field_member_kind_field)
                          | std::views::transform(number)
                          | std::views::filter([](std::uint32_t held) static { return held != 0U; })
                          | std::views::transform([](std::uint32_t held) static { return std::size_t{held - 1U}; })
                          | std::ranges::to<std::vector>();
            const auto reads = std::views::concat(controls | std::views::transform([](const field_control& control) static { return control.field - 1UZ; }), plan.inputs);
            struct Dependencies {
                std::optional<std::size_t> source;
                bool pieces{};
                bool moving{};
            };

            const auto dependencies = std::ranges::fold_left(reads, Dependencies{}, [&](const Dependencies& held, std::size_t field) {
                const auto& input = before[field];
                const bool shared = type.derived != 0U && held.source.value_or(input.source) == input.source;
                return Dependencies{
                    .source = input.constant ? held.source : std::optional{shared ? input.source : index}, .pieces = held.pieces || input.pieces, .moving = held.moving || input.moving
                };
            });
            const auto folded = [&] -> std::optional<field_value> {
                const packed_float4 now{graph.time, 0.0F, graph.shutter, 0.0F};
                const auto input_value = [&](const field_member& held) { return number(held) != 0U ? before[number(held) - 1UZ].constant->value : now; };
                const auto given = members_of(type, field_member_kind_field) | std::views::transform(input_value) | std::ranges::to<std::vector>();
                field_value result{};
                return type.constant(plan.record.data(), given.data(), given.size(), &result.value) != 0U ? std::optional{result} : std::nullopt;
            };
            const auto overflows = [&] {
                const auto elements = stored_at<field_scatter>(plan.record).elements;
                const auto radius = [](const graphics::shading::Element_seen& element) static { return graphics::shading::Element_reach{.radius = element.size, .swept = 0.0F}; };
                return graphics::shading::Walk{.scatter = elements, .ends = graphics::shading::largest_elements(elements), .reach = radius}.visits() > float{shading_scatter_visits};
            };
            const bool spaced =
                plan.type != field_kind_scatter || std::ranges::any_of(plan.own, [](const Followed& found) static { return found.control.offset == offsetof(field_scatter, elements.spacing); });
            plan.constant = !dependencies.source && type.constant != nullptr ? folded() : std::nullopt;
            plan.valid = each(plan.own, check_followed).and_then([&] { return require(spaced || !overflows(), refused(field_refusal_visits)); });
            plan.source = dependencies.source.value_or(index);
            plan.pieces = !plan.constant && (in_piece || dependencies.pieces || std::ranges::contains(members, field_member_kind_surface, &field_member::kind));
            plan.moving = dependencies.moving || (type.moving != nullptr && type.moving(plan.record.data()) != 0U);
            std::ranges::for_each(plan.constant, [&](const field_value& value) {
                plan.record.assign_range(bytes_in(value));
                plan.inputs.clear();
                plan.type = field_kind_value;
                plan.layout = layout_of(field_kind_value);
            });
            return plan;
        };
        return require(complete && std::ranges::all_of(controls, ordered), refused(field_refusal_order)).transform(build);
    };
    return present(graphics::shading::field_layout(node.type, borrowed(graph.added, graph.added_count)), refused(field_refusal_type)).and_then(check);
}

// --- [READINGS]

struct Readings {
    std::span<const Planned> plans;
    std::span<const Followed> roots;

    auto count() const -> std::size_t { return reaches.size() * plans.size(); }

    auto of(std::size_t field, field_reach reach) const -> std::size_t { return plans[field].constant ? field : field + plans.size() * place_in(reaches, std::ranges::find(reaches, reach)); }

    auto field(std::size_t reading) const -> std::size_t { return reading % plans.size(); }

    auto number(std::size_t reading) const -> std::uint32_t { return static_cast<std::uint32_t>(field(reading) + 1UZ); }

    auto reach(std::size_t reading) const -> field_reach { return reaches[reading / plans.size()]; }

    auto followed(std::size_t reading, const Followed& found) const -> std::size_t { return of(found.field(), std::max(reach(reading), found.control.reach)); }

    auto read_by(std::size_t reading) const {
        const Planned& plan = plans[field(reading)];
        return std::views::concat(plan.inputs | std::views::transform([this, once = reach(reading)](std::size_t input) { return of(input, once); }),
            plan.own | std::views::transform([this, reading](const Followed& found) { return followed(reading, found); }));
    }

    auto followers(std::size_t reading) const -> std::size_t { return reach(reading) == field_reach_texel ? plans[field(reading)].followers : 0UZ; }

    auto controls(std::size_t reading) const {
        const std::size_t source = field(reading);
        const auto asked = followers(reading) != 0UZ ? roots : std::span<const Followed>{};
        return std::views::concat(std::span{plans[source].own}, asked | std::views::filter([source](const Followed& found) { return found.field() == source; }));
    }

    auto places() const -> std::vector<std::size_t> {
        std::vector<std::size_t> held(plans.size());
        std::vector<std::size_t> read;
        std::ranges::for_each(std::views::indices(plans.size()), [&](std::size_t item) {
            read.assign_range(read_by(item) | std::views::transform([&](std::size_t dep) { return held[field(dep)]; }));
            std::ranges::sort(read, std::ranges::greater{});
            held[item] = std::ranges::fold_left(std::views::indices(read.size()), read.size(), [&](std::size_t most, std::size_t index) { return std::max(most, index + read[index]); });
        });
        return held;
    }
};

auto reached(std::size_t count, auto&& roots, const auto& next) -> std::vector<std::size_t> {
    std::vector<bool> seen(count);
    std::vector<std::size_t> order;
    const auto unseen = [&](std::size_t field) { return !seen[field]; };
    const auto visit = [&](this const auto& self, std::size_t field) -> void {
        seen[field] = true;
        std::ranges::for_each(next(field) | std::views::filter(unseen), self);
        order.push_back(field);
    };
    std::ranges::for_each(roots | std::views::filter(unseen), visit);
    return order;
}

auto allocate_places(const Readings& readings, std::span<const std::size_t> order) -> std::expected<std::vector<std::uint8_t>, field_lowered> {
    std::vector<std::size_t> last(readings.count());
    std::ranges::for_each(std::views::enumerate(order), [&](const auto& entry) {
        const auto [step, reading] = entry;
        std::ranges::for_each(readings.read_by(reading), [&](std::size_t read) { last[read] = static_cast<std::size_t>(step); });
    });
    std::vector<std::uint8_t> of(readings.count(), std::uint8_t{field_places});
    std::array<std::size_t, field_places> until{};
    return each(std::views::enumerate(order), [&](const auto& entry) {
        const auto [index, reading] = entry;
        const auto step = static_cast<std::size_t>(index);
        const bool kept = last[reading] > step;
        const std::size_t place = kept ? place_in(until, std::ranges::find_if(until, [step](std::size_t end) { return end <= step; })) : until.size();
        return require(!kept || place < until.size(), field_lowered{.refusal = field_refusal_places, .field = readings.number(reading)}).transform([&] {
            of[reading] = static_cast<std::uint8_t>(place);
            std::ranges::fill(data::outcomes::at(std::span{until}, place), last[reading]);
        });
    }).transform([&] { return std::move(of); });
}

auto within_limits(const Readings& readings, std::size_t reading) -> std::expected<void, field_lowered> {
    const Planned& plan = readings.plans[readings.field(reading)];
    const std::uint32_t most = plan.type == field_kind_shape ? std::uint32_t{field_limit_instructions} : std::uint32_t{field_rows_limit};
    const auto answered = [](const Followed& found) static { return found.control.response.knots.count <= field_rows_limit + 1U; };
    const auto listed = [&](const field_member& member) { return stored_at<Field_rows>(plan.record, member.offset).count <= most; };
    return require(std::in_range<std::uint8_t>(plan.type) && plan.own.size() <= field_controls_limit && readings.followers(reading) <= field_controls_limit
                       && std::ranges::all_of(readings.controls(reading), answered) && std::ranges::all_of(members_of(plan.layout, field_member_kind_rows), listed)
                       && (plan.type != field_kind_shape || stored_at<field_shape>(plan.record).depth <= field_limit_stack_depth),
        field_lowered{.refusal = field_refusal_capacity, .field = readings.number(reading)});
}

// --- [CHAINS]

struct Chain {
    std::size_t room{};
    std::size_t length{};
    std::vector<std::byte> bytes{};
    std::vector<field_picture_slot> pictures{};
    float reach{};
    bool content{};

    auto extend(std::size_t count, std::uint32_t field, std::size_t alignment = field_alignment) -> std::expected<std::size_t, field_lowered> {
        constexpr auto last = std::numeric_limits<std::uint32_t>::max() / field_alignment * field_alignment;
        return require(count <= last - length, field_lowered{.refusal = field_refusal_capacity, .field = field}).transform([&] {
            const auto first = length;
            length = (first + count + alignment - 1UZ) / alignment * alignment;
            bytes.resize(length <= room ? length : bytes.size());
            return first;
        });
    }

    auto part(std::size_t first, std::size_t count) [[clang::lifetimebound]] -> std::span<std::byte> {
        const bool held = first <= bytes.size() && count <= bytes.size() - first;
        return std::span{bytes}.subspan(held ? first : 0UZ, held ? count : 0UZ);
    }

    auto write(std::size_t first, std::span<const std::byte> value) -> void {
        const auto target = part(first, value.size());
        std::ranges::copy(value.first(target.size()), target.begin());
    }

    auto number(field_picture_slot slot, std::uint32_t field) -> std::expected<std::uint32_t, field_lowered> {
        const auto found = graphics::shading::picture_index(pictures, slot);
        return require(found < std::numeric_limits<std::uint32_t>::max(), field_lowered{.refusal = field_refusal_capacity, .field = field}).transform([&] {
            slot.slot = static_cast<std::uint32_t>(found + 1UZ);
            pictures.resize(std::max(pictures.size(), found + 1UZ), slot);
            return slot.slot;
        });
    }
};

struct Lowering {
    packed_float2 extent;
    Readings readings;
    std::span<const std::uint8_t> places;

    auto reach(const Planned& plan) const -> float {
        const field_type& type = plan.layout;
        const auto moved = [&](const Followed& found) {
            auto record = plan.record;
            return std::ranges::fold_left(found.knots(), 0.0F, [&](float most, const field_knot& knot) {
                store(record, found.control, knot.value);
                return std::max(most, type.reach(record.data(), extent));
            });
        };
        return type.reach == nullptr                                         ? 0.0F
               : plan.own.empty()                                            ? type.reach(plan.record.data(), extent)
               : plan.own.size() == 1UZ && !plan.own.front().knots().empty() ? moved(plan.own.front())
                                                                             : farthest(extent);
    }

    auto add(Chain& chain, std::size_t reading) const -> std::expected<void, field_lowered> {
        const std::uint32_t number = readings.number(reading);
        const field_reach once = readings.reach(reading);
        const bool asked = once == field_reach_texel;
        const Planned& plan = readings.plans[number - 1UZ];
        const field_type& type = plan.layout;
        const auto followers = readings.followers(reading);
        const bool linked = plan.inputs.size() > 1UZ && !readings.plans[plan.inputs[0]].constant && !readings.plans[plan.inputs[1]].constant
                            && readings.plans[plan.inputs[0]].source == readings.plans[plan.inputs[1]].source;
        const auto control_count = plan.own.size() + followers;
        const std::size_t head = sizeof(field_step) + control_count * sizeof(field_follower);
        const std::size_t start = chain.length;
        const auto base = start + head;
        const auto listed_at = [&](const field_member& member, std::uint32_t count, std::size_t length) {
            return chain.extend(length, number).transform([&](std::size_t first) {
                chain.write(base + member.offset, bytes_in(Field_rows{.count = count, .offset = static_cast<std::uint32_t>(first - start)}));
                return chain.part(first, length);
            });
        };
        const auto fail = [&](field_refusal cause, field_made made = {}) { return field_lowered{.refusal = cause, .field = number, .reason = made.reason, .entry = made.entry, .part = made.part}; };
        const auto record = [&](std::size_t) {
            chain.write(base, plan.record);
            std::ranges::for_each(members_of(type, field_member_kind_field), [&](const field_member& member) {
                const auto input = stored_at<std::uint32_t>(plan.record, member.offset);
                chain.write(base + member.offset, bytes_in(input != 0U ? std::uint32_t{places[readings.of(input - 1UZ, once)]} + 1U : 0U));
            });
            std::ranges::for_each(members_of(type, field_member_kind_authored), [&](const field_member& member) { chain.write(base + member.offset, bytes_in(Field_rows{})); });
            return each(members_of(type, field_member_kind_picture), [&](const field_member& member) {
                const auto slot = stored_at<field_picture_slot>(plan.record, member.offset);
                const bool supplied = slot.texture != nullptr || slot.path != nullptr;
                const bool always = type.pictured == nullptr;
                const bool under = always && !supplied;
                const bool read = always || type.pictured(plan.record.data()) != 0U;
                chain.content = chain.content || under;
                chain.reach = std::max(chain.reach, !under ? 0.0F : asked ? reach(plan) : farthest(extent));
                return require(!read || (always ? slot.form <= field_picture_form_volume : supplied && slot.form < field_picture_form_volume), fail(field_refusal_picture))
                    .and_then([&] { return read && supplied ? chain.number(slot, number) : std::expected<std::uint32_t, field_lowered>{under ? slot.slot : 0U}; })
                    .transform([&](std::uint32_t index) { chain.write(base + member.offset, bytes_in(field_picture_slot{.content = slot.content, .form = slot.form, .slot = index})); });
            });
        };
        return chain.extend(head + type.size, number)
            .and_then(record)
            .and_then([&] {
                return each(std::views::enumerate(readings.controls(reading)), [&](const auto& entry) {
                    const auto& [index, found] = entry;
                    const auto pos = static_cast<std::size_t>(index);
                    const field_control& control = found.control;
                    const auto knots = std::as_bytes(found.knots());
                    const std::size_t row = start + sizeof(field_step) + pos * sizeof(field_follower);
                    return chain.extend(knots.size(), number, pos + 1UZ == control_count ? std::size_t{field_alignment} : 1UZ).transform([&](std::size_t first) {
                        const field_follower follower{
                            .knots = control.response.knots.count,
                            .first = static_cast<std::uint32_t>(first - row),
                            .offset = control.offset,
                            .place = static_cast<std::uint16_t>(pos < plan.own.size() ? places[readings.followed(reading, found)] + 1U : 0U),
                            .lanes = static_cast<std::uint8_t>(control.lanes),
                            .reach = static_cast<std::uint8_t>(control.reach),
                            .lane = static_cast<std::uint8_t>(control.lane),
                            .scalar = static_cast<std::uint8_t>(control.scalar),
                            .blend = static_cast<std::uint16_t>(control.response.blend),
                            .mask = control.mask,
                            .least = control.least,
                            .most = control.most
                        };
                        chain.write(first, knots);
                        chain.write(row, bytes_in(follower));
                    });
                });
            })
            .and_then([&] {
                return each(members_of(type, field_member_kind_rows), [&](const field_member& member) {
                    const auto list = stored_at<Field_rows>(plan.record, member.offset);
                    return listed_at(member, list.count, std::size_t{list.count} * member.size).transform([&](std::span<std::byte> target) {
                        std::ranges::copy(bytes_of(list.first, target.size()), target.begin());
                    });
                });
            })
            .and_then([&] {
                return each(members_of(type, field_member_kind_made), [&](const field_member& member) {
                    const auto required = type.made(plan.record.data(), nullptr);
                    return require(required.reason == 0U, fail(field_refusal_record, required))
                        .and_then([&] { return listed_at(member, required.count, required.bytes); })
                        .and_then([&](std::span<std::byte> target) {
                            const auto made = target.empty() ? required : type.made(plan.record.data(), target.data());
                            return require(made.reason == 0U && made.bytes == required.bytes && made.count == required.count, fail(field_refusal_record, made));
                        });
                });
            })
            .transform([&] {
                const field_step step{
                    .stride = static_cast<std::uint32_t>(chain.length - start),
                    .type = static_cast<std::uint8_t>(plan.type),
                    .reach = static_cast<std::uint8_t>(once),
                    .place = places[reading],
                    .linked = linked,
                    .own = static_cast<std::uint16_t>(plan.own.size()),
                    .followers = static_cast<std::uint16_t>(followers),
                    .result = asked ? plan.result : 0U
                };
                chain.write(start, bytes_in(step));
            });
    }

    auto form_of(std::span<const std::size_t> order) const -> field_chain_form {
        const auto straight = [](const Followed& found) static {
            const auto blend = found.control.response.blend;
            const auto knots = found.knots();
            const bool run = knots.size() < 2UZ || (knots.size() == 2UZ && knots.front().at < knots.back().at);
            return found.control.mask == 0U && run && (blend == field_blend_smooth || blend == field_blend_linear);
        };
        const auto masked = [&] {
            const Planned& plan = readings.plans[readings.field(order.front())];
            const auto alone = [&] {
                const auto picture = stored_at<field_picture>(plan.record);
                return picture.picture.form == field_picture_form_single && picture.sampling == field_sampling_linear;
            };
            return plan.type == field_kind_picture && plan.own.empty() && plan.result == 0U && alone() && std::ranges::all_of(readings.roots, straight);
        };
        return order.size() == 1UZ && masked() ? field_chain_form_mask : field_chain_form_any;
    }

    auto chained(std::span<const std::size_t> order, std::size_t room) const -> std::expected<Chain, field_lowered> {
        Chain chain{.room = room};
        return chain.extend(sizeof(field_chain_header), 0U).and_then([&](std::size_t) { return each(order, [&](std::size_t reading) { return add(chain, reading); }); }).transform([&] {
            const field_chain_header header{
                .bytes = static_cast<std::uint32_t>(chain.length),
                .steps = static_cast<std::uint32_t>(order.size()),
                .pictures = static_cast<std::uint32_t>(chain.pictures.size()),
                .form = form_of(order)
            };
            chain.write(0UZ, bytes_in(header));
            return std::move(chain);
        });
    }
};

// --- [LOWERING]

auto lowered(const field_graph& graph, std::optional<const field_storage&> stated) -> std::expected<field_lowered, field_lowered> {
    const auto nodes = borrowed(graph.fields, graph.field_count);
    const auto root_controls = borrowed(graph.controls, graph.control_count);
    const auto root_results = borrowed(graph.results, graph.result_count);
    std::vector<Planned> plans;
    const auto known = [&](std::uint32_t number) { return number != 0U && number <= nodes.size(); };
    const auto follows = [&](const field_control& control) { return known(control.field) && laned(control); };
    const auto build = [&] {
        const field_storage storage = stated.value_or(field_storage{});
        const auto results = root_results | std::views::transform([](std::uint32_t number) static { return std::size_t{number - 1U}; });
        auto controls = root_controls | std::views::transform(std::bind_front(following, std::cref(graph))) | std::ranges::to<std::vector>();
        const auto split = std::ranges::stable_partition(controls, [&](const Followed& found) { return plans[found.field()].constant.has_value(); });
        const std::span<const Followed> varying{split};
        std::ranges::for_each(varying, [&](const Followed& found) { ++plans[found.field()].followers; });
        const auto roots = [&](std::span<const Followed> from) { return std::views::concat(from | std::views::transform(&Followed::field), results); };
        const Readings readings{.plans = plans, .roots = varying};
        const auto arranged = [&](const auto& next) {
            auto steps = reached(readings.count(), roots(varying), next);
            auto allocated = allocate_places(readings, steps);
            return std::pair{std::move(steps), std::move(allocated)};
        };
        const auto needed = readings.places();
        const auto deepest = [&](std::size_t reading) {
            auto read = readings.read_by(reading) | std::ranges::to<std::vector>();
            std::ranges::stable_sort(read, std::ranges::greater{}, [&](std::size_t dep) { return needed[readings.field(dep)]; });
            return read;
        };
        auto first = arranged(deepest);
        auto schedule = first.second ? std::move(first) : arranged(std::bind_front(&Readings::read_by, readings));
        const auto& order = schedule.first;
        const bool moving = std::ranges::any_of(roots(controls), [&](std::size_t field) { return plans[field].moving; });
        const auto room = bytes_of(storage.bytes, storage.capacity);
        const auto slots = borrowed(storage.pictures, storage.picture_capacity);
        const auto laid = [&](std::span<const std::uint8_t> allocated) {
            return stated && !order.empty() ? Lowering{.extent = graph.extent, .readings = readings, .places = allocated}.chained(order, room.size()) : std::expected<Chain, field_lowered>{};
        };
        const auto wanted = [&](const Followed& found) { return found.control.rows == 0U ? storage.record != nullptr : storage.lists != nullptr; };
        const auto settled = [&](const Followed& found) {
            const field_control& control = found.control;
            const auto kept = [&](std::span<std::byte> row [[clang::lifetimebound]]) {
                return [row, &found, &value = plans[found.field()].constant->value] { store(row, found.control, answered(found, value)); };
            };
            const auto record = bytes_of(storage.record, control.rows == 0U ? control.end() : 0UZ);
            return present(row_of(record, borrowed(storage.lists, storage.list_count), control).transform(kept),
                field_lowered{.refusal = field_refusal_order, .field = control.field, .entry = control.rows, .part = control.row});
        };
        const auto written = [&](const Chain& chain, const auto& stores) {
            const auto answer = [&](field_refusal refusal) {
                return field_lowered{
                    .refusal = refusal,
                    .bytes = static_cast<std::uint32_t>(chain.length),
                    .steps = static_cast<std::uint32_t>(order.size()),
                    .pictures = static_cast<std::uint32_t>(chain.pictures.size()),
                    .moving = moving,
                    .content = chain.content,
                    .reach = chain.reach
                };
            };
            const bool fits = (storage.bytes == nullptr || chain.length <= room.size()) && (storage.pictures == nullptr || chain.pictures.size() <= slots.size());
            return require(fits, answer(field_refusal_capacity)).transform([&] {
                std::ranges::for_each(stores, [](const auto& settle) static { settle(); });
                std::ranges::copy(chain.bytes, room.begin());
                std::ranges::copy(chain.pictures | std::views::take(slots.size()), slots.begin());
                return answer(field_refusal_none);
            });
        };
        return each(order, [&](std::size_t reading) { return plans[readings.field(reading)].valid; })
            .and_then([&] { return each(varying, check_followed); })
            .and_then([&] { return require(order.size() <= field_steps_limit, field_lowered{.refusal = field_refusal_steps, .field = order.empty() ? 0U : readings.number(order.back())}); })
            .and_then([&] { return std::move(schedule.second); })
            .and_then([&](const std::vector<std::uint8_t>& allocated) {
                return each(order, [&](std::size_t reading) { return within_limits(readings, reading); }).and_then([&] { return laid(allocated); });
            })
            .and_then([&](const Chain& chain) {
                return traverse(std::span{controls}.first(controls.size() - varying.size()) | std::views::filter(wanted), settled).and_then([&](const auto& stores) { return written(chain, stores); });
            });
    };
    const auto add = [&](std::size_t index) { return planned(graph, plans, index).transform([&](Planned plan) { plans.push_back(std::move(plan)); }); };
    const auto result = [&](const auto& entry) {
        const auto [index, number] = entry;
        return require(known(number) && plans[number - 1UZ].result == 0U, field_lowered{.refusal = field_refusal_order, .field = number}).transform([&] {
            plans[number - 1UZ].result = static_cast<std::uint32_t>(index) + 1U;
        });
    };
    const auto order = field_lowered{.refusal = field_refusal_order};
    const bool supplied = nodes.size() == graph.field_count && root_controls.size() == graph.control_count && root_results.size() == graph.result_count
                          && (graph.added_count == 0UZ || graph.added != nullptr) && (graph.measurement_count == 0UZ || graph.measurements != nullptr);
    return require(supplied, order)
        .and_then([&] { return require(std::in_range<std::uint32_t>(nodes.size()), field_lowered{.refusal = field_refusal_capacity}); })
        .and_then([&] {
            plans.reserve(nodes.size());
            return each(std::views::indices(nodes.size()), add);
        })
        .and_then([&] { return require(std::ranges::all_of(root_controls, follows), order); })
        .and_then([&] { return each(std::views::enumerate(root_results), result); })
        .and_then(build);
}

auto boundary(std::invocable auto lower) noexcept -> field_lowered try {
    const auto result = std::invoke(lower);
    return result ? *result : result.error();
} catch (...) {
    return {.refusal = field_refusal_memory};
}

}

// --- [INTERFACE]

auto field_response_at(field_response response, packed_float4 level) noexcept -> packed_float4 {
    const auto knots = borrowed(response.knots);
    const bool uniform = simd_equal(level, simd_make_float4(level.x, level.x, level.x, level.x));
    return knots.empty()                    ? level
           : uniform || knots.size() == 1UZ ? between(knots, response.blend, level.x)
                                            : per_lane([&](std::size_t lane) { return between(knots, response.blend, level[lane])[lane]; });
}

auto field_kind_type(const field_kind kind) noexcept -> const field_type* _Nullable { return kind > field_kind_none && kind < field_kind_added ? &layout_of(kind) : nullptr; }

auto field_graph_lower(const field_graph* const graph, const field_storage* _Nullable const storage) noexcept -> field_lowered {
    return boundary([&] { return lowered(*graph, borrowed(storage)); });
}

auto field_distribution_value(const field_distribution* const distribution, const float share) noexcept -> float { return distribution->count != 0U ? Quantiles{*distribution}(share) : 0.0F; }

#pragma clang assume_nonnull end
