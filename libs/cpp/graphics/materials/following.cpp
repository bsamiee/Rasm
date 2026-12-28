#include "following.hpp"

#include <algorithm>
#include <array>
#include <format>
#include <iterator>
#include <optional>
#include <ranges>
#include <string_view>
#include <utility>

#include "catalog.hpp"
#include "data/outcomes/traversal.hpp"
#include "fields/types.hpp"
#include "forming.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/preparation.h"

#pragma clang assume_nonnull begin

using data::outcomes::each;
using data::outcomes::fold;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::viewed;

namespace graphics::materials {
namespace {

// --- [TYPES] ---------------------------------------------------------------------------

auto united(const std::vector<std::uint32_t>& one, const std::vector<std::uint32_t>& other) -> std::vector<std::uint32_t> {
    std::vector<std::uint32_t> both{};
    std::ranges::set_union(one, other, std::back_inserter(both));
    return both;
}

struct Surface_reads {
    bool following{};
    std::vector<std::uint32_t> named{};
    std::vector<std::uint32_t> measured{};

    auto joined(const Surface_reads& other) const -> Surface_reads {
        return {.following = following || other.following, .named = united(named, other.named), .measured = united(measured, other.measured)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto count_at(const Record_bytes& record, const Address& at) -> std::size_t { return got<std::uint32_t>(record.at({.list = at.list, .offset = at.offset + sizeof(void*)})); }

auto making(std::string_view name) -> const field_type* _Nullable {
    const auto kinds =
        std::views::iota(field_kind_none + 1U, std::uint32_t{field_kind_added}) | std::views::transform([](std::uint32_t kind) static { return field_kind_type(static_cast<field_kind>(kind)); });
    const auto found = std::ranges::find_if(kinds, [&](const field_type* type) { return type->made != nullptr && type->name == name; });
    return found != kinds.end() ? *found : nullptr;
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
        record.linked();
        return std::move(record);
    };
    return rows.reason != 0U ? failure(Cause::invalid, std::format("{} cannot be laid out for a shader. Entry {} is refused for reason {}", part.place, rows.entry, rows.reason))
                             : std::expected<Record_bytes, Failure>{add()};
}

// --- [RECORDS]

auto type_of(const field_graph& graph, std::uint32_t type) -> const field_type& {
    return type < field_kind_added ? *field_kind_type(static_cast<field_kind>(type)) : viewed(graph.added, graph.added_count)[type - field_kind_added];
}

// --- [LOWERING]

auto lowered(const field_graph& fields, std::span<const field_control> controls, std::span<const std::uint32_t> results) -> field_lowered {
    auto asked = fields;
    asked.controls = controls.data();
    asked.control_count = controls.size();
    asked.results = results.data();
    asked.result_count = results.size();
    const field_storage storage{};
    return field_graph_lower(&asked, &storage);
}

auto accepted(const field_lowered& answer) -> std::expected<field_lowered, field_lowered> {
    return answer.refusal == field_refusal_none ? std::expected<field_lowered, field_lowered>{answer} : std::unexpected{answer};
}

// --- [READING]

auto reads_of(const field_graph& graph, std::span<const Surface_reads> earlier, const field_node& node) -> Surface_reads {
    const auto& type = type_of(graph, node.type);
    const auto member = [&](Surface_reads held, const field_member& read) -> Surface_reads {
        const auto number = got<std::uint32_t>(viewed(static_cast<const std::byte*>(node.record), type.size).subspan(read.offset));
        switch (read.kind) {
        case field_member_kind_field:
            return number != 0U ? held.joined(earlier[number - 1U]) : held;
        case field_member_kind_basis:
            return held.joined({.following = number == field_basis_stock || number == field_basis_piece});
        case field_member_kind_surface:
            return held.joined({.following = number == 0U, .named = std::vector<std::uint32_t>(number != 0U ? 1U : 0U, number)});
        case field_member_kind_picture:
        case field_member_kind_rows:
        case field_member_kind_authored:
        case field_member_kind_made:
            return held;
        }
        __builtin_verbose_trap("fields", "a member of a field is of a kind no case names");
    };
    const Surface_reads itself{.measured = std::vector<std::uint32_t>(measures_relief(type) ? 1U : 0U, static_cast<std::uint32_t>(earlier.size()) + 1U)};
    const auto own = std::ranges::fold_left(viewed(type.members, type.member_count), itself, member);
    return std::ranges::fold_left(viewed(node.controls, node.control_count), own, [&](const Surface_reads& held, const field_control& control) { return held.joined(earlier[control.field - 1U]); });
}

auto reads_of(const field_graph& graph) -> std::vector<Surface_reads> {
    std::vector<Surface_reads> reads{};
    reads.reserve(graph.field_count);
    std::ranges::for_each(viewed(graph.fields, graph.field_count), [&](const field_node& node) { reads.push_back(reads_of(graph, reads, node)); });
    return reads;
}

auto shares_of(const field_graph& graph, std::span<const material_node> stages) -> std::vector<Field_share> {
    const auto controls = [](const auto& node) static { return viewed(node.controls, node.control_count); };
    std::vector<Field_share> shares{};
    const auto gather = [&](std::span<const field_control> held) {
        shares.append_range(held | std::views::filter([](const field_control& control) static {
            return control.response.measure != field_measure_value;
        }) | std::views::transform([](const field_control& control) static { return Field_share{.field = control.field, .measure = control.response.measure}; }));
    };
    std::ranges::for_each(viewed(graph.fields, graph.field_count) | std::views::transform(controls), gather);
    std::ranges::for_each(stages | std::views::transform(controls), gather);
    std::ranges::sort(shares);
    shares.erase(std::ranges::unique(shares).begin(), shares.end());
    return shares;
}

// --- [PLANNING]

struct Planner {
    const field_graph& fields;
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
        results.insert(results.end(), std::ranges::contains(results, control.field) ? 0U : 1U, control.field);
        return {.field = control.field, .evaluation = place, .result = static_cast<std::size_t>(std::ranges::find(results, control.field) - results.begin()) + 1U, .lane = control.lane};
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
                return alone.bytes == 0U ? settle() : follow(std::move(stage), control, node.before);
            });
        };
        return fold(viewed(node.controls, node.control_count), Followed_stage{}, place).transform([&](Followed_stage&& stage) { plan.stages.push_back(std::move(stage)); });
    }
};

}

