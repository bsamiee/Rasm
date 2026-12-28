#include "lowering.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <new>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#pragma clang assume_nonnull begin

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Refused {
    field_refusal cause;
    std::size_t field;
    field_made made{};
};

struct Input {
    std::size_t field;
    std::uint32_t offset;
};

struct List {
    const void* _Nullable first;
    std::uint32_t count;
    std::uint32_t offset;
};

static_assert(sizeof(List) == sizeof(field_knot_rows) && offsetof(List, offset) == offsetof(field_knot_rows, offset));

struct Followed {
    field_control control;
    std::vector<field_knot> knots;
};

struct Planned {
    std::uint32_t type;
    std::vector<std::byte> record;
    std::vector<std::vector<std::byte>> lists;
    std::vector<Input> inputs;
    std::vector<Followed> own;
    std::vector<std::size_t> reads;
    std::optional<packed_float4> constant;
    std::optional<Refused> fault;
    std::size_t source;
    bool placed;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BYTES]

#pragma clang unsafe_buffer_usage begin

template <typename Item>
auto records(Item* _Nullable first [[clang::lifetimebound]], std::size_t count) -> std::span<Item> {
    return {first, first != nullptr ? count : 0UZ};
}

template <typename Record>
auto loaded(const void* record) -> Record {
    Record held;
    std::memcpy(&held, record, sizeof(Record));
    return held;
}

#pragma clang unsafe_buffer_usage end

auto bytes_at(const void* _Nullable first [[clang::lifetimebound]], std::size_t length) -> std::span<const std::byte> { return records(static_cast<const std::byte*>(first), length); }

template <typename Value>
auto append(std::vector<std::byte>& bytes, const Value& value) -> void {
    bytes.append_range(std::as_bytes(std::span{&value, 1UZ}));
}

template <typename Value>
auto store(std::span<std::byte> bytes, std::size_t offset, const Value& value) -> void {
    std::ranges::copy(std::as_bytes(std::span{&value, 1UZ}), bytes.subspan(offset).begin());
}

template <typename Value>
auto stored_at(std::span<const std::byte> bytes, std::size_t offset) -> Value {
    return loaded<Value>(bytes.subspan(offset, sizeof(Value)).data());
}

auto align(std::vector<std::byte>& bytes) -> void { bytes.resize((bytes.size() + field_alignment - 1UZ) / field_alignment * field_alignment); }

auto once(bool wanted, auto value) { return std::views::repeat(std::move(value), wanted ? 1 : 0); }

// --- [KINDS]

constexpr std::array time_members{field_member{field_member_kind_field, __builtin_offsetof(field_time, clock), 0U}};
constexpr std::array ramp_members{field_member{field_member_kind_field, __builtin_offsetof(field_ramp, clock), 0U}, field_member{field_member_kind_basis, __builtin_offsetof(field_ramp, basis), 0U}};
constexpr std::array combination_members{
    field_member{field_member_kind_field, __builtin_offsetof(field_combination, first), 0U},
    field_member{field_member_kind_field, __builtin_offsetof(field_combination, second), 0U},
    field_member{field_member_kind_field, __builtin_offsetof(field_combination, mask), 0U}
};
constexpr std::array picture_members{
    field_member{field_member_kind_picture, __builtin_offsetof(field_picture, picture), 0U}, field_member{field_member_kind_basis, __builtin_offsetof(field_picture, place.basis), 0U}
};
constexpr std::array volume_members{
    field_member{field_member_kind_picture, __builtin_offsetof(field_volume, volume), 0U}, field_member{field_member_kind_basis, __builtin_offsetof(field_volume, place.basis), 0U}
};
constexpr std::array touches_members{
    field_member{field_member_kind_field, __builtin_offsetof(field_touches, clock), 0U},
    field_member{field_member_kind_rows, __builtin_offsetof(field_touches, touches), sizeof(field_touch)},
    field_member{field_member_kind_basis, __builtin_offsetof(field_touches, basis), 0U}
};
constexpr std::array shape_members{
    field_member{field_member_kind_rows, __builtin_offsetof(field_shape, figures), sizeof(field_figure)}, field_member{field_member_kind_basis, __builtin_offsetof(field_shape, place.basis), 0U}
};
constexpr std::array stroke_members{field_member{field_member_kind_made, __builtin_offsetof(field_stroke, waypoints), sizeof(field_waypoint)}};

constexpr auto share_in = [](const field_repeat past, float share) static -> float {
    const float half = 0.5F * share;
    const float pair = half - std::floor(half);
    switch (past) {
    case field_repeat_continued:
        return share;
    case field_repeat_held:
        return std::clamp(share, 0.0F, 1.0F);
    case field_repeat_repeated:
        return share - std::floor(share);
    case field_repeat_mirrored:
        return pair < 0.5F ? 2.0F * pair : 2.0F - 2.0F * pair;
    }
    __builtin_verbose_trap("fields", "a ramp repeats in a way no case names");
};

