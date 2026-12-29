#include "following.hxx"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "catalog.hxx"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "design.h"
#include "forming.h"
#include "graphics/materials/cement/formwork.h"
#include "graphics/materials/fields/place.h"
#include "graphics/materials/fields/reading.h"
#include "graphics/materials/fields/surface_readings.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/tooling/lanes.h"
#include "graphics/materials/weathering/growth.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/fields/preparation.h"
#include "library.h"
#include "records.hxx"
#include "slots.h"
#include "texel.h"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::fold;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;

namespace graphics::materials {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

template <typename Record>
constexpr std::array<field_member, 0U> surface_field_members{};

template <typename Record>
    requires requires { &Record::surface; }
constexpr std::array surface_field_members<Record>{field_member{.kind = field_member_kind_surface, .offset = __builtin_offsetof(Record, surface), .size = 0U}};

template <>
constexpr std::array surface_field_members<material_setting>{
    field_member{.kind = field_member_kind_authored, .offset = __builtin_offsetof(material_setting, places), .size = sizeof(material_place)},
    field_member{.kind = field_member_kind_made, .offset = __builtin_offsetof(material_setting, standings), .size = sizeof(material_standing)},
    field_member{.kind = field_member_kind_surface, .offset = __builtin_offsetof(material_setting, surface), .size = 0U}
};

template <>
constexpr std::array surface_field_members<material_vine_reading>{
    field_member{.kind = field_member_kind_made, .offset = __builtin_offsetof(material_vine_reading, paths.path.waypoints), .size = sizeof(field_waypoint)}
};

constexpr decltype(field_type::made) vine_tree = [](const void* record, void* _Nullable bytes) static { return field_kind_type(field_kind_stroke)->made(record, bytes); };

#define SURFACE_FIELD_TYPE(type) \
    field_type{ \
        .name = #type, \
        .size = static_cast<std::uint32_t>(sizeof(type)), \
        .derived = 0U, \
        .members = surface_field_members<type>.data(), \
        .member_count = surface_field_members<type>.size(), \
        .constant = std::is_same_v<type, material_setting> ? material_setting_constant : nullptr, \
        .moving = nullptr, \
        .reach = nullptr, \
        .made = std::is_same_v<type, material_setting>        ? material_setting_made \
                : std::is_same_v<type, material_vine_reading> ? vine_tree \
                                                              : nullptr \
    },
constexpr std::array surface_field_types{SURFACE_FIELDS(SURFACE_FIELD_TYPE)};
#undef SURFACE_FIELD_TYPE

// --- [TYPES] ---------------------------------------------------------------------------

#define SURFACE_FIELD_KIND(type) type##_index,
enum class Surface_field : std::uint8_t { SURFACE_FIELDS(SURFACE_FIELD_KIND) };
#undef SURFACE_FIELD_KIND

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto count_at(const Record_bytes& record, const Address& at) -> std::size_t { return got<std::uint32_t>(record.at({.list = at.list, .offset = at.offset + sizeof(void*)})); }

auto shared_types() {
    return std::views::iota(field_kind_none + 1U, std::uint32_t{field_kind_added})
           | std::views::transform([](std::uint32_t kind) static -> const field_type& { return *field_kind_type(static_cast<field_kind>(kind)); });
}

auto making(std::string_view name) -> std::optional<const field_type&> {
    const auto kinds = shared_types();
    const auto found = std::ranges::find_if(kinds, [&](const field_type& type) { return type.made != nullptr && type.name == name; });
    return found != kinds.end() ? std::optional<const field_type&>{*found} : std::nullopt;
}

auto grown(Record_bytes record, const field_type& type, const field_member& member, const Part& part) -> std::expected<Record_bytes, Failure> {
    const auto* const stated = record.at(part.at).data();
    const auto rows = type.made(stated, nullptr);
    const auto add = [&] {
        const Address list{.list = part.at.list, .offset = part.at.offset + member.offset};
        std::vector<std::byte> tree(rows.bytes);
        type.made(stated, tree.data());
        const auto authored = record.list_at(list);
        const auto target = authored != 0U ? authored : record.lists.size() + 1U;
        record.links.insert(record.links.end(), authored == 0U ? 1U : 0U, List_link{.block = list.list, .offset = list.offset, .target = target});
        record.lists.resize(std::max(record.lists.size(), target));
        record.lists[target - 1U] = std::move(tree);
        put(record.at(list).subspan(sizeof(void*)), rows.count);
        record.linked();
        return std::move(record);
    };
    return rows.reason != 0U ? failure(Cause::invalid, std::format("{} cannot be laid out for a shader. Entry {} is refused for reason {}", part.place, rows.entry, rows.reason))
                             : std::expected<Record_bytes, Failure>{add()};
}

// --- [RECORDS]

auto type_of(std::uint32_t type) -> const field_type& { return type < field_kind_added ? *field_kind_type(static_cast<field_kind>(type)) : surface_field_types[type - field_kind_added]; }

auto controls_of(const auto& node) -> std::span<const field_control> { return borrowed(node.controls, node.control_count); }

// --- [LOWERING]

auto accepted(const field_lowered& answer) -> std::expected<field_lowered, field_lowered> {
    return answer.refusal == field_refusal_none ? std::expected<field_lowered, field_lowered>{answer} : std::unexpected{answer};
}

// --- [READING]

auto varies_inside_a_piece(Surface_field kind, std::span<const std::byte> record) -> bool {
    const auto property = [&] { return got<material_reading>(record).property; };
    const auto whole = [&] {
        constexpr std::array given{material_property_heat, material_property_age, material_property_projection};
        return material_property_is_identity(property()) || std::ranges::contains(given, property());
    };
    switch (kind) {
    case Surface_field::material_reading_index:
        return !whole();
    case Surface_field::material_facing_index:
    case Surface_field::material_edge_index:
        return true;
    case Surface_field::material_setting_index:
        return got<material_setting>(record).quantity == material_setting_quantity_light;
    case Surface_field::material_identity_index:
    case Surface_field::material_shelter_index:
    case Surface_field::material_curvature_index:
    case Surface_field::material_piece_side_index:
    case Surface_field::material_patches_index:
    case Surface_field::material_vine_reading_index:
    case Surface_field::material_wheel_paths_index:
    case Surface_field::material_lift_joints_index:
        return false;
    }
    __builtin_verbose_trap("fields", "a field that reads a surface is of a kind no case names");
}

auto holds_on_a_bare_surface(Surface_field kind) -> bool {
    return kind == Surface_field::material_setting_index || kind == Surface_field::material_lift_joints_index || kind == Surface_field::material_wheel_paths_index;
}

auto united(const std::vector<std::uint32_t>& held, const std::vector<std::uint32_t>& more) -> std::vector<std::uint32_t> {
    std::vector<std::uint32_t> both{};
    std::ranges::set_union(held, more, std::back_inserter(both));
    return both;
}

auto merged(const Surface_reads& one, const Surface_reads& other) -> Surface_reads {
    return {
        .reader = one.reader != 0U ? one.reader : other.reader,
        .formed = one.formed != 0U ? one.formed : other.formed,
        .uneven = one.uneven != 0U ? one.uneven : other.uneven,
        .following = one.following || other.following,
        .named = united(one.named, other.named),
        .measured = united(one.measured, other.measured),
        .once = united(one.once, other.once),
    };
}

auto reads_of(std::span<const Surface_reads> earlier, const field_node& node) -> Surface_reads {
    const auto& type = type_of(node.type);
    const auto record = borrowed(static_cast<const std::byte*>(node.record), type.size);
    const auto number = static_cast<std::uint32_t>(earlier.size()) + 1U;
    const auto kind = node.type >= field_kind_added ? std::optional{static_cast<Surface_field>(node.type - field_kind_added)} : std::nullopt;
    const bool measures = kind == Surface_field::material_shelter_index || kind == Surface_field::material_curvature_index;
    const auto member = [&](const Surface_reads& held, const field_member& read) -> Surface_reads {
        const auto stated = got<std::uint32_t>(record.subspan(read.offset));
        const bool in_piece = stated == field_basis_stock || stated == field_basis_piece;
        switch (read.kind) {
        case field_member_kind_field:
            return stated != 0U ? merged(held, earlier[stated - 1U]) : held;
        case field_member_kind_basis:
            return merged(held, {.reader = in_piece ? number : 0U, .formed = in_piece ? number : 0U, .following = in_piece});
        case field_member_kind_surface:
            return merged(held,
                {.reader = number,
                    .formed = stated == 0U && kind && holds_on_a_bare_surface(*kind) ? 0U : number,
                    .following = stated == 0U,
                    .named = std::vector<std::uint32_t>(stated != 0U ? 1U : 0U, stated)});
        case field_member_kind_picture:
        case field_member_kind_rows:
        case field_member_kind_authored:
        case field_member_kind_made:
        case field_member_kind_laid:
            return held;
        }
        __builtin_verbose_trap("fields", "a member of a field is of a kind no case names");
    };
    const Surface_reads itself{.uneven = kind && varies_inside_a_piece(*kind, record) ? number : 0U, .measured = std::vector<std::uint32_t>(measures ? 1U : 0U, number)};
    const auto own = std::ranges::fold_left(borrowed(type.members, type.member_count), itself, member);
    const auto followed = [&](const Surface_reads& held, const field_control& control) {
        const auto lays = [&](const field_member& laid) { return laid.kind == field_member_kind_laid && control.rows == 0U && control.offset - laid.offset < laid.size; };
        const bool once = control.reach != field_reach_texel || std::ranges::any_of(borrowed(type.members, type.member_count), lays);
        const auto& source = earlier[control.field - 1U];
        auto read = source;
        read.following = read.following || (once && read.reader != 0U);
        read.once = once ? source.measured : source.once;
        return merged(held, read);
    };
    return std::ranges::fold_left(controls_of(node), own, followed);
}

auto reads_of(std::span<const field_node> fields) -> std::vector<Surface_reads> {
    std::vector<Surface_reads> reads{};
    reads.reserve(fields.size());
    std::ranges::for_each(fields, [&](const field_node& node) { reads.push_back(node.type != field_kind_none ? reads_of(reads, node) : Surface_reads{}); });
    return reads;
}

auto described(std::span<const Node> nodes) -> std::vector<material_node> {
    return nodes | std::views::transform([](const Node& node) static {
        return material_node{.stage = node.stage.c_str(), .record = node.made.record.data(), .controls = node.made.controls.data(), .control_count = node.made.controls.size()};
    }) | std::ranges::to<std::vector>();
}

auto shares_of(std::span<const field_node> fields, std::span<const material_node> stages) -> std::vector<Field_share> {
    std::vector<Field_share> shares{};
    const auto gather = [&](std::span<const field_control> held) {
        shares.append_range(held | std::views::filter([](const field_control& control) static {
            return control.response.measure != field_measure_value;
        }) | std::views::transform([](const field_control& control) static { return Field_share{.field = control.field, .measure = control.response.measure}; }));
    };
    std::ranges::for_each(fields, [&](const field_node& node) { gather(controls_of(node)); });
    std::ranges::for_each(stages, [&](const material_node& node) { gather(controls_of(node)); });
    std::ranges::sort(shares);
    shares.erase(std::ranges::unique(shares).begin(), shares.end());
    return shares;
}

auto unmeasured(std::span<const Field_share> shares) -> std::vector<field_measurement> {
    static constexpr field_distribution nothing{};
    return shares
           | std::views::transform([](const Field_share& share) static { return field_measurement{.field = share.field, .measure = share.measure, .distribution = &nothing}; })
           | std::ranges::to<std::vector>();
}

auto reason_of(const field_lowered& answer) -> std::string {
    switch (answer.refusal) {
    case field_refusal_none:
        return "is accepted";
    case field_refusal_type:
        return "is of a type no shader evaluates";
    case field_refusal_order:
        return "reads a field or a row that does not stand before it";
    case field_refusal_steps:
        return std::format("needs more than the {} steps one chain holds. Give a field before it as a picture", std::to_underlying(field_steps_limit));
    case field_refusal_places:
        return std::format("needs more than {} earlier results at once. Give one of them as a picture", std::to_underlying(field_places));
    case field_refusal_record:
        return std::format("cannot be laid out for a shader. Entry {} is refused for reason {}", answer.entry, answer.reason);
    case field_refusal_list:
        return std::format("varies, and a control in row {} of a list follows it. A list serves the whole surface, so its controls follow a field_value", answer.part);
    case field_refusal_distribution:
        return "has a knot at a share of the surface and was not measured";
    case field_refusal_picture:
        return "reads one of its figures from a picture, and has none or a volume";
    case field_refusal_visits:
        return "asks a point to visit more places than a scatter does, and elements past that would go missing. A wider spacing, smaller elements or fewer layers pass";
    case field_refusal_capacity:
        return "does not fit the room it measured itself";
    case field_refusal_memory:
        return "ran out of memory";
    }
    __builtin_verbose_trap("fields", "a refusal is of a kind no case names");
}

// --- [PLANNING]

struct Planner {
    field_graph fields;
    std::vector<Surface_reads> reads;
    Field_plan plan{};

