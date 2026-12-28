#include "lowering.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <limits>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "control.h"
#include "data/outcomes/borrowed.hpp"
#include "evaluation.h"
#include "field.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "noise.h"
#include "ornament.h"
#include "pictures.h"
#include "preparation.h"
#include "scatter.h"
#include "section.h"
#include "shapes.h"
#include "values.h"
#include "visits.hpp"

#pragma clang assume_nonnull begin

namespace {

using data::outcomes::borrowed;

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
    std::vector<std::byte> record;
    std::vector<std::vector<std::byte>> lists;
    std::vector<Input> inputs;
    std::vector<Followed> own;
    std::vector<std::size_t> reads;
    std::optional<Refused> fault;
    std::size_t source;
    std::optional<std::array<float, 4>> constant;
    std::uint32_t type;
    bool pieces;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BYTES]

auto bytes_at(const void* _Nullable first [[clang::lifetimebound]], std::size_t length) -> std::span<const std::byte> { return borrowed(static_cast<const std::byte*>(first), length); }

auto room_at(void* _Nullable first [[clang::lifetimebound]], std::size_t length) -> std::span<std::byte> { return borrowed(static_cast<std::byte*>(first), length); }

template <typename Value>
auto stored_at(std::span<const std::byte> bytes, std::size_t offset) -> Value {
    std::array<std::byte, sizeof(Value)> held{};
    std::ranges::copy(bytes.subspan(offset, held.size()), held.begin());
    return std::bit_cast<Value>(held);
}

template <typename Record>
constexpr auto loaded = [](const void* record) static -> Record { return stored_at<Record>(bytes_at(record, sizeof(Record)), 0UZ); };

template <typename Value>
auto append(std::vector<std::byte>& bytes, const Value& value) -> void {
    bytes.append_range(std::as_bytes(std::span{&value, 1UZ}));
}

template <typename Value>
auto store(std::span<std::byte> bytes, std::size_t offset, const Value& value) -> void {
    std::ranges::copy(std::as_bytes(std::span{&value, 1UZ}), bytes.subspan(offset).begin());
}

auto align(std::vector<std::byte>& bytes) -> void { bytes.resize((bytes.size() + field_alignment - 1UZ) / field_alignment * field_alignment); }

template <typename Item>
auto joined(std::vector<Item> held, const auto& more) -> std::vector<Item> {
    held.append_range(more);
    return held;
}

auto lanes_of(const packed_float4& value) -> std::array<float, 4> { return {value.x, value.y, value.z, value.w}; }

auto packed(const std::array<float, 4>& lanes) -> packed_float4 { return {lanes[0], lanes[1], lanes[2], lanes[3]}; }

// --- [CONSTANTS]

auto routed(const std::array<float, 4>& levels, field_lane lane) -> std::array<float, 4> {
    const auto alone = [](float level) static { return std::array{level, level, level, level}; };
    switch (lane) {
    case field_lane_x:
    case field_lane_y:
    case field_lane_z:
    case field_lane_w:
        return alone(levels[std::to_underlying(lane)]);
    case field_lane_each:
        return levels;
    case field_lane_luminance:
        return alone(0.2126F * levels[0] + 0.7152F * levels[1] + 0.0722F * levels[2]);
    }
    __builtin_verbose_trap("fields", "a control follows a lane no case names");
}

// --- [KINDS]

constexpr auto member(field_member_kind kind, std::size_t offset, std::size_t size = 0UZ) -> field_member {
    return {.kind = kind, .offset = static_cast<std::uint32_t>(offset), .size = static_cast<std::uint32_t>(size)};
}

constexpr std::array time_members{member(field_member_kind_field, offsetof(field_time, clock))};
constexpr std::array ramp_members{
    member(field_member_kind_field, offsetof(field_ramp, along)),
    member(field_member_kind_basis, offsetof(field_ramp, basis)),
    member(field_member_kind_laid, offsetof(field_ramp, end), sizeof(field_ramp::end))
};
constexpr std::array combination_members{
    member(field_member_kind_field, offsetof(field_combination, first)),
    member(field_member_kind_field, offsetof(field_combination, second)),
    member(field_member_kind_field, offsetof(field_combination, mask))
};
constexpr std::array picture_members{
    member(field_member_kind_picture, offsetof(field_picture, picture)),
    member(field_member_kind_basis, offsetof(field_picture, place.basis)),
    member(field_member_kind_laid, offsetof(field_picture, place.turn), sizeof(field_placement::turn)),
    member(field_member_kind_laid, offsetof(field_picture, extent), sizeof(field_picture::extent))
};
constexpr std::array touches_members{
    member(field_member_kind_field, offsetof(field_touches, clock)),
    member(field_member_kind_rows, offsetof(field_touches, touches), sizeof(field_touch)),
    member(field_member_kind_basis, offsetof(field_touches, basis)),
    member(field_member_kind_laid, offsetof(field_touches, wavelength), sizeof(field_touches::wavelength))
};
constexpr std::array pressing_members{
    member(field_member_kind_rows, offsetof(field_pressing, corners), sizeof(field_section_corner)),
    member(field_member_kind_field, offsetof(field_pressing, path)),
    member(field_member_kind_laid, offsetof(field_pressing, pitch), sizeof(field_pressing::pitch)),
    member(field_member_kind_laid, offsetof(field_pressing, turn), sizeof(field_pressing::turn)),
    member(field_member_kind_laid, offsetof(field_pressing, skew), sizeof(field_pressing::skew))
};
constexpr std::array shape_members{
    member(field_member_kind_rows, offsetof(field_shape, figures), sizeof(field_figure)),
    member(field_member_kind_picture, offsetof(field_shape, picture)),
    member(field_member_kind_basis, offsetof(field_shape, place.basis)),
    member(field_member_kind_laid, offsetof(field_shape, place.turn), sizeof(field_placement::turn))
};
constexpr std::array noise_members{
    member(field_member_kind_field, offsetof(field_noise, clock)),
    member(field_member_kind_basis, offsetof(field_noise, place.basis)),
    member(field_member_kind_laid, offsetof(field_noise, place.turn), sizeof(field_placement::turn)),
    member(field_member_kind_laid, offsetof(field_noise, wavelength), sizeof(field_noise::wavelength)),
    member(field_member_kind_laid, offsetof(field_noise, octaves.lacunarity), sizeof(metal_octaves_parameters::lacunarity)),
    member(field_member_kind_laid, offsetof(field_noise, octaves.turn), sizeof(metal_octaves_parameters::turn)),
    member(field_member_kind_laid, offsetof(field_noise, wave.detail_scale), sizeof(metal_wave_noise_parameters::detail_scale))
};
constexpr std::array scatter_members{
    member(field_member_kind_field, offsetof(field_scatter, clock)),
    member(field_member_kind_basis, offsetof(field_scatter, place.basis)),
    member(field_member_kind_laid, offsetof(field_scatter, place.turn), sizeof(field_placement::turn)),
    member(field_member_kind_laid, offsetof(field_scatter, elements.spacing), sizeof(metal_scatter_parameters::spacing))
};
constexpr std::array stroke_members{member(field_member_kind_made, offsetof(field_stroke, waypoints), sizeof(field_waypoint))};
constexpr std::array ornament_members{
    member(field_member_kind_authored, offsetof(field_ornament, design.corners), sizeof(shading_ornament_corner)),
    member(field_member_kind_authored, offsetof(field_ornament, design.tiles), sizeof(shading_ornament_tile)),
    member(field_member_kind_authored, offsetof(field_ornament, design.joins), sizeof(shading_ornament_join)),
    member(field_member_kind_authored, offsetof(field_ornament, design.arcs), sizeof(shading_ornament_arc)),
    member(field_member_kind_authored, offsetof(field_ornament, design.choices), sizeof(shading_ornament_choice)),
    member(field_member_kind_made, offsetof(field_ornament, made), sizeof(shading_ornament_rows)),
    member(field_member_kind_basis, offsetof(field_ornament, place.basis)),
    member(field_member_kind_laid, offsetof(field_ornament, place.turn), sizeof(field_placement::turn)),
    member(field_member_kind_laid, offsetof(field_ornament, size), sizeof(field_ornament::size))
};