constexpr std::array kinds{
    field_type{
        .name = "field_value",
        .size = sizeof(field_value),
        .derived = 0U,
        .members = nullptr,
        .member_count = 0U,
        .constant = [](const void* record, packed_float4, packed_float4* value) -> std::uint32_t {
            *value = loaded<field_value>(record).value;
            return 1U;
        },
        .moving = nullptr,
        .reach = nullptr,
        .made = nullptr
    },
    field_type{
        .name = "field_time",
        .size = sizeof(field_time),
        .derived = 1U,
        .members = time_members.data(),
        .member_count = time_members.size(),
        .constant = [](const void* record, packed_float4 clock, packed_float4* value) -> std::uint32_t {
            *value = field_time_moved(loaded<field_time>(record), clock.x, clock.z);
            return 1U;
        },
        .moving = [](const void* record) -> std::uint32_t { return loaded<field_time>(record).pace != 0.0F ? 1U : 0U; },
        .reach = nullptr,
        .made = nullptr
    },
    field_type{
        .name = "field_ramp",
        .size = sizeof(field_ramp),
        .derived = 0U,
        .members = ramp_members.data(),
        .member_count = ramp_members.size(),
        .constant = [](const void* record, packed_float4 clock, packed_float4* value) -> std::uint32_t {
            const auto ramp = loaded<field_ramp>(record);
            const float seconds = clock.x - ramp.begin;
            const float share = share_in(ramp.past, ramp.duration > 0.0F ? seconds / ramp.duration : seconds >= 0.0F ? 1.0F : 0.0F);
            *value = {ramp.past == field_repeat_continued || ramp.duration <= 0.0F ? seconds : share * ramp.duration, share, 0.0F, 0.0F};
            return ramp.shape == field_ramp_shape_time && clock.z == 0.0F ? 1U : 0U;
        },
        .moving = [](const void* record) -> std::uint32_t { return loaded<field_ramp>(record).shape == field_ramp_shape_time ? 1U : 0U; },
        .reach = nullptr,
        .made = nullptr
    },
    field_type{
        .name = "field_combination",
        .size = sizeof(field_combination),
        .derived = 1U,
        .members = combination_members.data(),
        .member_count = combination_members.size(),
        .constant = nullptr,
        .moving = nullptr,
        .reach = nullptr,
        .made = nullptr
    },
    field_type{
        .name = "field_picture",
        .size = sizeof(field_picture),
        .derived = 0U,
        .members = picture_members.data(),
        .member_count = picture_members.size(),
        .constant = nullptr,
        .moving = nullptr,
        .reach = [](const void* record, packed_float2 extent) -> float {
            const auto held = loaded<field_picture>(record);
            const bool level = held.place.turn.x == 0.0F && held.place.turn.y == 0.0F && held.place.turn.z == 0.0F && held.sampling != field_sampling_fixed;
            const bool whole = held.extent.x <= 0.0F || held.extent.y <= 0.0F;
            const float moved = std::hypot(held.place.origin.x * extent.x, held.place.origin.y * extent.y);
            const bool known = extent.x > 0.0F && extent.y > 0.0F;
            const bool still = held.place.origin.x == 0.0F && held.place.origin.y == 0.0F;
            const float anywhere = known ? std::hypot(extent.x, extent.y) : std::numeric_limits<float>::infinity();
            return level && whole && (known || still) ? std::min(moved, anywhere) : anywhere;
        },
        .made = nullptr
    },
    field_type{
        .name = "field_volume",
        .size = sizeof(field_volume),
        .derived = 0U,
        .members = volume_members.data(),
        .member_count = volume_members.size(),
        .constant = nullptr,
        .moving = nullptr,
        .reach = nullptr,
        .made = nullptr
    },
    field_type{
        .name = "field_touches",
        .size = sizeof(field_touches),
        .derived = 0U,
        .members = touches_members.data(),
        .member_count = touches_members.size(),
        .constant = nullptr,
        .moving = [](const void* record) -> std::uint32_t { return loaded<field_touches>(record).touches.count != 0U ? 1U : 0U; },
        .reach = nullptr,
        .made = nullptr
    },
    field_type{
        .name = "field_pressing", .size = sizeof(field_pressing), .derived = 0U, .members = nullptr, .member_count = 0U, .constant = nullptr, .moving = nullptr, .reach = nullptr, .made = nullptr
    },
    field_type{
        .name = "field_shape",
        .size = sizeof(field_shape),
        .derived = 0U,
        .members = shape_members.data(),
        .member_count = shape_members.size(),
        .constant = nullptr,
        .moving = nullptr,
        .reach = nullptr,
        .made = nullptr
    },
    field_type{
        .name = "field_stroke",
        .size = sizeof(field_stroke),
        .derived = 0U,
        .members = stroke_members.data(),
        .member_count = stroke_members.size(),
        .constant = nullptr,
        .moving = nullptr,
        .reach = nullptr,
        .made = [](const void* record, void* _Nullable bytes) -> field_made {
            const auto stroke = loaded<field_stroke>(record);
            const std::size_t length = field_tree_size(stroke.waypoints.first, stroke.waypoints.count);
            std::ranges::for_each(once(bytes != nullptr && length != 0U, static_cast<field_tree*>(bytes)),
                [&](field_tree* tree) { field_tree_write(stroke.waypoints.first, stroke.waypoints.count, stroke.corner, tree); });
            return {.bytes = length, .reason = length == 0U && stroke.waypoints.count != 0U ? std::uint32_t{field_refusal_capacity} : 0U, .entry = 0U, .part = 0U, .reserved = 0U};
        }
    }
};