    auto evaluated(const field_control& control, std::uint32_t before) -> Followed_result {
        const auto& read = reads[control.field - 1U];
        const Field_evaluation wanted{.before = read.following || control.reach == field_reach_piece ? before : 0U, .reach = control.reach, .surfaces = read.named};
        const auto beside = [&](const Field_evaluation& held) { return held.before == wanted.before && held.reach == wanted.reach && held.surfaces == wanted.surfaces; };
        const auto holds = [&](const Field_evaluation& held) { return beside(held) && std::ranges::contains(held.results, control.field); };
        const auto takes = [&](const Field_evaluation& held) {
            const auto all = std::views::concat(held.results, std::views::single(control.field)) | std::ranges::to<std::vector>();
            return beside(held) && lowered(fields, {}, all).refusal == field_refusal_none;
        };
        const auto held = std::ranges::find_if(plan.evaluations, holds);
        const auto open = held != plan.evaluations.end() ? held : std::ranges::find_if(plan.evaluations, takes);
        const auto place = static_cast<std::size_t>(open - plan.evaluations.begin());
        plan.evaluations.insert(plan.evaluations.end(), open == plan.evaluations.end() ? 1U : 0U, wanted);
        auto& results = plan.evaluations[place].results;
        plan.evaluations[place].measured = united(plan.evaluations[place].measured, read.measured);
        plan.evaluations[place].once = united(plan.evaluations[place].once, control.reach != field_reach_texel ? read.measured : read.once);
        results.insert(results.end(), std::ranges::contains(results, control.field) ? 0U : 1U, control.field);
        return {.evaluation = place, .result = static_cast<std::size_t>(std::ranges::find(results, control.field) - results.begin()) + 1U, .field = control.field, .lane = control.lane};
    }

