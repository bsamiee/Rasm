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
#include <string_view>
#include <utility>
#include <vector>

#include "control.h"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "evaluation.h"
#include "field.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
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

// --- [TYPES] ---------------------------------------------------------------------------

struct Refused {
    field_refusal cause;
    std::size_t field;
    field_made made{};
};

struct List {
    const void* _Nullable first;
    std::uint32_t count;
    std::uint32_t offset;
};

static_assert(sizeof(List) == sizeof(field_knot_rows) && offsetof(List, offset) == offsetof(field_knot_rows, offset));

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
    std::expected<void, Refused> valid;
    std::size_t source;
    std::optional<field_value> constant;
    std::uint32_t type;
    std::reference_wrapper<const field_type> layout;
    bool pieces{};
    bool moving{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BYTES]

auto bytes_of(const void* _Nullable first [[clang::lifetimebound]], std::size_t length) -> std::span<const std::byte> { return borrowed(static_cast<const std::byte*>(first), length); }

auto bytes_of(void* _Nullable first [[clang::lifetimebound]], std::size_t length) -> std::span<std::byte> { return borrowed(static_cast<std::byte*>(first), length); }

template <typename Value>
auto stored_at(std::span<const std::byte> bytes, std::size_t offset = 0UZ) -> Value {
    Value held{};
    std::ranges::copy(bytes.subspan(offset, sizeof(Value)), std::as_writable_bytes(std::span{&held, 1UZ}).begin());
    return held;
}

template <typename Record>
constexpr auto loaded = [](const void* record) static -> Record { return stored_at<Record>(bytes_of(record, sizeof(Record))); };

template <typename Value>
auto store(std::span<std::byte> bytes, std::size_t offset, const Value& value) -> void {
    std::ranges::copy(std::as_bytes(std::span{&value, 1UZ}), bytes.subspan(offset).begin());
}

auto aligned(std::size_t bytes) -> std::size_t { return (bytes + field_alignment - 1UZ) / field_alignment * field_alignment; }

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

auto kinds() -> std::span<const field_type> {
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
    return listed;
}

// --- [ANSWERS]