static_assert(kinds.size() + 1U == field_kind_added);

// --- [ANSWERS]

auto lanes_of(const packed_float4& value) -> std::array<float, 4> { return {value.x, value.y, value.z, value.w}; }

auto between(std::span<const field_knot> knots, field_blend blend, float at, std::size_t lane) -> float {
    const auto value = [&](std::size_t index) { return lanes_of(knots[index].value)[lane]; };
    const auto after = static_cast<std::size_t>(std::ranges::distance(knots.begin(), std::ranges::upper_bound(knots, at, {}, &field_knot::at)));
    const auto drawn = [&] {
        const std::size_t from = after - 1U;
        const float span = knots[after].at - knots[from].at;
        const float s = at - knots[from].at;
        const float steepness = (value(after) - value(from)) / span;
        const auto joined = [&](float reach, float rise) {
            const float other = rise / reach;
            const float parabola = (steepness * reach + other * span) / (reach + span);
            const float least = std::min({std::fabs(steepness), std::fabs(other), 0.5F * std::fabs(parabola)});
            const float sign = (steepness > 0.0F ? 1.0F : steepness < 0.0F ? -1.0F : 0.0F) + (other > 0.0F ? 1.0F : other < 0.0F ? -1.0F : 0.0F);
            return reach > 0.0F ? sign * least : steepness;
        };
        const std::size_t before = from > 0U ? from - 1U : from;
        const std::size_t beyond = std::min(after + 1U, knots.size() - 1U);
        const float entering = blend == field_blend_smooth ? joined(knots[from].at - knots[before].at, value(from) - value(before)) : steepness;
        const float leaving = blend == field_blend_smooth ? joined(knots[beyond].at - knots[after].at, value(beyond) - value(after)) : steepness;
        const float second = (3.0F * steepness - 2.0F * entering - leaving) / span;
        const float third = (entering + leaving - 2.0F * steepness) / (span * span);
        return blend == field_blend_step ? value(from) : value(from) + s * (entering + s * (second + s * third));
    };
    return after == 0U ? value(0U) : after == knots.size() ? value(knots.size() - 1U) : drawn();
}

auto answer(const Followed& following, const packed_float4& followed) -> std::array<float, 4> {
    const field_control& control = following.control;
    const auto levels = lanes_of(followed);
    const auto level = [&](std::size_t lane) -> float {
        switch (control.lane) {
        case field_lane_x:
        case field_lane_y:
        case field_lane_z:
        case field_lane_w:
            return levels[std::to_underlying(control.lane)];
        case field_lane_each:
            return levels[lane];
        case field_lane_luminance:
            return 0.2126F * levels[0] + 0.7152F * levels[1] + 0.0722F * levels[2];
        }
        __builtin_verbose_trap("fields", "a control follows a lane no case names");
    };
    constexpr float middle = 0.5F;
    const auto lane = [&](std::size_t index) {
        const float at = control.response.measure == field_measure_value ? level(index) : middle;
        return following.knots.empty() ? level(index) : between(following.knots, control.response.blend, at, index);
    };
    return {lane(0U), lane(1U), lane(2U), lane(3U)};
}

auto store(std::span<std::byte> record, const field_control& control, const std::array<float, 4>& values) -> void {
    const auto put = [&]<typename Number>(std::size_t lane, Number value) { store(record, control.offset + lane * sizeof(Number), value); };
    const auto counted = [](float value) { return std::max(std::rint(value), 0.0F); };
    std::ranges::for_each(std::views::indices(std::size_t{control.lanes}), [&](std::size_t lane) -> void {
        switch (control.scalar) {
        case parameter_scalar_float32:
            return put(lane, values[lane]);
        case parameter_scalar_uint32:
            return put(lane, static_cast<std::uint32_t>(counted(values[lane])));
        case parameter_scalar_int32:
            return put(lane, static_cast<std::int32_t>(std::rint(values[lane])));
        case parameter_scalar_uint16:
            return put(lane, static_cast<std::uint16_t>(counted(values[lane])));
        case parameter_scalar_uint8:
            return put(lane, static_cast<std::uint8_t>(counted(values[lane])));
        }
        __builtin_verbose_trap("fields", "a control holds a number no case names");
    });
}