    auto follow(Followed_stage stage, const field_control& control, std::uint32_t before) -> Followed_stage {
        const auto result = evaluated(control, before);
        const auto entry = static_cast<std::uint32_t>(std::ranges::find(stage.followed, result) - stage.followed.begin());
        stage.followed.insert(stage.followed.end(), entry == stage.followed.size() ? 1U : 0U, result);
        stage.controls.push_back(control);
        stage.controls.back().field = entry + 1U;
        return stage;
    }

    auto add(const material_node& node) -> std::expected<void, field_lowered> {
        const auto place = [&](Followed_stage stage, const field_control& control) -> std::expected<Followed_stage, field_lowered> {
            const auto settle = [&] {
                stage.settled.push_back(control);
                return std::move(stage);
            };
            return accepted(lowered(fields, std::span{&control, 1UZ}, {})).transform([&](const field_lowered& alone) {
                return alone.steps == 0U ? settle() : follow(std::move(stage), control, node.before);
            });
        };
        return fold(controls_of(node), Followed_stage{}, place).transform([&](Followed_stage&& stage) { plan.stages.push_back(std::move(stage)); });
    }
};

}

// --- [EXPORTED]

auto field_nodes(std::span<const material_node> fields) -> std::vector<field_node> {
    const auto named = std::views::transform([](const field_type& type) static { return std::string_view{type.name}; });
    const auto names = std::views::concat(shared_types() | named, surface_field_types | named) | std::ranges::to<std::vector>();
    return fields | std::views::transform([&](const material_node& node) {
        const auto found = std::ranges::find(names, std::string_view{node.stage});
        return field_node{
            .type = found != names.end() ? static_cast<std::uint32_t>(found - names.begin()) + 1U : std::uint32_t{field_kind_none},
            .control_count = static_cast<std::uint32_t>(node.control_count),
            .record = node.record,
            .controls = node.controls
        };
    }) | std::ranges::to<std::vector>();
}