auto stirred(packed_float4 from, packed_float4 to, float share, field_blend blend) -> packed_float4 {
    const auto even = [&] {
        const auto start = shading_rgb_to_oklab({.x = from.x, .y = from.y, .z = from.z});
        const auto end = shading_rgb_to_oklab({.x = to.x, .y = to.y, .z = to.z});
        return shading_oklab_to_rgb({.x = std::lerp(start.x, end.x, share), .y = std::lerp(start.y, end.y, share), .z = std::lerp(start.z, end.z, share)});
    };
    const auto pigment = [&] {
        const auto add = [&](const std::array<packed_float3, 2>& sum, const auto& band) -> std::array<packed_float3, 2> {
            const auto& [color, weight] = band;
            const auto reflected = [&](packed_float4 value) {
                const float light = color.x * value.x + color.y * value.y + color.z * value.z;
                const float held = std::clamp(light, 1.0e-3F, 1.0F);
                return std::pair{(1.0F - held) * (1.0F - held) / (2.0F * held), light - held};
            };
            const auto [start, low] = reflected(from);
            const auto [end, high] = reflected(to);
            const float ratio = std::lerp(start, end, share);
            const float level = 1.0F / (ratio + 1.0F + std::sqrt(ratio * (ratio + 2.0F))) + std::lerp(low, high, share);
            return {
                {{.x = sum[0].x + level * weight.x, .y = sum[0].y + level * weight.y, .z = sum[0].z + level * weight.z}, {.x = sum[1].x + weight.x, .y = sum[1].y + weight.y, .z = sum[1].z + weight.z}}
            };
        };
        const auto [received, emitted] = std::ranges::fold_left(std::views::zip(std::span{shading_band_colors}, std::span{shading_band_weights}), std::array<packed_float3, 2>{}, add);
        return packed_float3{.x = received.x / emitted.x, .y = received.y / emitted.y, .z = received.z / emitted.z};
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
    const std::size_t size = parameter_scalar_size(control.scalar);
    std::ranges::for_each(std::views::indices(std::size_t{control.lanes}), [&](std::size_t lane) {
        const std::uint32_t encoded = word(control.least < control.most ? std::clamp(values[lane], control.least, control.most) : values[lane]);
        std::ranges::copy(std::as_bytes(std::span{&encoded, 1UZ}).first(size), record.subspan(control.offset + lane * size).begin());
    });
}

auto store(std::span<std::byte> record, std::span<const field_list> lists, const Followed& found, packed_float4 levels) -> void {
    const field_control& control = found.control;
    const auto in_list = [&](const field_list& list) -> std::optional<std::span<std::byte>> {
        const std::size_t first = std::size_t{control.row} * list.size;
        return list.rows != nullptr && control.row < list.count && list.size != 0U ? std::optional{bytes_of(list.rows, first + list.size).subspan(first)} : std::nullopt;
    };
    const auto room = control.rows != 0U ? find(lists, control.rows, &field_list::place).and_then(in_list) : record.empty() ? std::nullopt : std::optional{record};
    std::ranges::for_each(room, [&](std::span<std::byte> target) {
        auto response = control.response;
        response.knots.first = found.knots().data();
        const auto level = response.measure == field_measure_value || response.knots.count == 0U ? routed(levels, control.lane) : packed_float4{0.5F, 0.5F, 0.5F, 0.5F};
        store(target, control, field_response_at(response, level));
    });
}

// --- [PLANNING]

auto type_of(const field_graph& graph [[clang::lifetimebound]], std::uint32_t type) -> std::optional<const field_type&> {
    return type < field_kind_added ? data::outcomes::at(kinds(), std::size_t{type - 1U}) : data::outcomes::at(borrowed(graph.added, graph.added_count), std::size_t{type - field_kind_added});
}

auto members_of(const field_type& type [[clang::lifetimebound]]) -> std::span<const field_member> { return borrowed(type.members, type.member_count); }

auto members_of(const field_type& type [[clang::lifetimebound]], field_member_kind kind) {
    return members_of(type) | std::views::filter([kind](const field_member& held) { return held.kind == kind; });
}

struct Quantiles {
    std::array<double, field_distribution_bins + 1UZ> counts{};
    double least;
    double most;

    explicit Quantiles(const field_distribution& source) {
        const auto number_of = [](std::uint32_t order) static {
            constexpr std::uint32_t sign = 1U << 31U;
            return double{std::bit_cast<float>((order & sign) != 0U ? order ^ sign : 0U - order)};
        };
        least = source.count != 0U ? number_of(~source.below) : 0.0;
        most = source.count != 0U ? number_of(source.above) : 0.0;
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
    const auto matches = [&](const field_measurement& held) { return held.field == control.field && held.measure == control.response.measure; };
    const auto resolved = [&](const field_measurement& held) {
        const Quantiles value{*held.distribution};
        const auto knots = borrowed(control.response.knots);
        control.response.measure = field_measure_value;
        const auto mapped = [&](const field_knot& knot) { return field_knot{.at = value(knot.at), .value = knot.value}; };
        return Followed{.control = control, .measured = knots | std::views::transform(mapped) | std::ranges::to<std::vector>()};
    };
    const auto measured = control.response.measure != field_measure_value ? find(borrowed(graph.measurements, graph.measurement_count), matches) : std::nullopt;
    return measured ? resolved(*measured) : Followed{.control = control};
}

auto check_followed(const Followed& found) -> std::expected<void, Refused> {
    const field_control& control = found.control;
    return require(control.rows == 0U, Refused{.cause = field_refusal_list, .field = control.field, .made = {.entry = control.rows, .part = control.row}}).and_then([&] {
        return require(
            control.response.measure == field_measure_value, Refused{.cause = field_refusal_distribution, .field = control.field, .made = {.reason = std::to_underlying(control.response.measure)}});
    });
}

auto planned(const field_graph& graph [[clang::lifetimebound]], const std::vector<Planned>& before, std::size_t index) -> std::expected<Planned, Refused> {
    const field_node& node = borrowed(graph.fields, graph.field_count)[index];
    const auto check = [&](const field_type& type) {
        const auto raw = bytes_of(node.record, type.size);
        const auto members = members_of(type);
        const auto controls = borrowed(node.controls, node.control_count);
        const auto listed = [](const field_member& held) static {
            return held.size != 0U && (held.kind == field_member_kind_rows || held.kind == field_member_kind_authored || held.kind == field_member_kind_made);
        };
        const auto rows_there = [&](const field_control& control) {
            return std::ranges::any_of(members, [&](const field_member& held) { return listed(held) && held.offset + 1U == control.rows && control.row < stored_at<List>(raw, held.offset).count; });
        };
        const bool ordered = std::ranges::all_of(members_of(type, field_member_kind_field), [&](const field_member& held) {
            return stored_at<std::uint32_t>(raw, held.offset) <= index;
        }) && std::ranges::all_of(controls, [&](const field_control& control) { return control.field != 0U && control.field <= index && (control.rows == 0U || rows_there(control)); });
        const auto build = [&] {
            Planned plan{.record = std::ranges::to<std::vector>(raw), .source = index, .type = node.type, .layout = type};
            const auto row_written = [&](const field_member& held) {
                return listed(held)
                       && std::ranges::any_of(controls, [&](const field_control& control) { return control.rows == held.offset + 1U && before[control.field - 1UZ].constant.has_value(); });
            };
            std::vector<field_list> copied;
            std::ranges::for_each(members | std::views::filter(row_written), [&](const field_member& held) {
                const auto list = stored_at<List>(plan.record, held.offset);
                plan.lists.push_back(std::ranges::to<std::vector>(bytes_of(list.first, std::size_t{list.count} * held.size)));
                store(plan.record, held.offset, List{.first = plan.lists.back().data(), .count = list.count, .offset = list.offset});
                copied.push_back({.rows = plan.lists.back().data(), .place = held.offset + 1U, .count = list.count, .size = held.size});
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
            std::ranges::for_each(controls, [&](const field_control& control) {
                const Planned& source = before[control.field - 1UZ];
                Followed found = following(graph, control);
                found.control.reach = reach_of(control);
                source.constant.has_value() ? store(plan.record, copied, found, source.constant->value) : plan.own.push_back(std::move(found));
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
            plan.valid = each(plan.own, check_followed).and_then([&] { return require(spaced || !overflows(), Refused{.cause = field_refusal_visits, .field = index + 1UZ}); });
            plan.source = dependencies.source.value_or(index);
            plan.pieces = !plan.constant && (in_piece || dependencies.pieces || std::ranges::contains(members, field_member_kind_surface, &field_member::kind));
            plan.moving = dependencies.moving || (type.moving != nullptr && type.moving(plan.record.data()) != 0U);
            return plan;
        };
        return require(ordered, Refused{.cause = field_refusal_order, .field = index + 1UZ}).transform(build);
    };
    return present(type_of(graph, node.type), Refused{.cause = field_refusal_type, .field = index + 1UZ}).and_then(check);
}

// --- [READINGS]

constexpr std::array reaches{field_reach_texel, field_reach_piece, field_reach_surface};

struct Readings {
    std::span<const Planned> plans;

    auto count() const -> std::size_t { return reaches.size() * plans.size(); }

    auto of(std::size_t field, field_reach reach) const -> std::size_t { return plans[field].constant ? field : field + plans.size() * place_in(reaches, std::ranges::find(reaches, reach)); }

    auto field(std::size_t reading) const -> std::size_t { return reading % plans.size(); }

    auto reach(std::size_t reading) const -> field_reach { return reaches[reading / plans.size()]; }

    auto followed(std::size_t reading, const Followed& found) const -> std::size_t { return of(found.field(), std::max(reach(reading), found.control.reach)); }

    auto read_by(std::size_t reading) const {
        const Planned& plan = plans[field(reading)];
        const auto inputs = plan.constant ? std::span<const std::size_t>{} : std::span{plan.inputs};
        return std::views::concat(inputs | std::views::transform([this, once = reach(reading)](std::size_t input) { return of(input, once); }),
            plan.own | std::views::transform([this, reading](const Followed& found) { return followed(reading, found); }));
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

auto allocate_places(const Readings& readings, std::span<const std::size_t> order) -> std::expected<std::vector<std::uint8_t>, Refused> {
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
        return require(!kept || place < until.size(), Refused{.cause = field_refusal_places, .field = readings.field(reading) + 1UZ}).transform([&] {
            of[reading] = static_cast<std::uint8_t>(place);
            std::ranges::fill(std::span{until}.subspan(place) | std::views::take(1), last[reading]);
        });
    }).transform([&] { return std::move(of); });
}

// --- [CHAINS]

struct Chain {
    std::vector<std::byte> bytes;
    std::vector<field_picture_slot> pictures;
    std::size_t omitted{};
    float reach{};
    bool content{};

    auto size() const -> std::size_t { return bytes.size() + omitted; }

    auto number(field_picture_slot slot) -> std::uint32_t {
        const auto path = [](const char* _Nullable text [[clang::lifetimebound]]) static {
            return borrowed(text).transform([](const char& first [[clang::lifetimebound]]) static { return std::string_view{&first}; }).value_or(std::string_view{});
        };
        const auto named = path(slot.path);
        const auto same = [&](const field_picture_slot& held) { return slot.texture == held.texture && slot.content == held.content && slot.form == held.form && named == path(held.path); };
        const std::size_t found = place_in(pictures, std::ranges::find_if(pictures, same));
        slot.slot = static_cast<std::uint32_t>(found + 1UZ);
        pictures.resize(std::max(pictures.size(), found + 1UZ), slot);
        return slot.slot;
    }
};

struct Lowering {
    std::reference_wrapper<const field_graph> graph;
    Readings readings;
    std::span<const Followed> roots;
    std::span<const std::uint8_t> places;
    bool write_bytes;

    auto reach(const Planned& plan, const field_type& type) const -> float {
        const packed_float2 extent = graph.get().extent;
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

    auto add(Chain& chain, std::size_t reading) const -> std::expected<void, Refused> {
        const std::size_t field = readings.field(reading);
        const field_reach once = readings.reach(reading);
        const bool asked = once == field_reach_texel;
        const Planned& plan = readings.plans[field];
        const std::uint32_t kind = plan.constant ? std::uint32_t{field_kind_value} : plan.type;
        const field_type& type = plan.constant ? *field_kind_type(field_kind_value) : plan.layout.get();
        const std::span root_followers = asked ? roots : std::span<const Followed>{};
        auto followers = root_followers | std::views::filter([field](const Followed& found) { return found.field() == field; });
        const auto follower_count = static_cast<std::size_t>(std::ranges::distance(followers));
        const auto results = borrowed(graph.get().results, graph.get().result_count);
        const auto result = asked ? std::ranges::find(results, field + 1UZ) : results.end();
        const bool linked = plan.inputs.size() > 1UZ && !readings.plans[plan.inputs[0]].constant && !readings.plans[plan.inputs[1]].constant
                            && readings.plans[plan.inputs[0]].source == readings.plans[plan.inputs[1]].source;
        const std::size_t start = chain.bytes.size();
        const std::size_t rows = start + sizeof(field_step);
        const std::size_t follower_bytes = (plan.own.size() + follower_count) * sizeof(field_follower);
        const std::size_t held = rows + (write_bytes ? follower_bytes : 0UZ);
        chain.bytes.resize(aligned(held + type.size));
        const auto record = std::span{chain.bytes}.subspan(held, type.size);
        std::ranges::copy(plan.constant ? std::as_bytes(std::span{&*plan.constant, 1UZ}) : std::span<const std::byte>{plan.record}, record.begin());
        std::ranges::for_each(members_of(type, field_member_kind_field), [&](const field_member& member) {
            const auto number = stored_at<std::uint32_t>(record, member.offset);
            store(record, member.offset, number != 0U ? std::uint32_t{places[readings.of(number - 1UZ, once)]} + 1U : 0U);
        });
        const auto fail = [&](field_refusal cause, field_made made = {}) { return Refused{.cause = cause, .field = field + 1UZ, .made = made}; };
        const auto listed_at = [&](const field_member& member, std::uint32_t count, std::size_t length) {
            const auto first = chain.bytes.size();
            store(chain.bytes, held + member.offset, List{.count = count, .offset = static_cast<std::uint32_t>(first - start)});
            chain.omitted += write_bytes ? 0UZ : aligned(length);
            chain.bytes.resize(first + (write_bytes ? aligned(length) : 0UZ));
            return std::span{chain.bytes}.subspan(first, write_bytes ? length : 0UZ);
        };
        return each(members_of(type, field_member_kind_picture),
            [&](const field_member& member) {
                const auto slot = stored_at<field_picture_slot>(record, member.offset);
                const bool supplied = slot.texture != nullptr || slot.path != nullptr;
                const bool always = type.pictured == nullptr;
                const bool under = always && !supplied;
                const bool read = always || type.pictured(record.data()) != 0U;
                chain.content = chain.content || under;
                chain.reach = std::max(chain.reach, !under ? 0.0F : asked ? reach(plan, type) : farthest(graph.get().extent));
                return require(always || !read || (supplied && slot.form != field_picture_form_volume), fail(field_refusal_picture)).transform([&] {
                    store(record, member.offset, field_picture_slot{.content = slot.content, .form = slot.form, .slot = read && supplied ? chain.number(slot) : under ? slot.slot : 0U});
                });
            })
            .and_then([&] {
                auto following = std::views::concat(std::span{plan.own}, std::move(followers));
                const auto write = [&](const auto& entry) {
                    const auto& [index, found] = entry;
                    const auto pos = static_cast<std::size_t>(index);
                    const field_control& control = found.control;
                    const auto knots = found.knots();
                    const std::size_t row = rows + pos * sizeof(field_follower);
                    store(chain.bytes,
                        row,
                        field_follower{
                            .knots = static_cast<std::uint32_t>(knots.size()),
                            .first = static_cast<std::uint32_t>(chain.bytes.size() - row),
                            .offset = control.offset,
                            .place = static_cast<std::uint16_t>(pos < plan.own.size() ? places[readings.followed(reading, found)] + 1U : 0U),
                            .lanes = static_cast<std::uint8_t>(control.lanes),
                            .reach = static_cast<std::uint8_t>(control.reach),
                            .lane = control.lane,
                            .scalar = static_cast<std::uint16_t>(control.scalar),
                            .blend = static_cast<std::uint16_t>(control.response.blend),
                            .least = control.least,
                            .most = control.most
                        });
                    chain.bytes.append_range(std::as_bytes(knots));
                };
                const auto append = [&] { std::ranges::for_each(std::views::enumerate(following), write); };
                const auto measure = [&] {
                    const auto size = [](std::size_t bytes, const Followed& found) static { return bytes + found.knots().size_bytes(); };
                    chain.omitted += follower_bytes + aligned(std::ranges::fold_left(following, 0UZ, size));
                };
                write_bytes ? append() : measure();
                chain.bytes.resize(aligned(chain.bytes.size()));
                std::ranges::for_each(members_of(type, field_member_kind_rows), [&](const field_member& member) {
                    const auto list = stored_at<List>(plan.record, member.offset);
                    const auto rows_in = bytes_of(list.first, std::size_t{list.count} * member.size);
                    const auto target = listed_at(member, list.count, rows_in.size());
                    std::ranges::copy(rows_in.first(target.size()), target.begin());
                });
                std::ranges::for_each(members_of(type, field_member_kind_authored), [&](const field_member& member) { store(chain.bytes, held + member.offset, List{}); });
                return each(members_of(type, field_member_kind_made), [&](const field_member& member) {
                    const auto required = type.made(plan.record.data(), nullptr);
                    const auto target = listed_at(member, required.count, required.reason == 0U ? required.bytes : 0UZ);
                    const auto made = target.empty() ? required : type.made(plan.record.data(), target.data());
                    return require(made.reason == 0U, fail(field_refusal_record, made));
                });
            })
            .transform([&] {
                store(chain.bytes,
                    start,
                    field_step{
                        .stride = static_cast<std::uint32_t>(chain.bytes.size() - start),
                        .type = static_cast<std::uint8_t>(kind),
                        .reach = static_cast<std::uint8_t>(once),
                        .place = places[reading],
                        .linked = linked,
                        .own = static_cast<std::uint16_t>(plan.own.size()),
                        .followers = static_cast<std::uint16_t>(follower_count),
                        .result = result != results.end() ? static_cast<std::uint32_t>(place_in(results, result)) + 1U : 0U
                    });
            });
    }

    auto form_of(std::span<const std::size_t> order) const -> field_chain_form {
        const auto straight = [](const Followed& found) static {
            const auto blend = found.control.response.blend;
            const auto knots = found.knots();
            const bool run = knots.size() < 2UZ || (knots.size() == 2UZ && knots.front().at < knots.back().at);
            return run && (blend == field_blend_smooth || blend == field_blend_linear);
        };
        const auto masked = [&] {
            const Planned& plan = readings.plans[readings.field(order.front())];
            const auto alone = [&] {
                const auto picture = stored_at<field_picture>(plan.record);
                return picture.picture.form == field_picture_form_single && picture.sampling == field_sampling_linear;
            };
            return !plan.constant && plan.type == field_kind_picture && plan.own.empty() && graph.get().result_count == 0UZ && alone() && std::ranges::all_of(roots, straight);
        };
        return order.size() == 1UZ && masked() ? field_chain_form_mask : field_chain_form_any;
    }

    auto chained(std::span<const std::size_t> order) const -> std::expected<Chain, Refused> {
        Chain chain{.bytes = std::vector<std::byte>(sizeof(field_chain_header))};
        return each(order, [&](std::size_t reading) { return add(chain, reading); }).transform([&] {
            store(chain.bytes,
                0UZ,
                field_chain_header{
                    .bytes = static_cast<std::uint32_t>(chain.size()),
                    .steps = static_cast<std::uint32_t>(order.size()),
                    .pictures = static_cast<std::uint32_t>(chain.pictures.size()),
                    .form = form_of(order)
                });
            return std::move(chain);
        });
    }
};

// --- [LOWERING]

auto boundary(std::invocable auto lower) noexcept -> field_lowered try {
    const auto result = std::invoke(lower);
    const auto refused = [](const Refused& found) static {
        return field_lowered{.refusal = found.cause, .field = static_cast<std::uint32_t>(found.field), .reason = found.made.reason, .entry = found.made.entry, .part = found.made.part};
    };
    return result ? *result : refused(result.error());
} catch (...) {
    return {.refusal = field_refusal_memory};
}

auto lowered(const field_graph& graph, std::optional<const field_storage&> stated) -> std::expected<field_lowered, Refused> {
    const auto nodes = borrowed(graph.fields, graph.field_count);
    const auto root_controls = borrowed(graph.controls, graph.control_count);
    const auto root_results = borrowed(graph.results, graph.result_count);
    std::vector<Planned> plans;
    plans.reserve(nodes.size());
    const auto missing = [&](std::uint32_t number) { return number == 0U || number > nodes.size(); };
    const auto build = [&] {
        const field_storage storage = stated.value_or(field_storage{});
        const auto results = root_results | std::views::transform([](std::uint32_t number) static { return std::size_t{number - 1U}; });
        auto controls = root_controls | std::views::transform(std::bind_front(following, std::cref(graph))) | std::ranges::to<std::vector>();
        const auto split = std::ranges::stable_partition(controls, [&](const Followed& found) { return plans[found.field()].constant.has_value(); });
        const std::span<const Followed> varying{split};
        const auto constant = std::span{controls}.first(controls.size() - varying.size());
        const auto roots = [&](std::span<const Followed> from) { return std::views::concat(from | std::views::transform(&Followed::field), results); };
        const Readings readings{plans};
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
        const auto schedule = first.second ? std::move(first) : arranged(std::bind_front(&Readings::read_by, readings));
        const auto& order = schedule.first;
        const bool moving = std::ranges::any_of(roots(controls), [&](std::size_t field) { return plans[field].moving; });
        const auto room = bytes_of(storage.bytes, storage.capacity);
        const auto written = [&](const Chain& chain) -> field_lowered {
            const std::size_t length = chain.size();
            const auto slots = borrowed(storage.pictures, storage.picture_capacity);
            const bool fits = (room.empty() || length <= room.size()) && (slots.empty() || chain.pictures.size() <= slots.size());
            const auto lists = borrowed(storage.lists, storage.list_count);
            std::ranges::for_each(constant, [&](const Followed& found) {
                const auto& control = found.control;
                const auto size = control.rows == 0U ? control.offset + std::size_t{control.lanes} * parameter_scalar_size(control.scalar) : 0UZ;
                store(bytes_of(storage.record, size), lists, found, plans[found.field()].constant->value);
            });
            std::ranges::copy(std::span{chain.bytes}.first(fits && !room.empty() ? length : 0UZ), room.begin());
            std::ranges::copy(std::span{chain.pictures}.first(fits && !slots.empty() ? chain.pictures.size() : 0UZ), slots.begin());
            return {
                .refusal = fits ? field_refusal_none : field_refusal_capacity,
                .bytes = static_cast<std::uint32_t>(length),
                .steps = static_cast<std::uint32_t>(order.size()),
                .pictures = static_cast<std::uint32_t>(chain.pictures.size()),
                .moving = moving,
                .content = chain.content,
                .reach = chain.reach
            };
        };
        const auto laid = [&](std::span<const std::uint8_t> allocated) -> std::expected<Chain, Refused> {
            return stated && !order.empty() ? Lowering{.graph = graph, .readings = readings, .roots = varying, .places = allocated, .write_bytes = !room.empty()}.chained(order)
                                            : std::expected<Chain, Refused>{};
        };
        return each(order, [&](std::size_t reading) { return plans[readings.field(reading)].valid; })
            .and_then([&] { return each(varying, check_followed); })
            .and_then([&] { return require(order.size() <= field_steps_limit, Refused{.cause = field_refusal_steps, .field = order.empty() ? 0UZ : readings.field(order.back()) + 1UZ}); })
            .and_then([&] { return schedule.second.and_then(laid); })
            .transform(written);
    };
    return each(std::views::indices(nodes.size()), [&](std::size_t index) { return planned(graph, plans, index).transform([&](Planned plan) { plans.push_back(std::move(plan)); }); })
        .and_then([&] {
            return require(std::ranges::none_of(root_controls, missing, &field_control::field) && std::ranges::none_of(root_results, missing), Refused{.cause = field_refusal_order, .field = 0UZ});
        })
        .and_then(build);
}

}

// --- [EXPORTED]

auto field_response_at(field_response response, packed_float4 level) noexcept -> packed_float4 {
    const auto knots = borrowed(response.knots);
    const bool uniform = std::ranges::all_of(std::array{level.y, level.z, level.w}, [first = level.x](float lane) { return std::equal_to{}(first, lane); });
    return knots.empty()                    ? level
           : uniform || knots.size() == 1UZ ? between(knots, response.blend, level.x)
                                            : per_lane([&](std::size_t lane) { return between(knots, response.blend, level[lane])[lane]; });
}

auto field_kind_type(const field_kind kind) noexcept -> const field_type* { return &kinds()[std::to_underlying(kind) - 1U]; }

auto field_graph_lower(const field_graph* const graph, const field_storage* _Nullable const storage) noexcept -> field_lowered {
    return boundary([&] { return lowered(*graph, borrowed(storage)); });
}

auto field_distribution_value(const field_distribution* const distribution, const float share) noexcept -> float { return distribution->count != 0U ? Quantiles{*distribution}(share) : 0.0F; }

#pragma clang assume_nonnull end