// --- [PLANNING]

auto type_of(const field_graph& graph, std::uint32_t type) -> const field_type* _Nullable {
    const auto added = records(graph.added, graph.added_count);
    const auto among = [&] { return type - field_kind_added < added.size() ? &added[type - field_kind_added] : nullptr; };
    return type == field_kind_none ? nullptr : type < field_kind_added ? &kinds[type - 1U] : among();
}

auto members_of(const field_type& type [[clang::lifetimebound]], field_member_kind kind) {
    return records(type.members, type.member_count) | std::views::filter([kind](const field_member& member) { return member.kind == kind; });
}

auto controls_of(const field_node& node [[clang::lifetimebound]]) -> std::span<const field_control> { return records(node.controls, node.control_count); }

auto folds(const std::optional<packed_float4>& constant, const field_control& control) -> bool {
    return constant.has_value() && (control.response.knots.count < 2U || control.response.blend <= field_blend_step);
}

auto following(const field_graph& graph, const field_control& control) -> Followed {
    const auto measurements = records(graph.measurements, graph.measurement_count);
    const auto measured = std::ranges::find_if(measurements, [&](const field_measurement& held) { return held.field == control.field && held.measure == control.response.measure; });
    const bool resolved = control.response.measure != field_measure_value && measured != measurements.end();
    Followed found{.control = control, .knots = std::ranges::to<std::vector>(records(control.response.knots.first, control.response.knots.count))};
    std::ranges::for_each(once(resolved, 0) | std::views::transform([&](int) -> const field_distribution& { return *measured->distribution; }), [&](const field_distribution& distribution) {
        std::ranges::for_each(found.knots, [&](field_knot& knot) { knot.at = field_distribution_value(&distribution, knot.at); });
        found.control.response.measure = field_measure_value;
    });
    return found;
}

auto fault_of(const Followed& found) -> std::optional<Refused> {
    const field_control& control = found.control;
    const auto measure = std::to_underlying(control.response.measure);
    return control.rows != 0U ? std::optional{Refused{field_refusal_list, control.field, {.bytes = 0U, .reason = 0U, .entry = control.rows, .part = control.row, .reserved = 0U}}}
           : control.response.measure != field_measure_value
               ? std::optional{Refused{field_refusal_distribution, control.field, {.bytes = 0U, .reason = measure, .entry = 0U, .part = 0U, .reserved = 0U}}}
               : std::nullopt;
}

auto listed(field_member_kind kind) -> bool { return kind == field_member_kind_rows || kind == field_member_kind_authored || kind == field_member_kind_made; }

auto refused(const field_graph& graph) -> std::optional<Refused> {
    const auto nodes = records(graph.fields, graph.field_count);
    const auto fault = [&](std::size_t index) -> field_refusal {
        const field_node& node = nodes[index];
        const field_type* _Nullable type = type_of(graph, node.type);
        const auto ordered = [&] {
            const auto record = bytes_at(node.record, type->size);
            const auto rows_there = [&](const field_control& control) {
                return std::ranges::any_of(records(type->members, type->member_count), [&](const field_member& member) {
                    return listed(member.kind) && member.size != 0U && member.offset + 1U == control.rows && control.row < stored_at<List>(record, member.offset).count;
                });
            };
            return std::ranges::all_of(members_of(*type, field_member_kind_field), [&](const field_member& member) {
                return stored_at<std::uint32_t>(record, member.offset) <= index;
            }) && std::ranges::all_of(controls_of(node), [&](const field_control& control) { return control.field != 0U && control.field <= index && (control.rows == 0U || rows_there(control)); });
        };
        return type == nullptr ? field_refusal_type : ordered() ? field_refusal_none : field_refusal_order;
    };
    auto faults = std::views::indices(nodes.size())
                  | std::views::transform([&](std::size_t index) { return Refused{.cause = fault(index), .field = index + 1UZ}; })
                  | std::views::filter([](const Refused& found) { return found.cause != field_refusal_none; });
    const auto first = faults.begin();
    const auto missing = [&](std::uint32_t number) { return number == 0U || number > nodes.size(); };
    const bool outside = std::ranges::any_of(records(graph.controls, graph.control_count), missing, &field_control::field) || std::ranges::any_of(records(graph.results, graph.result_count), missing);
    return first != faults.end() ? std::optional{*first} : outside ? std::optional{Refused{field_refusal_order, 0UZ}} : std::nullopt;
}