auto farthest(packed_float2 extent) -> float { return extent.x > 0.0F && extent.y > 0.0F ? std::hypot(extent.x, extent.y) : std::numeric_limits<float>::infinity(); }

constexpr std::array kinds{
    field_type{
        .name = "field_value",
        .size = sizeof(field_value),
        .constant = [](const void* record, const packed_float4*, packed_float4* value) -> std::uint32_t {
            *value = loaded<field_value>(record).value;
            return 1U;
        }
    },
    field_type{
        .name = "field_time",
        .size = sizeof(field_time),
        .derived = 1U,
        .members = time_members.data(),
        .member_count = time_members.size(),
        .constant = [](const void* record, const packed_float4* inputs, packed_float4* value) -> std::uint32_t {
            const auto moved = field_time_moved(loaded<field_time>(record), inputs[0].x, inputs[0].z);
            *value = moved;
            return moved.z == 0.0F ? 1U : 0U;
        },
        .moving = [](const void* record) -> std::uint32_t { return loaded<field_time>(record).pace != 0.0F ? 1U : 0U; }
    },
    field_type{
        .name = "field_ramp",
        .size = sizeof(field_ramp),
        .members = ramp_members.data(),
        .member_count = ramp_members.size(),
        .constant = [](const void* record, const packed_float4* inputs, packed_float4* value) -> std::uint32_t {
            const auto held = loaded<field_ramp>(record);
            *value = field_ramp_measured(held, inputs[0].x);
            return held.along != 0U ? 1U : 0U;
        }
    },
    field_type{
        .name = "field_combination",
        .size = sizeof(field_combination),
        .derived = 1U,
        .members = combination_members.data(),
        .member_count = combination_members.size(),
        .constant = [](const void* record, const packed_float4* inputs, packed_float4* value) -> std::uint32_t {
            const auto held = loaded<field_combination>(record);
            const auto first = routed(lanes_of(inputs[0]), held.first_lane);
            const auto second = held.second != 0U ? routed(lanes_of(inputs[1]), held.second_lane) : lanes_of(held.other);
            const auto mask = held.mask != 0U ? routed(lanes_of(inputs[2]), held.mask_lane) : std::array{1.0F, 1.0F, 1.0F, 1.0F};
            const auto lane = [&](std::size_t index) {
                return std::lerp(first[index], field_combination_joined(held.operation, first[index], second[index], held.softness), held.share * mask[index]);
            };
            *value = {lane(0U), lane(1U), lane(2U), lane(3U)};
            return 1U;
        }
    },
    field_type{
        .name = "field_picture",
        .size = sizeof(field_picture),
        .members = picture_members.data(),
        .member_count = picture_members.size(),
        .reach = [](const void* record, packed_float2 extent) -> float {
            const auto held = loaded<field_picture>(record);
            const bool level =
                held.picture.form != field_picture_form_volume && held.place.turn.x == 0.0F && held.place.turn.y == 0.0F && held.place.turn.z == 0.0F && held.sampling != field_sampling_fixed;
            const bool whole = held.extent.x <= 0.0F || held.extent.y <= 0.0F;
            const bool still = held.place.origin.x == 0.0F && held.place.origin.y == 0.0F;
            const float anywhere = farthest(extent);
            const float moved = still ? 0.0F : std::isfinite(anywhere) ? std::hypot(held.place.origin.x * extent.x, held.place.origin.y * extent.y) : anywhere;
            return level && whole ? std::min(moved, anywhere) : anywhere;
        }
    },
    field_type{
        .name = "field_touches",
        .size = sizeof(field_touches),
        .members = touches_members.data(),
        .member_count = touches_members.size(),
        .moving = [](const void* record) -> std::uint32_t { return loaded<field_touches>(record).touches.count != 0U ? 1U : 0U; }
    },
    field_type{.name = "field_pressing", .size = sizeof(field_pressing), .members = pressing_members.data(), .member_count = pressing_members.size()},
    field_type{
        .name = "field_shape",
        .size = sizeof(field_shape),
        .members = shape_members.data(),
        .member_count = shape_members.size(),
        .pictured = [](const void* record) -> std::uint32_t {
            const auto figures = loaded<field_shape>(record).figures;
            const auto reads = [](const field_figure& figure) static { return figure.shape.operation == metal_distance_field_code_picture; };
            return std::ranges::any_of(borrowed(figures.first, figures.count), reads) ? 1U : 0U;
        }
    },
    field_type{
        .name = "field_stroke",
        .size = sizeof(field_stroke),
        .members = stroke_members.data(),
        .member_count = stroke_members.size(),
        .made = [](const void* record, void* _Nullable bytes) -> field_made {
            const auto stroke = loaded<field_stroke>(record);
            const std::size_t length = field_tree_size(stroke.waypoints.first, stroke.waypoints.count);
            const auto written = [&] {
                field_tree_write(stroke.waypoints.first, stroke.waypoints.count, stroke.corner, static_cast<field_tree*>(bytes));
                return length;
            };
            return {
                .bytes = bytes != nullptr && length != 0UZ ? written() : length,
                .reason = length == 0UZ && stroke.waypoints.count != 0U ? std::uint32_t{field_refusal_capacity} : 0U,
                .entry = 0U,
                .part = 0U,
                .reserved = 0U
            };
        }
    },
    field_type{
        .name = "field_noise",
        .size = sizeof(field_noise),
        .members = noise_members.data(),
        .member_count = noise_members.size(),
        .moving = [](const void* record) -> std::uint32_t {
            const auto noise = loaded<field_noise>(record);
            return noise.evolution != 0.0F || noise.drift.x != 0.0F || noise.drift.y != 0.0F || noise.drift.z != 0.0F ? 1U : 0U;
        }
    },
    field_type{
        .name = "field_scatter",
        .size = sizeof(field_scatter),
        .members = scatter_members.data(),
        .member_count = scatter_members.size(),
        .moving = [](const void* record) -> std::uint32_t {
            const auto scatter = loaded<field_scatter>(record);
            const auto& elements = scatter.elements;
            const auto& rate = elements.attitude.rate;
            const bool tumbling = rate.x != 0.0F || rate.y != 0.0F || rate.z != 0.0F;
            const bool wandering = elements.wander != 0.0F && elements.wander_rate != 0.0F;
            return tumbling || wandering || elements.lifetime > 0.0F || scatter.drift.x != 0.0F || scatter.drift.y != 0.0F ? 1U : 0U;
        }
    },
    field_type{.name = "field_ornament", .size = sizeof(field_ornament), .members = ornament_members.data(), .member_count = ornament_members.size(), .made = field_ornament_made}
};