auto reads_picture(std::string_view stage, std::span<const std::byte> record) -> bool {
    return std::ranges::none_of(shared_types(), [&](const field_type& type) { return type.name == stage && type.pictured != nullptr && type.pictured(record.data()) == 0U; });
}

auto reads_of(std::span<const Node> fields, std::uint32_t number) -> Surface_reads { return number != 0U ? reads_of(field_nodes(described(fields.first(number)))).back() : Surface_reads{}; }

auto varies(std::span<const Node> fields, std::uint32_t number) -> bool { return number == 0U || varies(field_nodes(described(fields.first(number))), field_control{.field = number, .lanes = 1U}); }

auto graph_of(std::span<const field_node> fields, std::span<const field_measurement> measurements) -> field_graph {
    return {
        .fields = fields.data(),
        .field_count = fields.size(),
        .added = surface_field_types.data(),
        .added_count = surface_field_types.size(),
        .measurements = measurements.data(),
        .measurement_count = measurements.size(),
    };
}

auto lowered(field_graph asked, std::span<const field_control> controls, std::span<const std::uint32_t> results, std::optional<const field_storage&> storage) -> field_lowered {
    asked.controls = controls.data();
    asked.control_count = controls.size();
    asked.results = results.data();
    asked.result_count = results.size();
    return field_graph_lower(&asked, storage ? &*storage : nullptr);
}