auto planned(const field_graph& graph, const std::vector<Planned>& before, std::size_t index) -> Planned {
    const field_node& node = records(graph.fields, graph.field_count)[index];
    const field_type& type = *type_of(graph, node.type);
    Planned plan{
        .type = node.type,
        .record = std::ranges::to<std::vector>(bytes_at(node.record, type.size)),
        .lists = {},
        .inputs = {},
        .own = {},
        .reads = {},
        .constant = std::nullopt,
        .fault = std::nullopt,
        .source = index,
        .placed = false
    };
    auto lists = records(type.members, type.member_count) | std::views::filter([](const field_member& member) { return listed(member.kind) && member.size != 0U; });
    std::ranges::for_each(lists, [&](const field_member& member) {
        const auto list = stored_at<List>(plan.record, member.offset);
        plan.lists.push_back(std::ranges::to<std::vector>(bytes_at(list.first, std::size_t{list.count} * member.size)));
        store(plan.record, member.offset, List{plan.lists.back().data(), list.count, list.offset});
    });
    const auto held_by = [&](const field_control& control) -> std::span<std::byte> {
        const auto found = std::ranges::find_if(lists, [&](const field_member& member) { return member.offset + 1U == control.rows; });
        const auto row = [&] { return std::span{plan.lists[static_cast<std::size_t>(std::ranges::distance(lists.begin(), found))]}.subspan(std::size_t{control.row} * (*found).size, (*found).size); };
        return control.rows == 0U ? std::span{plan.record} : found == lists.end() ? std::span<std::byte>{} : row();
    };
    std::ranges::for_each(controls_of(node), [&](const field_control& control) {
        const auto& followed = before[control.field - 1UZ].constant;
        const Followed found = following(graph, control);
        plan.reads.push_back(control.field - 1UZ);
        folds(followed, control) ? store(held_by(control), control, answer(found, *followed)) : plan.own.push_back(found);
    });
    std::ranges::for_each(members_of(type, field_member_kind_field), [&](const field_member& member) {
        const auto number = stored_at<std::uint32_t>(plan.record, member.offset);
        plan.inputs.append_range(once(number != 0U, Input{number - 1UZ, member.offset}));
        plan.reads.append_range(once(number != 0U, number - 1UZ));
    });
    auto faults = plan.own | std::views::transform(fault_of) | std::views::join;
    const auto fault = faults.begin();
    const auto varying = plan.reads | std::views::filter([&](std::size_t field) { return !before[field].constant.has_value(); }) | std::views::transform([&](std::size_t field) {
        return before[field].source;
    }) | std::ranges::to<std::vector>();
    const packed_float4 now = plan.inputs.empty() ? packed_float4{graph.time, 0.0F, graph.shutter, 0.0F} : before[plan.inputs.front().field].constant.value_or(packed_float4{});
    packed_float4 value{};
    const bool even = varying.empty() && plan.own.empty() && type.constant != nullptr && type.constant(plan.record.data(), now, &value) != 0U;
    const auto among = [&](std::uint32_t basis) { return basis == field_basis_site || basis == field_basis_stock; };
    auto bases = members_of(type, field_member_kind_basis) | std::views::transform([&](const field_member& member) { return stored_at<std::uint32_t>(plan.record, member.offset); });
    auto surfaces = members_of(type, field_member_kind_surface);
    const bool stands = bases.begin() != bases.end() ? std::ranges::any_of(bases, among) : surfaces.begin() == surfaces.end() && type.derived == 0U && !even;
    plan.constant = even ? std::optional{value} : std::nullopt;
    plan.fault = fault != faults.end() ? std::optional{*fault} : std::nullopt;
    plan.source = type.derived != 0U && !varying.empty() && std::ranges::all_of(varying, std::bind_front(std::equal_to{}, varying.front())) ? varying.front() : index;
    plan.placed = !even && (stands || std::ranges::any_of(plan.reads, [&](std::size_t field) { return before[field].placed; }));
    return plan;
}

auto read_by(const Planned& plan) -> std::vector<std::size_t> {
    const auto inputs = plan.inputs | std::views::transform(&Input::field);
    const auto own = plan.own | std::views::transform([](const Followed& found) { return found.control.field - 1UZ; });
    return plan.constant ? std::vector<std::size_t>{} : std::views::concat(inputs, own) | std::ranges::to<std::vector<std::size_t>>();
}

auto reached(std::size_t count, const std::vector<std::size_t>& roots, auto next) -> std::vector<std::size_t> {
    std::vector<bool> seen(count);
    std::vector<std::size_t> order;
    const auto visit = [&](this const auto& self, std::size_t field) -> void {
        const bool entered = !seen[field];
        seen[field] = true;
        std::ranges::for_each(entered ? next(field) : std::vector<std::size_t>{}, self);
        order.append_range(once(entered, field));
    };
    std::ranges::for_each(roots, visit);
    return order;
}

struct Places {
    std::vector<std::size_t> last;
    std::vector<std::uint8_t> of;
    std::array<std::size_t, field_places> until{};
    std::optional<Refused> refused;