// --- [EXPORTED]

auto field_nodes(std::span<const material_node> fields, std::span<const field_type> added) -> std::vector<field_node> {
    const auto shared = std::views::iota(field_kind_none + 1U, std::uint32_t{field_kind_added})
                        | std::views::transform([](std::uint32_t kind) static { return std::string_view{field_kind_type(static_cast<field_kind>(kind))->name}; });
    const auto names = std::views::concat(shared, added | std::views::transform([](const field_type& type) static { return std::string_view{type.name}; })) | std::ranges::to<std::vector>();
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

auto plan_fields(const field_graph& fields, std::span<const material_node> stages) -> std::expected<Field_plan, field_lowered> {
    const auto shares = shares_of(fields, stages);
    const field_distribution unmeasured{};
    const auto measurements = shares
                              | std::views::transform([&](const Field_share& share) { return field_measurement{.field = share.field, .measure = share.measure, .distribution = &unmeasured}; })
                              | std::ranges::to<std::vector>();
    auto asked = fields;
    asked.measurements = measurements.data();
    asked.measurement_count = measurements.size();
    return accepted(lowered(asked, {}, {})).and_then([&](const field_lowered&) {
        Planner planner{.fields = asked, .reads = reads_of(asked), .plan = {.shares = shares}};
        planner.plan.surfaced = std::views::enumerate(planner.reads)
                                | std::views::filter([](const auto& numbered) static { return std::get<1>(numbered).following || !std::get<1>(numbered).named.empty(); })
                                | std::views::transform([](const auto& numbered) static { return static_cast<std::uint32_t>(std::get<0>(numbered)) + 1U; })
                                | std::ranges::to<std::vector>();
        return each(stages, [&](const material_node& node) { return planner.add(node); }).transform([&] { return std::move(planner.plan); });
    });
}

auto settled(const field_graph& fields, std::span<const field_control> controls, Record_bytes record) -> Record_bytes {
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
    auto asked = fields;
    asked.controls = controls.data();
    asked.control_count = controls.size();
    field_graph_lower(&asked, &storage);
    return record;
}

auto with_made_lists(const Definition& definition, Record_bytes record, const std::string& place) -> std::expected<Record_bytes, Failure> {
    const auto parts = parts_of(definition, record, {}, place);
    return fold(parts | std::views::reverse, std::move(record), [](Record_bytes made, const Part& part) static {
        const auto* const type = making(part.definition->name);
        const auto members = viewed(type != nullptr ? type->members : nullptr, type != nullptr ? type->member_count : 0UZ)
                             | std::views::filter([](const field_member& member) static { return member.kind == field_member_kind_made; });
        return fold(members, std::move(made), [&](Record_bytes held, const field_member& member) { return grown(std::move(held), *type, member, part); });
    });
}

auto followed_record(const Followed_stage& stage, std::span<const std::uint64_t> samples, std::size_t stride, std::span<const field_measurement> measurements) -> Record_bytes {
    const auto placed = [&](const field_control& control) {
        const auto held = std::ranges::find_if(
            measurements, [&](const field_measurement& measured) { return measured.field == stage.followed[control.field - 1U].field && measured.measure == control.response.measure; });
        return viewed(control.response.knots.first, control.response.knots.count) | std::views::transform([&](field_knot knot) {
            knot.at = held != measurements.end() ? field_distribution_value(held->distribution, knot.at) : knot.at;
            return knot;
        }) | std::ranges::to<std::vector>();
    };
    auto controls = stage.controls;
    std::ranges::for_each(controls, [](field_control& control) static { control.response.measure = field_measure_value; });
    const auto followed = stage.followed | std::views::transform([&](const Followed_result& entry) {
        return material_followed{.samples = samples[entry.evaluation] + (entry.result - 1U) * stride, .lane = entry.lane, .reserved = 0U};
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
    std::ranges::for_each(std::views::enumerate(stage.controls), [&](const auto& numbered) {
        const auto& [index, control] = numbered;
        const auto place = static_cast<std::size_t>(index) * sizeof(field_control) + offsetof(field_control, response.knots.first);
        made.links.insert(made.links.end(), control.response.knots.count != 0U ? 1U : 0U, List_link{.block = 1U, .offset = place, .target = made.lists.size() + 1U});
        keep(placed(control));
    });
    return made;
}

}

#pragma clang assume_nonnull end