auto varies(std::span<const field_node> fields, const field_control& control) -> bool { return lowered(graph_of(fields), std::span{&control, 1UZ}, {}).steps != 0U; }

auto plan_fields(std::span<const field_node> fields, std::span<const material_node> stages) -> std::expected<Field_plan, field_lowered> {
    const auto shares = shares_of(fields, stages);
    const auto measurements = unmeasured(shares);
    const auto asked = graph_of(fields, measurements);
    return accepted(lowered(asked, {}, {})).and_then([&](const field_lowered&) {
        Planner planner{.fields = asked, .reads = reads_of(fields), .plan = {.shares = shares}};
        return each(stages, [&](const material_node& node) { return planner.add(node); }).transform([&] { return std::move(planner.plan); });
    });
}

auto guides_in(const Definition& definition, const Record_bytes& record) -> std::vector<Address> {
    const auto guides = [](const Part& part) static {
        return part.definition->parameters | std::views::filter([](const material_parameter& held) static {
            return held.kind == material_parameter_kind_guide;
        }) | std::views::transform([at = part.at](const material_parameter& held) {
            return std::views::indices(std::max(held.count, 1U))
                   | std::views::transform([at, offset = held.offset](std::size_t entry) { return Address{.list = at.list, .offset = at.offset + offset + entry * sizeof(material_guide)}; });
        }) | std::views::join;
    };
    return parts_of(definition, record, {}, {}) | std::views::transform(guides) | std::views::join | std::views::filter([&](const Address& at) {
        return got<material_guide>(record.at(at)).field != 0U;
    }) | std::ranges::to<std::vector>();
}

auto field_failure(std::span<const Node> fields, const field_lowered& answer) -> Failure {
    const auto place = answer.field != 0U && answer.field <= fields.size() ? fields[answer.field - 1U].place : std::string{"a field"};
    return answer.refusal == field_refusal_memory ? Failure{.cause = Cause::out_of_memory, .message = std::format("{} {}", place, reason_of(answer)), .place = place}
                                                  : Failure{refused(material_refusal_unfit, place, reason_of(answer)).error()};
}

auto lowerable(const Catalog& catalog, std::span<const Node> stages, std::span<const Node> fields) -> std::expected<void, Failure> {
    const auto nodes = field_nodes(described(fields));
    const auto formed = described(stages);
    const auto measurements = unmeasured(shares_of(nodes, formed));
    const auto asked = graph_of(nodes, measurements);
    const auto fits = [&](std::span<const std::uint32_t> results) -> std::expected<void, field_lowered> {
        const field_storage nothing{};
        const auto answer = lowered(asked, {}, results, nothing);
        return answer.refusal == field_refusal_picture ? std::expected<void, field_lowered>{} : accepted(answer).transform([](const field_lowered&) static {});
    };
    const auto guided = [&](const Node& node) {
        return each(guides_in(*catalog.record(node.stage), node.made), [&](const Address& at) {
            const auto field = got<material_guide>(node.made.at(at)).field;
            return fits(std::span{&field, 1UZ});
        });
    };
    return plan_fields(nodes, formed)
        .and_then([&](const Field_plan& plan) { return each(plan.evaluations, [&](const Field_evaluation& held) { return fits(held.results); }); })
        .and_then([&] { return each(stages, guided); })
        .transform_error([&](const field_lowered& answer) { return field_failure(fields, answer); });
}