    Places(const std::vector<Planned>& plans, const std::vector<std::size_t>& order)
        : last(plans.size()), of(plans.size(), std::uint8_t{field_places}) {
        std::ranges::for_each(std::views::indices(order.size()), [&](std::size_t step) { std::ranges::for_each(read_by(plans[order[step]]), [&](std::size_t field) { last[field] = step; }); });
        std::ranges::for_each(std::views::indices(order.size()), [&](std::size_t step) { take(step, order[step]); });
    }

private:
    auto take(std::size_t step, std::size_t field) -> void {
        const bool kept = last[field] > step;
        const auto open = std::ranges::find_if(until, [step](std::size_t end) { return end <= step; });
        const auto place = kept ? static_cast<std::size_t>(std::ranges::distance(until.begin(), open)) : until.size();
        of[field] = static_cast<std::uint8_t>(place);
        std::ranges::fill(std::span{until}.subspan(place) | std::views::take(1), last[field]);
        refused = refused || !kept || place < until.size() ? refused : std::optional{Refused{field_refusal_places, field + 1UZ}};
    }
};

// --- [CHAINS]

class Chain {
public:
    std::vector<std::byte> bytes;
    std::vector<const field_picture_slot*> pictures;
    std::optional<Refused> refused;
    float reach{};
    bool content{};

    Chain(const field_graph& graph, const std::vector<Planned>& plans, const std::vector<Followed>& roots, const std::vector<std::size_t>& order, const Places& places)
        : graph_{graph}, plans_{plans}, roots_{roots}, places_{places} {
        append(bytes, field_chain_header{});
        std::ranges::for_each(order, std::bind_front(&Chain::add, this));
        store(bytes, 0UZ, field_chain_header{static_cast<std::uint32_t>(bytes.size()), static_cast<std::uint32_t>(order.size()), static_cast<std::uint32_t>(pictures.size()), 0U});
    }

private:
    const field_graph& graph_;
    const std::vector<Planned>& plans_;
    const std::vector<Followed>& roots_;
    const Places& places_;

    auto number(const field_picture_slot& slot) -> std::uint32_t {
        const auto same = [&](const field_picture_slot* held) {
            const bool named = slot.path == held->path || (slot.path != nullptr && held->path != nullptr && std::strcmp(slot.path, held->path) == 0);
            return slot.texture == held->texture && slot.content == held->content && named;
        };
        const auto found = static_cast<std::size_t>(std::ranges::distance(pictures.begin(), std::ranges::find_if(pictures, same)));
        pictures.append_range(once(found == pictures.size(), &slot));
        return static_cast<std::uint32_t>(found + 1UZ);
    }

    auto reached_by(const Planned& plan, const field_type& type) const -> float {
        const auto far = [&](std::span<const std::byte> record) { return type.reach != nullptr ? type.reach(record.data(), graph_.extent) : 0.0F; };
        const auto moved = [&](const Followed& found) {
            const auto at_knot = [&](const field_knot& knot) {
                auto record = plan.record;
                store(record, found.control, lanes_of(knot.value));
                return far(record);
            };
            return std::ranges::fold_left(found.knots | std::views::transform(at_knot), 0.0F, std::ranges::max);
        };
        const bool alone = plan.own.size() == 1UZ && !plan.own.front().knots.empty();
        const float anywhere = graph_.extent.x > 0.0F && graph_.extent.y > 0.0F ? std::hypot(graph_.extent.x, graph_.extent.y) : std::numeric_limits<float>::infinity();
        return plan.own.empty() || type.reach == nullptr ? far(plan.record) : alone ? moved(plan.own.front()) : anywhere;
    }

    auto picture(std::vector<std::byte>& record, const field_picture_slot& slot, std::uint32_t offset, const Planned& plan, const field_type& type) -> void {
        const bool supplied = slot.texture != nullptr || slot.path != nullptr;
        const auto numbered = [&] { return field_picture_slot{.texture = nullptr, .path = nullptr, .content = slot.content, .slot = number(slot)}; };
        const auto under = [&] {
            content = true;
            reach = std::max(reach, reached_by(plan, type));
            return slot;
        };
        store(record, offset, supplied ? numbered() : under());
    }