static_assert(kinds.size() + 1U == field_kind_added);

// --- [ANSWERS]

auto between(std::span<const field_knot> knots, field_blend blend, float at, std::size_t lane) -> float {
    const auto value = [&](std::size_t index) { return lanes_of(knots[index].value)[lane]; };
    const auto after = static_cast<std::size_t>(std::ranges::distance(knots.begin(), std::ranges::upper_bound(knots, at, {}, &field_knot::at)));
    const auto drawn = [&] {
        const std::size_t from = after - 1U;
        const float span = knots[after].at - knots[from].at;
        const float s = at - knots[from].at;
        const float steepness = (value(after) - value(from)) / span;
        const auto side = [](float rate) { return rate > 0.0F ? 1.0F : rate < 0.0F ? -1.0F : 0.0F; };
        const auto joined = [&](float reach, float rise) {
            const float other = rise / reach;
            const float parabola = (steepness * reach + other * span) / (reach + span);
            const float least = std::min({std::fabs(steepness), std::fabs(other), 0.5F * std::fabs(parabola)});
            return reach > 0.0F ? (side(steepness) + side(other)) * least : steepness;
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

auto answer(const Followed& following, const std::array<float, 4>& levels) -> std::array<float, 4> {
    const field_control& control = following.control;
    const auto level = routed(levels, control.lane);
    constexpr float middle = 0.5F;
    const auto lane = [&](std::size_t index) {
        const float at = control.response.measure == field_measure_value ? level[index] : middle;
        return following.knots.empty() ? level[index] : between(following.knots, control.response.blend, at, index);
    };
    return {lane(0U), lane(1U), lane(2U), lane(3U)};
}

auto store(std::span<std::byte> record, const field_control& control, const std::array<float, 4>& values) -> void {
    const auto counted = [](float value) { return std::max(std::rint(value), 0.0F); };
    const auto word = [&](float value) -> std::uint32_t {
        switch (control.scalar) {
        case parameter_scalar_float32:
            return std::bit_cast<std::uint32_t>(value);
        case parameter_scalar_uint32:
            return static_cast<std::uint32_t>(counted(value));
        case parameter_scalar_int32:
            return std::bit_cast<std::uint32_t>(static_cast<std::int32_t>(std::rint(value)));
        case parameter_scalar_uint16:
            return static_cast<std::uint16_t>(counted(value));
        case parameter_scalar_uint8:
            return static_cast<std::uint8_t>(counted(value));
        }
        __builtin_verbose_trap("fields", "a control holds a number no case names");
    };
    const std::size_t size = parameter_scalar_size(control.scalar);
    std::ranges::for_each(std::views::indices(std::size_t{control.lanes}), [&](std::size_t lane) {
        const auto bytes = std::bit_cast<std::array<std::byte, sizeof(std::uint32_t)>>(word(values[lane]));
        std::ranges::copy(std::span{bytes}.first(size), record.subspan(control.offset + lane * size).begin());
    });
}

// --- [PLANNING]

auto known(const field_graph& graph, std::uint32_t type) -> bool {
    return type - 1U < kinds.size() || (type >= field_kind_added && type - field_kind_added < borrowed(graph.added, graph.added_count).size());
}

auto type_of(const field_graph& graph [[clang::lifetimebound]], std::uint32_t type) -> const field_type& {
    return type < field_kind_added ? kinds[type - 1U] : borrowed(graph.added, graph.added_count)[type - field_kind_added];
}

auto members_of(const field_type& type [[clang::lifetimebound]], field_member_kind kind) {
    return borrowed(type.members, type.member_count) | std::views::filter([kind](const field_member& held) { return held.kind == kind; });
}

auto controls_of(const field_node& node [[clang::lifetimebound]]) -> std::span<const field_control> { return borrowed(node.controls, node.control_count); }

auto listed(const field_member& held) -> bool { return held.size != 0U && (held.kind == field_member_kind_rows || held.kind == field_member_kind_authored || held.kind == field_member_kind_made); }

auto folds(const Planned& plan, const field_control& control) -> bool { return plan.constant.has_value() && (control.response.knots.count < 2U || control.response.blend <= field_blend_step); }

auto refused(const field_graph& graph) -> std::optional<Refused> {
    const auto nodes = borrowed(graph.fields, graph.field_count);
    const auto ordered = [&](const field_node& node, const field_type& type, std::size_t index) {
        const auto record = bytes_at(node.record, type.size);
        const auto rows_there = [&](const field_control& control) {
            return std::ranges::any_of(borrowed(type.members, type.member_count),
                [&](const field_member& held) { return listed(held) && held.offset + 1U == control.rows && control.row < stored_at<List>(record, held.offset).count; });
        };
        return std::ranges::all_of(members_of(type, field_member_kind_field), [&](const field_member& held) { return stored_at<std::uint32_t>(record, held.offset) <= index; })
               && std::ranges::all_of(controls_of(node), [&](const field_control& control) { return control.field != 0U && control.field <= index && (control.rows == 0U || rows_there(control)); });
    };
    const auto fault = [&](std::size_t index) {
        const field_node& node = nodes[index];
        const auto cause = !known(graph, node.type) ? field_refusal_type : ordered(node, type_of(graph, node.type), index) ? field_refusal_none : field_refusal_order;
        return Refused{.cause = cause, .field = index + 1UZ};
    };
    auto faults = std::views::indices(nodes.size()) | std::views::transform(fault) | std::views::filter([](const Refused& found) { return found.cause != field_refusal_none; });
    const auto first = faults.begin();
    const auto missing = [&](std::uint32_t number) { return number == 0U || number > nodes.size(); };
    const bool outside =
        std::ranges::any_of(borrowed(graph.controls, graph.control_count), missing, &field_control::field) || std::ranges::any_of(borrowed(graph.results, graph.result_count), missing);
    return first != faults.end() ? std::optional{*first} : outside ? std::optional{Refused{.cause = field_refusal_order, .field = 0UZ}} : std::nullopt;
}

auto following(const field_graph& graph, const field_control& control) -> Followed {
    const auto measurements = borrowed(graph.measurements, graph.measurement_count);
    const auto stated = std::ranges::to<std::vector>(borrowed(control.response.knots.first, control.response.knots.count));
    const auto measured = std::ranges::find_if(measurements, [&](const field_measurement& held) { return held.field == control.field && held.measure == control.response.measure; });
    const auto resolved = [&] {
        Followed found{.control = control, .knots = stated};
        std::ranges::for_each(found.knots, [&](field_knot& knot) { knot.at = field_distribution_value(measured->distribution, knot.at); });
        found.control.response.measure = field_measure_value;
        return found;
    };
    return control.response.measure != field_measure_value && measured != measurements.end() ? resolved() : Followed{.control = control, .knots = stated};
}

auto fault_of(const Followed& found) -> std::optional<Refused> {
    const field_control& control = found.control;
    const field_made in_list{.bytes = 0UZ, .reason = 0U, .entry = control.rows, .part = control.row, .reserved = 0U};
    const field_made unmeasured{.bytes = 0UZ, .reason = std::to_underlying(control.response.measure), .entry = 0U, .part = 0U, .reserved = 0U};
    return control.rows != 0U                                ? std::optional{Refused{.cause = field_refusal_list, .field = control.field, .made = in_list}}
           : control.response.measure != field_measure_value ? std::optional{Refused{.cause = field_refusal_distribution, .field = control.field, .made = unmeasured}}
                                                             : std::nullopt;
}

auto field_of(const Followed& found) -> std::size_t { return found.control.field - 1UZ; }

auto earliest(auto faults) -> std::optional<Refused> {
    return std::ranges::fold_left(faults, std::optional<Refused>{}, [](const std::optional<Refused>& held, const std::optional<Refused>& next) { return held ? held : next; });
}

auto overflows(const Planned& plan) -> bool {
    const auto scatter = [&] { return loaded<field_scatter>(plan.record.data()).elements; };
    const auto wider = [](const metal_scatter_parameters& elements) static {
        return graphics::shading::least_spacing(elements, [](const graphics::shading::Element_seen& element) static { return graphics::shading::Element_reach{.radius = element.size, .swept = 0.0F}; })
               > double{elements.spacing};
    };
    const bool stated = std::ranges::none_of(plan.own, [](const Followed& found) static { return found.control.offset == offsetof(field_scatter, elements.spacing); });
    return plan.type == field_kind_scatter && stated && wider(scatter());
}

auto planned(const field_graph& graph, const std::vector<Planned>& before, std::size_t index) -> Planned {
    const field_node& node = borrowed(graph.fields, graph.field_count)[index];
    const field_type& type = type_of(graph, node.type);
    Planned plan{
        .record = std::ranges::to<std::vector>(bytes_at(node.record, type.size)),
        .lists = {},
        .inputs = {},
        .own = {},
        .reads = {},
        .fault = std::nullopt,
        .source = index,
        .constant = std::nullopt,
        .type = node.type,
        .pieces = false
    };
    const auto lists = borrowed(type.members, type.member_count) | std::views::filter(listed) | std::ranges::to<std::vector>();
    std::ranges::for_each(lists, [&](const field_member& held) {
        const auto list = stored_at<List>(plan.record, held.offset);
        plan.lists.push_back(std::ranges::to<std::vector>(bytes_at(list.first, std::size_t{list.count} * held.size)));
        store(plan.record, held.offset, List{.first = plan.lists.back().data(), .count = list.count, .offset = list.offset});
    });
    const auto held_by = [&](const field_control& control) -> std::span<std::byte> {
        const auto found = std::ranges::find(lists, control.rows, [](const field_member& held) { return held.offset + 1U; });
        const auto row = [&] { return std::span{plan.lists[static_cast<std::size_t>(std::ranges::distance(lists.begin(), found))]}.subspan(std::size_t{control.row} * found->size, found->size); };
        return control.rows == 0U ? std::span{plan.record} : row();
    };
    const auto number = [&](const field_member& held) { return stored_at<std::uint32_t>(plan.record, held.offset); };
    const bool in_piece =
        std::ranges::any_of(members_of(type, field_member_kind_basis), [&](const field_member& held) { return number(held) == field_basis_stock || number(held) == field_basis_piece; });
    const auto reach_of = [&](const field_control& control) {
        const auto lays = [&](const field_member& held) { return control.rows == 0U && control.offset - held.offset < held.size; };
        const bool laid = control.reach == field_reach_piece || std::ranges::any_of(members_of(type, field_member_kind_laid), lays);
        const auto once = in_piece || before[control.field - 1UZ].pieces ? field_reach_piece : field_reach_surface;
        return control.reach == field_reach_surface ? field_reach_surface : laid ? once : field_reach_texel;
    };
    std::ranges::for_each(controls_of(node), [&](const field_control& control) {
        const Planned& source = before[control.field - 1UZ];
        Followed found = following(graph, control);
        found.control.reach = reach_of(control);
        plan.reads.push_back(control.field - 1UZ);
        folds(source, control) ? store(held_by(control), control, answer(found, *source.constant)) : plan.own.push_back(found);
    });
    plan.inputs = members_of(type, field_member_kind_field) | std::views::filter([&](const field_member& held) { return number(held) != 0U; }) | std::views::transform([&](const field_member& held) {
        return Input{.field = number(held) - 1UZ, .offset = held.offset};
    }) | std::ranges::to<std::vector>();
    plan.reads.append_range(plan.inputs | std::views::transform(&Input::field));
    const auto varying = plan.reads | std::views::filter([&](std::size_t field) { return !before[field].constant.has_value(); }) | std::views::transform([&](std::size_t field) {
        return before[field].source;
    }) | std::ranges::to<std::vector>();
    const packed_float4 now{graph.time, 0.0F, graph.shutter, 0.0F};
    const auto given = members_of(type, field_member_kind_field)
                       | std::views::transform([&](const field_member& held) { return number(held) != 0U && before[number(held) - 1UZ].constant ? packed(*before[number(held) - 1UZ].constant) : now; })
                       | std::ranges::to<std::vector>();
    packed_float4 value{};
    const bool even = varying.empty() && plan.own.empty() && type.constant != nullptr && type.constant(plan.record.data(), given.data(), &value) != 0U;
    const bool surfaced = std::ranges::contains(borrowed(type.members, type.member_count), field_member_kind_surface, &field_member::kind);
    plan.constant = even ? std::optional{lanes_of(value)} : std::nullopt;
    plan.fault =
        earliest(plan.own | std::views::transform(fault_of)).or_else([&] { return overflows(plan) ? std::optional{Refused{.cause = field_refusal_visits, .field = index + 1UZ}} : std::nullopt; });
    plan.source = type.derived != 0U && !varying.empty() && std::ranges::all_of(varying, std::bind_front(std::equal_to{}, varying.front())) ? varying.front() : index;
    plan.pieces = !even && (in_piece || surfaced || std::ranges::any_of(plan.reads, [&](std::size_t field) { return before[field].pieces; }));
    return plan;
}

// --- [READINGS]

constexpr std::array reaches{field_reach_texel, field_reach_piece, field_reach_surface};

struct Readings {
    std::span<const Planned> plans;

    auto count() const -> std::size_t { return reaches.size() * plans.size(); }

    auto of(std::size_t field, field_reach reach) const -> std::size_t {
        return plans[field].constant ? field : field + plans.size() * static_cast<std::size_t>(std::ranges::distance(reaches.begin(), std::ranges::find(reaches, reach)));
    }

    auto field(std::size_t reading) const -> std::size_t { return reading % plans.size(); }

    auto reach(std::size_t reading) const -> field_reach { return reaches[reading / plans.size()]; }

    auto followed(std::size_t reading, const Followed& found) const -> std::size_t { return of(field_of(found), std::max(reach(reading), found.control.reach)); }

    auto read_by(std::size_t reading) const -> std::vector<std::size_t> {
        const Planned& plan = plans[field(reading)];
        const auto read = plan.inputs | std::views::transform([&](const Input& input) { return of(input.field, reach(reading)); }) | std::ranges::to<std::vector>();
        return plan.constant ? std::vector<std::size_t>{} : joined(read, plan.own | std::views::transform([&](const Followed& found) { return followed(reading, found); }));
    }

    auto places() const -> std::vector<std::size_t> {
        std::vector<std::size_t> held(count());
        const auto wanted = [&](std::size_t reading) {
            auto read = read_by(reading) | std::views::transform([&](std::size_t each) { return held[each]; }) | std::ranges::to<std::vector>();
            std::ranges::sort(read, std::ranges::greater{});
            return std::ranges::fold_left(std::views::indices(read.size()), read.size(), [&](std::size_t most, std::size_t index) { return std::max(most, index + read[index]); });
        };
        std::ranges::for_each(
            std::views::indices(plans.size()), [&](std::size_t each) { std::ranges::for_each(reaches, [&](field_reach reach) { held[of(each, reach)] = wanted(of(each, reach)); }); });
        return held;
    }
};

auto reached(std::size_t count, const std::vector<std::size_t>& roots, auto next) -> std::vector<std::size_t> {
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

// --- [PLACES]

struct Places {
    std::vector<std::size_t> last;
    std::vector<std::uint8_t> of;
    std::array<std::size_t, field_places> until{};
    std::optional<Refused> refused;

    Places(const Readings& readings, const std::vector<std::size_t>& order)
        : last(readings.count()), of(readings.count(), std::uint8_t{field_places}) {
        std::ranges::for_each(std::views::indices(order.size()), [&](std::size_t step) { std::ranges::for_each(readings.read_by(order[step]), [&](std::size_t read) { last[read] = step; }); });
        std::ranges::for_each(std::views::indices(order.size()), [&](std::size_t step) { take(step, order[step], readings.field(order[step])); });
    }

private:
    auto take(std::size_t step, std::size_t reading, std::size_t field) -> void {
        const bool kept = last[reading] > step;
        const auto open = std::ranges::find_if(until, [step](std::size_t end) { return end <= step; });
        const auto place = kept ? static_cast<std::size_t>(std::ranges::distance(until.begin(), open)) : until.size();
        of[reading] = static_cast<std::uint8_t>(place);
        std::ranges::fill(std::span{until}.subspan(place) | std::views::take(1), last[reading]);
        refused = refused.or_else([&] { return kept && place == until.size() ? std::optional{Refused{.cause = field_refusal_places, .field = field + 1UZ}} : std::nullopt; });
    }
};

// --- [CHAINS]

struct Chain {
    std::vector<std::byte> bytes;
    std::vector<field_picture_slot> pictures;
    std::optional<Refused> refused;
    float reach{};
    bool content{};

    auto number(const field_picture_slot& slot) -> std::uint32_t {
        const auto path = [](const field_picture_slot& held) { return held.path != nullptr ? std::string_view{static_cast<const char* _Nonnull>(held.path)} : std::string_view{}; };
        const auto same = [&](const field_picture_slot& held) { return slot.texture == held.texture && slot.content == held.content && slot.form == held.form && path(slot) == path(held); };
        const auto found = static_cast<std::size_t>(std::ranges::distance(pictures.begin(), std::ranges::find_if(pictures, same)));
        const auto counted = static_cast<std::uint32_t>(found + 1UZ);
        pictures.resize(std::max(pictures.size(), found + 1UZ), {.texture = slot.texture, .path = slot.path, .content = slot.content, .form = slot.form, .slot = counted});
        return counted;
    }
};

struct Lowering {
    std::reference_wrapper<const field_graph> graph;
    Readings readings;
    std::span<const Followed> roots;
    std::span<const std::uint8_t> places;

    auto reach(const Planned& plan, const field_type& type) const -> float {
        const packed_float2 extent = graph.get().extent;
        const auto far = [&](const std::vector<std::byte>& record) { return type.reach != nullptr ? type.reach(record.data(), extent) : 0.0F; };
        const auto moved = [&](const Followed& found) {
            const auto at_knot = [&](const field_knot& knot) {
                auto record = plan.record;
                store(record, found.control, lanes_of(knot.value));
                return far(record);
            };
            return std::ranges::fold_left(found.knots | std::views::transform(at_knot), 0.0F, std::ranges::max);
        };
        const bool alone = plan.own.size() == 1UZ && !plan.own.front().knots.empty();
        return plan.own.empty() || type.reach == nullptr ? far(plan.record) : alone ? moved(plan.own.front()) : farthest(extent);
    }

    auto add(Chain chain, std::size_t reading) const -> Chain {
        const std::size_t field = readings.field(reading);
        const field_reach once = readings.reach(reading);
        const bool asked = once == field_reach_texel;
        const Planned& plan = readings.plans[field];
        const std::uint32_t kind = plan.constant ? std::uint32_t{field_kind_value} : plan.type;
        const field_type& type = type_of(graph.get(), kind);
        const auto evened = [&] {
            std::vector<std::byte> made;
            append(made, field_value{.value = packed(*plan.constant), .least = 0.0F, .most = 0.0F, .unit = parameter_unit_one});
            return made;
        };
        std::vector<std::byte> record = plan.constant ? evened() : plan.record;
        const std::span own = plan.constant ? std::span<const Followed>{} : std::span{plan.own};
        const auto followers = roots | std::views::filter([&](const Followed& found) { return asked && found.control.field == field + 1UZ; }) | std::ranges::to<std::vector>();
        const auto results = borrowed(graph.get().results, graph.get().result_count);
        const auto result = asked ? std::ranges::find(results, field + 1UZ) : results.end();
        const auto source = [&](const Input& input) -> const Planned& { return readings.plans[input.field]; };
        const auto varies = [&](const Input& input) { return !source(input).constant.has_value(); };
        const bool linked = plan.inputs.size() > 1UZ && varies(plan.inputs[0]) && varies(plan.inputs[1]) && source(plan.inputs[0]).source == source(plan.inputs[1]).source;
        std::vector<std::byte> bytes = std::move(chain.bytes);
        const std::size_t start = bytes.size();
        const std::size_t rows = start + sizeof(field_step);
        const std::size_t held = rows + (own.size() + followers.size()) * sizeof(field_follower);
        std::ranges::for_each(members_of(type, field_member_kind_field), [&](const field_member& at) {
            const auto number = stored_at<std::uint32_t>(record, at.offset);
            store(record, at.offset, number != 0U ? std::uint32_t{places[readings.of(number - 1UZ, once)]} + 1U : 0U);
        });
        std::ranges::for_each(members_of(type, field_member_kind_picture), [&](const field_member& at) {
            const auto slot = stored_at<field_picture_slot>(record, at.offset);
            const bool supplied = slot.texture != nullptr || slot.path != nullptr;
            const bool always = type.pictured == nullptr;
            const bool under = always && !supplied;
            const bool read = always || type.pictured(record.data()) != 0U;
            const bool absent = !always && read && (!supplied || slot.form == field_picture_form_volume);
            chain.content = chain.content || under;
            chain.reach = std::max(chain.reach, !under ? 0.0F : asked ? reach(plan, type) : farthest(graph.get().extent));
            chain.refused = chain.refused.or_else([&] { return absent ? std::optional{Refused{.cause = field_refusal_picture, .field = field + 1UZ}} : std::nullopt; });
            store(record,
                at.offset,
                field_picture_slot{
                    .texture = nullptr,
                    .path = nullptr,
                    .content = slot.content,
                    .form = slot.form,
                    .slot = read && supplied ? chain.number(slot)
                            : under          ? slot.slot
                                             : 0U
                });
        });
        bytes.resize(held);
        bytes.append_range(record);
        align(bytes);
        const auto answered = joined(std::ranges::to<std::vector>(own), followers);
        std::ranges::for_each(std::views::indices(answered.size()), [&](std::size_t index) {
            const Followed& found = answered[index];
            const field_control& control = found.control;
            const std::size_t row = rows + index * sizeof(field_follower);
            store(bytes,
                row,
                field_follower{
                    .knots = static_cast<std::uint32_t>(found.knots.size()),
                    .first = static_cast<std::uint32_t>(bytes.size() - row),
                    .offset = control.offset,
                    .place = static_cast<std::uint16_t>(index < own.size() ? places[readings.followed(reading, found)] + 1U : 0U),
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
        const auto listed_at = [&](const field_member& at, std::uint32_t count) {
            store(bytes, held + at.offset, List{.first = nullptr, .count = count, .offset = static_cast<std::uint32_t>(bytes.size() - start)});
        };
        std::ranges::for_each(members_of(type, field_member_kind_rows), [&](const field_member& at) {
            const auto list = stored_at<List>(record, at.offset);
            listed_at(at, list.count);
            bytes.append_range(bytes_at(list.first, std::size_t{list.count} * at.size));
            align(bytes);
        });
        std::ranges::for_each(members_of(type, field_member_kind_authored), [&](const field_member& at) { store(bytes, held + at.offset, List{}); });
        std::ranges::for_each(members_of(type, field_member_kind_made), [&](const field_member& at) {
            const auto required = type.made(plan.record.data(), nullptr);
            const std::size_t first = bytes.size();
            const bool there = required.reason == 0U && required.bytes != 0UZ;
            listed_at(at, stored_at<List>(record, at.offset).count);
            bytes.resize(first + (there ? required.bytes : 0UZ));
            const auto made = there ? type.made(plan.record.data(), std::span{bytes}.subspan(first).data()) : required;
            align(bytes);
            chain.refused = chain.refused.or_else([&] { return made.reason != 0U ? std::optional{Refused{.cause = field_refusal_record, .field = field + 1UZ, .made = made}} : std::nullopt; });
        });
        store(bytes,
            start,
            field_step{
                .stride = static_cast<std::uint32_t>(bytes.size() - start),
                .type = static_cast<std::uint8_t>(kind),
                .reach = static_cast<std::uint8_t>(once),
                .place = places[reading],
                .linked = linked ? std::uint8_t{1U} : std::uint8_t{0U},
                .own = static_cast<std::uint16_t>(own.size()),
                .followers = static_cast<std::uint16_t>(followers.size()),
                .result = result != results.end() ? static_cast<std::uint32_t>(std::ranges::distance(results.begin(), result)) + 1U : 0U
            });
        chain.bytes = std::move(bytes);
        return chain;
    }

    auto form_of(const std::vector<std::size_t>& order) const -> field_chain_form {
        const auto straight = [](const Followed& found) {
            const auto blend = found.control.response.blend;
            const bool run = found.knots.size() < 2UZ || (found.knots.size() == 2UZ && found.knots.front().at < found.knots.back().at);
            return run && (blend == field_blend_smooth || blend == field_blend_linear);
        };
        const auto masked = [&] {
            const Planned& plan = readings.plans[readings.field(order.front())];
            const auto alone = [&] {
                const auto picture = loaded<field_picture>(plan.record.data());
                return picture.picture.form == field_picture_form_single && picture.sampling == field_sampling_linear;
            };
            return !plan.constant && plan.type == field_kind_picture && plan.own.empty() && graph.get().result_count == 0UZ && alone() && std::ranges::all_of(roots, straight);
        };
        return order.empty() ? field_chain_form_none : order.size() == 1UZ && masked() ? field_chain_form_mask : field_chain_form_any;
    }

    auto chained(const std::vector<std::size_t>& order) const -> Chain {
        Chain opened{};
        append(opened.bytes, field_chain_header{});
        auto chain = std::ranges::fold_left(order, std::move(opened), [this](Chain held, std::size_t reading) { return add(std::move(held), reading); });
        store(chain.bytes,
            0UZ,
            field_chain_header{
                .bytes = static_cast<std::uint32_t>(chain.bytes.size()),
                .steps = static_cast<std::uint32_t>(order.size()),
                .pictures = static_cast<std::uint32_t>(chain.pictures.size()),
                .form = form_of(order)
            });
        return chain;
    }
};

// --- [DISTRIBUTIONS]

auto number_of(std::uint32_t order) -> float {
    constexpr std::uint32_t sign = 1U << 31U;
    return std::bit_cast<float>((order & sign) != 0U ? order & ~sign : ~order);
}

// --- [LOWERING]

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

auto store_answers(const field_storage& storage, const std::vector<Followed>& even, const std::vector<Planned>& plans) -> void {
    const auto lists = borrowed(storage.lists, storage.list_count);
    const auto room = [&](const Followed& found) -> std::span<std::byte> {
        const field_control& control = found.control;
        const auto list = std::ranges::find(lists, control.rows, &field_list::place);
        const auto row = [&] {
            const std::size_t first = std::size_t{control.row} * list->size;
            return room_at(list->rows, first + list->size).subspan(first);
        };
        const auto inside = [&] { return list != lists.end() && control.row < list->count ? row() : std::span<std::byte>{}; };
        return control.rows == 0U ? room_at(storage.record, control.offset + std::size_t{control.lanes} * parameter_scalar_size(control.scalar)) : inside();
    };
    std::ranges::for_each(even | std::views::filter([&](const Followed& found) { return !room(found).empty(); }),
        [&](const Followed& found) { store(room(found), found.control, answer(found, *plans[found.control.field - 1UZ].constant)); });
}

auto lowered(const field_graph& graph, const field_storage* _Nullable stated) -> field_lowered {
    const field_storage storage = stated != nullptr ? *stated : field_storage{};
    const auto results = borrowed(graph.results, graph.result_count) | std::views::transform([](std::uint32_t number) { return number - 1UZ; });
    std::vector<Planned> plans;
    std::ranges::for_each(std::views::indices(graph.field_count), [&](std::size_t index) { plans.push_back(planned(graph, plans, index)); });
    const auto controls = borrowed(graph.controls, graph.control_count) | std::views::transform(std::bind_front(following, std::cref(graph))) | std::ranges::to<std::vector>();
    const auto even = [&](const Followed& found) { return folds(plans[found.control.field - 1UZ], found.control); };
    const auto constant = controls | std::views::filter(even) | std::ranges::to<std::vector>();
    const auto varying = controls | std::views::filter(std::not_fn(even)) | std::ranges::to<std::vector>();
    const auto roots = [&](const std::vector<Followed>& from) { return joined(from | std::views::transform(field_of) | std::ranges::to<std::vector>(), results); };
    const Readings readings{plans};
    const auto arranged = [&](auto next) {
        auto steps = reached(readings.count(), roots(varying), next);
        Places held{readings, steps};
        return std::pair{std::move(steps), std::move(held)};
    };
    const auto deepest = [&, needed = readings.places()](std::size_t reading) {
        auto read = readings.read_by(reading);
        std::ranges::stable_sort(read, std::ranges::greater{}, [&](std::size_t each) { return needed[each]; });
        return read;
    };
    const auto first = arranged(deepest);
    const auto [order, places] = first.second.refused ? arranged(std::bind_front(&Readings::read_by, readings)) : first;
    const auto every = reached(plans.size(), roots(controls), [&](std::size_t field) { return plans[field].reads; });
    const bool moving = std::ranges::any_of(every, [&](std::size_t field) {
        const field_type& type = type_of(graph, plans[field].type);
        return type.moving != nullptr && type.moving(plans[field].record.data()) != 0U;
    });
    const auto written = [&](const Chain& chain) -> field_lowered {
        const std::size_t length = order.empty() ? 0UZ : chain.bytes.size();
        const auto room = room_at(storage.bytes, storage.capacity);
        const auto slots = borrowed(storage.pictures, storage.picture_capacity);
        const bool fits = (room.empty() || length <= room.size()) && (slots.empty() || chain.pictures.size() <= slots.size());
        store_answers(storage, constant, plans);
        std::ranges::copy(std::span{chain.bytes}.first(fits && !room.empty() ? length : 0UZ), room.begin());
        std::ranges::copy(std::span{chain.pictures}.first(fits && !slots.empty() ? chain.pictures.size() : 0UZ), slots.begin());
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
    const auto broken = earliest(order | std::views::transform([&](std::size_t reading) { return plans[readings.field(reading)].fault; }));
    const auto fault = broken ? broken : earliest(varying | std::views::transform(fault_of));
    const auto crowded = order.size() > field_steps_limit ? std::optional{Refused{.cause = field_refusal_steps, .field = readings.field(order.back()) + 1UZ}} : places.refused;
    const auto stopped = fault ? fault : crowded;
    const auto chained = [&] { return stated != nullptr ? Lowering{.graph = graph, .readings = readings, .roots = varying, .places = places.of}.chained(order) : Chain{}; };
    const auto laid = [&](const Chain& chain) { return chain.refused ? refusal(*chain.refused) : written(chain); };
    return stopped ? refusal(*stopped) : laid(chained());
}

template <typename Refuse, typename Work>
auto contained(Refuse refuse, Work work) noexcept -> std::invoke_result_t<Work> try {
    return std::invoke(work);
} catch (...) {
    return std::invoke(refuse);
}

}

// --- [EXPORTED]

auto field_kind_type(const field_kind kind) noexcept -> const field_type* { return &kinds[std::to_underlying(kind) - 1U]; }

auto field_graph_lower(const field_graph* const graph, const field_storage* _Nullable const storage) noexcept -> field_lowered {
    return contained([] { return refusal({.cause = field_refusal_memory, .field = 0UZ}); },
        [&] {
            const auto fault = refused(*graph);
            return fault ? refusal(*fault) : lowered(*graph, storage);
        });
}

auto field_distribution_range(const field_distribution* const distribution) noexcept -> packed_float2 {
    return distribution->count != 0U ? packed_float2{number_of(~distribution->below), number_of(distribution->above)} : packed_float2{0.0F, 0.0F};
}

auto field_distribution_value(const field_distribution* const distribution, const float share) noexcept -> float {
    const auto range = field_distribution_range(distribution);
    std::array<std::uint64_t, field_distribution_bins> through{};
    std::inclusive_scan(std::begin(distribution->bins), std::end(distribution->bins), through.begin(), std::plus{}, std::uint64_t{});
    const double wanted = std::clamp(static_cast<double>(share), 0.0, 1.0) * static_cast<double>(through.back());
    const auto bin = static_cast<std::size_t>(std::ranges::distance(through.begin(), std::ranges::lower_bound(through, wanted, {}, [](std::uint64_t held) { return static_cast<double>(held); })));
    const std::size_t inside = std::min(bin, through.size() - 1UZ);
    const double before = inside > 0UZ ? static_cast<double>(through[inside - 1UZ]) : 0.0;
    const double held = static_cast<double>(through[inside]) - before;
    const double place = (static_cast<double>(inside) + (held > 0.0 ? (wanted - before) / held : 0.0)) / static_cast<double>(through.size());
    return static_cast<float>(std::lerp(static_cast<double>(range.x), static_cast<double>(range.y), place));
}

#pragma clang assume_nonnull end