auto settled(std::span<const Node> fields, const field_control& control, std::span<std::byte> row) -> std::expected<void, Failure> {
    const auto nodes = field_nodes(described(fields.first(control.field)));
    const field_storage storage{.record = row.data()};
    return accepted(lowered(graph_of(nodes), std::span{&control, 1UZ}, {}, storage)).transform([](const field_lowered&) static {}).transform_error([&](const field_lowered& answer) {
        return field_failure(fields, answer);
    });
}

auto settled(std::span<const field_node> fields, std::span<const field_control> controls, Record_bytes record) -> std::expected<Record_bytes, Failure> {
    const auto lists = record.links | std::views::filter([](const List_link& link) static { return link.block == 0U; }) | std::views::transform([&](const List_link& link) {
        auto& rows = record.lists[link.target - 1U];
        const auto count = count_at(record, {.offset = link.offset});
        return field_list{
            .rows = rows.data(),
            .place = static_cast<std::uint32_t>(link.offset) + 1U,
            .count = static_cast<std::uint32_t>(count),
            .size = static_cast<std::uint32_t>(rows.size() / std::max(count, 1UZ)),
            .reserved = 0U
        };
    }) | std::ranges::to<std::vector>();
    const field_storage storage{.record = record.record.data(), .lists = lists.data(), .list_count = lists.size()};
    return accepted(lowered(graph_of(fields), controls, {}, storage)).transform([&](const field_lowered&) { return std::move(record); }).transform_error([](const field_lowered& answer) static {
        return field_failure({}, answer);
    });
}

auto with_made_lists(const Definition& definition, Record_bytes record, const std::string& place) -> std::expected<Record_bytes, Failure> {
    const auto parts = parts_of(definition, record, {}, place);
    return fold(parts | std::views::reverse, std::move(record), [](Record_bytes made, const Part& part) static {
        const auto type = making(part.definition->name);
        const auto members = type ? borrowed(type->members, type->member_count) : std::span<const field_member>{};
        const auto built = [](const field_member& member) static { return member.kind == field_member_kind_made; };
        return fold(members | std::views::filter(built), std::move(made), [&](Record_bytes held, const field_member& member) { return grown(std::move(held), *type, member, part); });
    });
}

auto followed_record(const Followed_stage& stage, std::span<const Field_samples> samples, std::span<const field_measurement> measurements) -> Record_bytes {
    const auto placed = [&](const field_control& control) {
        const auto held = std::ranges::find_if(
            measurements, [&](const field_measurement& measured) { return measured.field == stage.followed[control.field - 1U].field && measured.measure == control.response.measure; });
        return borrowed(control.response.knots.first, control.response.knots.count) | std::views::transform([&](field_knot knot) {
            knot.at = held != measurements.end() ? field_distribution_value(held->distribution, knot.at) : knot.at;
            return knot;
        }) | std::ranges::to<std::vector>();
    };
    auto controls = stage.controls;
    std::ranges::for_each(controls, [](field_control& control) static { control.response.measure = field_measure_value; });
    const auto followed = stage.followed | std::views::transform([&](const Followed_result& entry) {
        const auto& held = samples[entry.evaluation];
        return material_followed{.samples = held.address + (entry.result - 1U) * held.stride, .lane = entry.lane, .each = held.each};
    }) | std::ranges::to<std::vector>();
    const std::array whole{material_following{
        .controls = {.first = nullptr, .count = static_cast<std::uint32_t>(stage.controls.size()), .offset = 0U},
        .followed = {.first = nullptr, .count = static_cast<std::uint32_t>(followed.size()), .offset = 0U},
    }};
    Record_bytes made{};
    made.record.assign_range(std::as_bytes(std::span{whole}));
    made.links = {{.block = 0U, .offset = offsetof(material_following, controls), .target = 1U}, {.block = 0U, .offset = offsetof(material_following, followed), .target = 2U}};
    const auto keep = [&](const auto& rows) { made.lists.emplace_back(std::from_range, std::as_bytes(std::span{rows})); };
    keep(controls);
    keep(followed);
    std::ranges::for_each(std::views::enumerate(stage.controls), [&](const auto& row) -> void {
        const auto& [index, control] = row;
        const auto place = static_cast<std::size_t>(index) * sizeof(field_control) + offsetof(field_control, response.knots.first);
        made.links.insert(made.links.end(), control.response.knots.count != 0U ? 1U : 0U, List_link{.block = 1U, .offset = place, .target = made.lists.size() + 1U});
        keep(placed(control));
    });
    return made;
}

}

#pragma clang assume_nonnull end