    auto add(std::size_t field) -> void {
        const Planned& plan = plans_[field];
        const field_type& type = *type_of(graph_, plan.constant ? std::uint32_t{field_kind_value} : plan.type);
        std::vector<std::byte> record =
            plan.constant ? std::ranges::to<std::vector>(std::as_bytes(std::span{std::array{field_value{.value = *plan.constant, .least = 0.0F, .most = 0.0F, .unit = parameter_unit_one}}}))
                          : plan.record;
        const auto own = plan.constant ? std::vector<Followed>{} : plan.own;
        const auto followers = roots_ | std::views::filter([&](const Followed& found) { return found.control.field == field + 1UZ; }) | std::ranges::to<std::vector>();
        const auto results = records(graph_.results, graph_.result_count);
        const auto result = std::ranges::find(results, field + 1UZ);
        const auto varies = [&](const Input& input) { return !plans_[input.field].constant.has_value(); };
        const bool linked = plan.inputs.size() > 1UZ && varies(plan.inputs[0]) && varies(plan.inputs[1]) && plans_[plan.inputs[0].field].source == plans_[plan.inputs[1].field].source;
        const std::size_t start = bytes.size();
        const std::size_t rows = start + sizeof(field_step);
        const std::size_t held = rows + (own.size() + followers.size()) * sizeof(field_follower);
        std::ranges::for_each(plan.inputs | std::views::take(plan.constant ? 0 : std::numeric_limits<std::ptrdiff_t>::max()),
            [&](const Input& input) { store(record, input.offset, std::uint32_t{places_.of[input.field]} + 1U); });
        std::ranges::for_each(members_of(type, field_member_kind_picture), [&](const field_member& member) {
            const auto stated = bytes_at(records(graph_.fields, graph_.field_count)[field].record, type.size).subspan(member.offset);
            picture(record, *static_cast<const field_picture_slot*>(static_cast<const void*>(stated.data())), member.offset, plan, type);
        });
        bytes.resize(held);
        bytes.append_range(record);
        align(bytes);
        std::ranges::for_each(std::views::enumerate(std::views::concat(own, followers)), [&](const auto& numbered) {
            const auto& [index, found] = numbered;
            const field_control& control = found.control;
            const std::size_t row = rows + static_cast<std::size_t>(index) * sizeof(field_follower);
            store(bytes,
                row,
                field_follower{
                    .knots = static_cast<std::uint32_t>(found.knots.size()),
                    .first = static_cast<std::uint32_t>(bytes.size() - row),
                    .offset = control.offset,
                    .place = static_cast<std::uint16_t>(static_cast<std::size_t>(index) < own.size() ? places_.of[control.field - 1UZ] + 1U : 0U),
                    .lanes = static_cast<std::uint8_t>(control.lanes),
                    .reach = static_cast<std::uint8_t>(control.reach),
                    .lane = control.lane,
                    .scalar = control.scalar,
                    .blend = control.response.blend,
                    .reserved = 0U
                });
            bytes.append_range(std::as_bytes(std::span{found.knots}));
        });
        align(bytes);
        std::ranges::for_each(members_of(type, field_member_kind_rows), [&](const field_member& member) {
            const auto list = stored_at<List>(record, member.offset);
            store(bytes, held + member.offset, List{nullptr, list.count, static_cast<std::uint32_t>(bytes.size() - start)});
            bytes.append_range(bytes_at(list.first, std::size_t{list.count} * member.size));
            align(bytes);
        });
        std::ranges::for_each(members_of(type, field_member_kind_made), [&](const field_member& member) {
            const auto made = type.made(plan.record.data(), nullptr);
            const std::size_t first = bytes.size();
            const auto rows_made = once(made.reason == 0U, made.bytes);
            store(bytes, held + member.offset, List{nullptr, stored_at<List>(record, member.offset).count, static_cast<std::uint32_t>(first - start)});
            std::ranges::for_each(rows_made, [&](std::size_t length) {
                bytes.resize(first + length);
                type.made(plan.record.data(), std::span{bytes}.subspan(first).data());
                align(bytes);
            });
            refused = refused || made.reason == 0U ? refused : std::optional{Refused{field_refusal_record, field + 1UZ, made}};
        });
        std::ranges::for_each(members_of(type, field_member_kind_authored), [&](const field_member& member) { store(bytes, held + member.offset, List{}); });
        store(bytes,
            start,
            field_step{
                .stride = static_cast<std::uint32_t>(bytes.size() - start),
                .type = static_cast<std::uint16_t>(plan.constant ? std::uint32_t{field_kind_value} : plan.type),
                .place = places_.of[field],
                .flags = static_cast<field_step_flags>((linked ? field_step_flags_linked : field_step_flags_none) | (plan.placed ? field_step_flags_placed : field_step_flags_none)),
                .own = static_cast<std::uint16_t>(own.size()),
                .followers = static_cast<std::uint16_t>(followers.size()),
                .result = result != results.end() ? static_cast<std::uint32_t>(std::ranges::distance(results.begin(), result)) + 1U : 0U
            });
    }
};

auto refusal(const Refused& found) -> field_lowered {
    return {
        .refusal = found.cause,
        .field = static_cast<std::uint32_t>(found.field),
        .reason = found.made.reason,
        .entry = found.made.entry,
        .part = found.made.part,
        .bytes = 0U,
        .steps = 0U,
        .pictures = 0U,
        .moving = 0U,
        .content = 0U,
        .reach = 0.0F
    };
}

auto stored_answers(const field_storage& storage, const std::vector<Followed>& even, const std::vector<Planned>& plans) -> void {
    const auto lists = records(storage.lists, storage.list_count);
    std::ranges::for_each(even, [&](const Followed& found) {
        const field_control& control = found.control;
        const auto list = std::ranges::find(lists, control.rows, &field_list::place);
        const auto row = [&] { return records(static_cast<std::byte*>(list->rows), std::size_t{list->count} * list->size).subspan(std::size_t{control.row} * list->size, list->size); };
        const auto whole = [&] { return records(static_cast<std::byte*>(storage.record), control.offset + std::size_t{control.lanes} * parameter_scalar_size(control.scalar)); };
        const auto room = control.rows == 0U ? whole() : list != lists.end() ? row() : std::span<std::byte>{};
        std::ranges::for_each(once(!room.empty(), room), [&](std::span<std::byte> held) { store(held, control, answer(found, *plans[control.field - 1UZ].constant)); });
    });
}

auto lowered(const field_graph& graph, const field_storage& storage) -> field_lowered {
    const auto results = records(graph.results, graph.result_count) | std::views::transform([](std::uint32_t number) { return number - 1UZ; });
    std::vector<Planned> plans;
    std::ranges::for_each(std::views::indices(graph.field_count), [&](std::size_t index) { plans.push_back(planned(graph, plans, index)); });
    const auto controls =
        records(graph.controls, graph.control_count) | std::views::transform([&](const field_control& control) { return following(graph, control); }) | std::ranges::to<std::vector>();
    const auto even = [&](const Followed& found) { return folds(plans[found.control.field - 1UZ].constant, found.control); };
    const auto constant = controls | std::views::filter(even) | std::ranges::to<std::vector>();
    const auto varying = controls | std::views::filter(std::not_fn(even)) | std::ranges::to<std::vector>();
    const auto field_of = [](const Followed& found) { return found.control.field - 1UZ; };
    const auto roots = [&](const auto& from) { return std::views::concat(from | std::views::transform(field_of), results) | std::ranges::to<std::vector<std::size_t>>(); };
    const auto order = reached(plans.size(), roots(varying), [&](std::size_t field) { return read_by(plans[field]); });
    const auto every = reached(plans.size(), roots(controls), [&](std::size_t field) { return plans[field].reads; });
    const bool moving = std::ranges::any_of(every, [&](std::size_t field) {
        const field_type& type = *type_of(graph, plans[field].type);
        return type.moving != nullptr && type.moving(plans[field].record.data()) != 0U;
    });
    const auto written = [&](const Chain& chain) -> field_lowered {
        const std::size_t length = order.empty() ? 0UZ : chain.bytes.size();
        const auto room = records(static_cast<std::byte*>(storage.bytes), storage.capacity);
        const auto slots = records(storage.pictures, storage.picture_capacity);
        const bool fits = (room.empty() || length <= room.size()) && (slots.empty() || chain.pictures.size() <= slots.size());
        stored_answers(storage, constant, plans);
        std::ranges::copy(chain.bytes | std::views::take(fits && !room.empty() ? static_cast<std::ptrdiff_t>(length) : 0), room.begin());
        std::ranges::copy(chain.pictures | std::views::take(fits && !slots.empty() ? std::ranges::ssize(chain.pictures) : 0), slots.begin());
        return {
            .refusal = fits ? field_refusal_none : field_refusal_capacity,
            .field = 0U,
            .reason = 0U,
            .entry = 0U,
            .part = 0U,
            .bytes = static_cast<std::uint32_t>(length),
            .steps = static_cast<std::uint32_t>(order.size()),
            .pictures = static_cast<std::uint32_t>(chain.pictures.size()),
            .moving = moving ? 1U : 0U,
            .content = chain.content ? 1U : 0U,
            .reach = chain.reach
        };
    };
    const Places places{plans, order};
    auto faults = std::views::concat(order | std::views::transform([&](std::size_t field) { return plans[field].fault; }), varying | std::views::transform(fault_of)) | std::views::join;
    const auto fault = faults.begin();
    const auto long_chain = order.size() > field_steps_limit ? std::optional{Refused{field_refusal_steps, order.back() + 1UZ}} : places.refused;
    const auto stopped = fault != faults.end() ? std::optional{*fault} : long_chain;
    const auto chained = [&] {
        const Chain chain{graph, plans, varying, order, places};
        return chain.refused ? refusal(*chain.refused) : written(chain);
    };
    return stopped ? refusal(*stopped) : chained();
}

}

// --- [EXPORTED]

auto field_kind_type(const field_kind kind) -> const field_type* { return &kinds[std::to_underlying(kind) - 1U]; }

auto field_graph_lower(const field_graph* const graph, const field_storage* const storage) -> field_lowered try {
    const auto fault = refused(*graph);
    return fault ? refusal(*fault) : lowered(*graph, *storage);
} catch (const std::bad_alloc&) {
    return refusal({field_refusal_memory, 0UZ});
}

#pragma clang assume_nonnull end
