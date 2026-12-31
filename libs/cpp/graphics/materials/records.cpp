#include "records.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <initializer_list>
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <unordered_set>
#include <utility>
#include <variant>
#include <vector>

#include <glaze/core/context.hpp>
#include <glaze/core/meta.hpp>
#include <glaze/core/opts.hpp>
#include <glaze/core/read.hpp>
#include <glaze/core/reflect.hpp>
#include <glaze/forward.hpp>
#include <glaze/json/generic_fwd.hpp>
#include <glaze/json/read.hpp>
#include <glaze/json/write.hpp>
#include <magic_enum/magic_enum.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/materials/layouts/unit_list.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/random/hash.h"
#include "graphics/vector/outlines.h"
#include "graphics/vector/scrolls.h"

#include "catalog.hxx"
#include "design.h"
#include "following.hxx"
#include "library.h"
#include "slots.h"
#include "stage.h"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::One_of;
using data::outcomes::Overloaded;
using graphics::scheduling::Cause;

namespace graphics::materials {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto widest_line = 160UZ;
constexpr auto indentation = 4UZ;
constexpr auto longest_offer = 12UZ;
constexpr auto nearest_offers = 5UZ;
constexpr std::array name_kinds{material_parameter_kind_entry, material_parameter_kind_surface, material_parameter_kind_word};

}
}

// --- [TYPES] ---------------------------------------------------------------------------

template <>
struct glz::from<glz::JSON, packed_float2> {
    template <auto Opts>
    static auto op(packed_float2& held, glz::is_context auto&& context, auto&& at, auto end) -> void {
        std::array<float, 2> lanes{};
        glz::from<glz::JSON, std::array<float, 2>>::template op<Opts>(lanes, context, at, end);
        held = {lanes[0], lanes[1]};
    }
};

namespace graphics::materials {
namespace {

struct Row {
    std::uint32_t list{};
    std::uint32_t index{};
    std::size_t start{};
    std::uint32_t flags{};
};

struct Lane {
    std::reference_wrapper<Control> control;
    std::uint32_t index;
};

struct Laid_response {
    field_response response;
    std::size_t list;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NAMES]

auto distance(std::string_view one, std::string_view other) -> std::size_t {
    return std::ranges::fold_left(one, std::views::indices(other.size() + 1U) | std::ranges::to<std::vector>(), [&](const std::vector<std::size_t>& above, char letter) {
        std::vector<std::size_t> row{above.front() + 1U};
        std::ranges::for_each(
            std::views::indices(other.size()), [&](std::size_t index) { row.push_back(std::min({row.back() + 1U, above[index + 1U] + 1U, above[index] + (letter == other[index] ? 0U : 1U)})); });
        return row;
    }).back();
}

auto listed_names(auto&& rows, auto name) -> std::vector<std::string> {
    return std::forward<decltype(rows)>(rows) | std::views::transform([&](const auto& row) { return std::string{std::invoke(name, row)}; }) | std::ranges::to<std::vector>();
}

template <typename Enum>
auto case_names() -> std::vector<std::string> {
    return listed_names(magic_enum::enum_values<Enum>(), [](Enum held) static { return name_of(held); });
}

auto cases_of(const material_parameter& parameter) -> std::vector<std::string> { return listed_names(borrowed(parameter.cases, parameter.case_count), &material_case::name); }

auto json_string(std::string_view text) -> std::string { return glz::write_json(text).value_or(std::string{}); }

// --- [DEFINITIONS]

auto is_title(const material_parameter& parameter) -> bool { return parameter.kind == material_parameter_kind_word && std::string_view{parameter.name} == "name"; }

auto is_supplied(const material_parameter& parameter) -> bool { return (parameter.flags & material_parameter_flags_supplied) != 0U; }

auto control_size(const material_parameter& parameter) -> std::size_t { return std::size_t{parameter.lanes} * parameter_scalar_size(parameter.scalar); }

auto members(const Definition& definition) { return std::views::zip(definition.parameters, definition.parts); }

auto slot_of(material_parameter_kind kind) -> decltype(Value::slot) {
    switch (kind) {
    case material_parameter_kind_number:
    case material_parameter_kind_color:
    case material_parameter_kind_choice:
    case material_parameter_kind_entry:
    case material_parameter_kind_surface:
    case material_parameter_kind_word:
    case material_parameter_kind_part:
    case material_parameter_kind_rows:
        return std::nullopt;
    case material_parameter_kind_picture:
        return Picture{};
    case material_parameter_kind_guide:
        return Guide{};
    case material_parameter_kind_response:
        return Response{};
    case material_parameter_kind_field:
        return Source{};
    }
    __builtin_verbose_trap("material_parameter_kind", "the kind is no enumerator");
}

auto blank(const Definition& definition) -> Record {
    return {
        .definition = &definition,
        .values = members(definition) | std::views::transform([](const auto& row) static {
            const auto& [parameter, part] = row;
            auto slot = slot_of(parameter.kind);
            const bool holds = part == nullptr && !slot;
            return Value{
                .controls = std::vector<Control>(holds ? std::max(1U, parameter.count) : 0U),
                .records = part != nullptr && !is_list(parameter) ? std::vector{blank(*part)} : std::vector<Record>{},
                .slot = std::move(slot),
            };
        }) | std::ranges::to<std::vector>(),
    };
}

auto is_blank(const Source& source) -> bool { return source.name.empty() && source.own.empty(); }

auto is_blank(const Control& control) -> bool {
    return control.name.empty() && control.followers.empty() && std::ranges::all_of(control.lanes, [](double lane) static { return std::is_eq(lane <=> 0.0); });
}

auto is_blank(const Record& record) -> bool {
    const auto empty = Overloaded{
        [](const Picture& held) static { return held.path.empty() && held.texture == nullptr; },
        [](const Guide& held) static { return is_blank(held.source) && held.response.knots.empty(); },
        [](const Response& held) static { return held.knots.empty(); },
        [](const Source& held) static { return is_blank(held); }
    };
    return record.name.empty() && record.base.empty() && std::ranges::all_of(record.values, [&](const Value& value) {
        return std::ranges::all_of(value.controls, [](const Control& held) static { return is_blank(held); })
               && std::ranges::all_of(value.records, [](const Record& held) static { return is_blank(held); }) && (!value.slot || value.slot->visit(empty));
    });
}

auto fits(const material_parameter& parameter, double value) -> bool {
    const bool held = with_scalar(parameter.scalar,
        Overloaded{
            [&]<typename Number> {
                const auto stored = static_cast<double>(static_cast<Number>(value));
                return std::isfinite(stored) && (!is_combined(parameter) || std::is_eq(stored <=> value));
            },
            [&]<std::integral Number> {
                return value >= static_cast<double>(std::numeric_limits<Number>::lowest()) && value <= static_cast<double>(std::numeric_limits<Number>::max())
                       && std::is_eq(std::trunc(value) <=> value);
            }
        });
    return held && value >= parameter.least && value <= parameter.most;
}

auto choices_of(const material_parameter& parameter) {
    return borrowed(parameter.cases, parameter.case_count) | std::views::transform([](const material_case& choice) static { return static_cast<double>(choice.value); });
}

auto is_case(const material_parameter& parameter, double value) -> bool {
    const auto combines = [&] {
        const auto mask = combined_mask(parameter);
        return value >= 0.0 && value <= static_cast<double>(mask) && std::is_eq(std::trunc(value) <=> value) && (static_cast<std::uint32_t>(value) & ~mask) == 0U;
    };
    return is_combined(parameter) ? combines() : parameter.case_count == 0U || std::ranges::any_of(choices_of(parameter), [&](double choice) { return std::is_eq(choice <=> value); });
}

auto limits_of(const material_parameter& parameter) -> std::array<double, 2U> {
    const auto choices = choices_of(parameter);
    const auto [least, most] = choices.empty() ? std::ranges::min_max_result<double>{.min = parameter.least, .max = parameter.most} : std::ranges::minmax(choices);
    return (is_combined(parameter) ? combined_limits(parameter) : std::nullopt)
        .transform([](const std::array<std::uint32_t, 2U>& held) static { return std::array{static_cast<double>(held.front()), static_cast<double>(held.back())}; })
        .value_or(std::array{least, most});
}

auto nearest(const material_parameter& parameter, double value) -> double {
    const auto admitted = [&](double choice) { return fits(parameter, choice) && is_case(parameter, choice); };
    const auto usual = [&] { return data::outcomes::find(choices_of(parameter), admitted).value_or(limits_of(parameter).front()); };
    return admitted(value) ? value : parameter.case_count == 0U ? std::clamp(value, parameter.usual_least, parameter.usual_most) : usual();
}

auto settle(Record& record) -> void {
    std::ranges::for_each(std::views::zip(record.definition->parameters, record.values), [](const auto& row) static -> void {
        const auto& [parameter, value] = row;
        std::ranges::for_each(value.controls | std::views::take(parameter.count == 0U && !value.stated ? 1 : 0),
            [&](Control& control) { std::ranges::for_each(control.lanes | std::views::take(parameter.lanes), [&](double& lane) { lane = nearest(parameter, lane); }); });
    });
}

// --- [ENCODING]

auto number_json(const material_parameter& parameter, double value) -> glz::generic {
    const auto cases = borrowed(parameter.cases, parameter.case_count);
    const auto choice = std::ranges::find_if(cases, [&](const material_case& held) { return std::is_eq(static_cast<double>(held.value) <=> value); });
    const auto spelled_out = [&] {
        const auto held = static_cast<std::uint32_t>(value);
        auto parts = cases | std::views::filter([held](const material_case& one) {
            const auto bits = static_cast<std::uint32_t>(one.value);
            return bits != 0U && (bits & held) == bits;
        });
        return combined_mask(parts) == held ? json_array(parts, [](const material_case& one) static { return glz::generic(std::string_view{one.name}); }) : glz::generic(value);
    };
    return choice != cases.end() ? glz::generic(std::string_view{choice->name}) : is_combined(parameter) && is_case(parameter, value) ? spelled_out() : glz::generic(value);
}

auto lanes_json(const material_parameter& parameter, std::span<const double> value, std::uint32_t lanes) -> glz::generic {
    const auto held = value | std::views::take(lanes);
    const auto number = [&](double lane) { return number_json(parameter, lane); };
    const bool even = parameter.kind != material_parameter_kind_color && std::ranges::all_of(held, [&](double lane) { return std::is_eq(lane <=> value.front()); });
    return even ? number(value.front()) : json_array(held, number);
}

auto source_json(const Source& source) -> glz::generic { return source.own.empty() ? glz::generic(std::string_view{source.name}) : step_json(source.own.front()); }

auto response(const field_response& held, const std::string& place) -> std::expected<Response, Refusal> {
    const auto knot = [](const field_knot& row) static { return Knot{.at = row.at, .value = {double{row.value.x}, double{row.value.y}, double{row.value.z}, double{row.value.w}}}; };
    return held.knots.count > field_rows_limit ? excess_rows(joined(place, "knots"), held.knots.count)
           : held.knots.count != 0U && held.knots.first == nullptr
               ? refused(material_refusal_malformed, joined(place, "knots"), "counts knots it does not hold")
               : std::expected<Response, Refusal>{Response{.knots = borrowed(held.knots) | std::views::transform(knot) | std::ranges::to<std::vector>(), .blend = held.blend, .measure = held.measure}};
}

auto response_json(const material_parameter& parameter, const Response& held, std::uint32_t lanes) -> glz::generic {
    const auto knot = [&](const Knot& row) { return glz::generic(glz::generic::array_t{glz::generic(double{row.at}), lanes_json(parameter, row.value, lanes)}); };
    return json_object(glz::generic::object_t{}, "knots", json_array(held.knots, knot), "blend", name_of(held.blend), "measure", name_of(held.measure));
}

auto follower_json(const material_parameter& parameter, const Follower& follower) -> glz::generic {
    return json_object(response_json(parameter, follower.response, follower.lanes), "field", source_json(follower.source), "lane", name_of(follower.lane), "reach", name_of(follower.reach));
}

auto control_json(const material_parameter& parameter, const Control& held) -> glz::generic {
    const auto followed = [&](const Follower& follower) {
        const auto numbers = std::span{held.lanes}.subspan(follower.first);
        return json_object(follower_json(parameter, follower), "value", lanes_json(parameter, numbers, follower.lanes), "follows", follower.follows);
    };
    const auto lane = [&](std::uint32_t index) {
        const auto found = std::ranges::find(held.followers, index, &Follower::first);
        return found != held.followers.end() ? followed(*found) : number_json(parameter, held.lanes[index]);
    };
    return !held.name.empty()                                                               ? glz::generic(std::string_view{held.name})
           : held.followers.size() == 1U && held.followers.front().lanes == parameter.lanes ? followed(held.followers.front())
           : held.followers.empty()                                                         ? lanes_json(parameter, held.lanes, parameter.lanes)
                                                                                            : json_array(std::views::indices(parameter.lanes), lane);
}

auto record_json(const Record& record, glz::generic made = glz::generic::object_t{}, std::optional<glz::generic> stated = {}) -> glz::generic;

auto value_json(const material_parameter& parameter, const Value& value) -> glz::generic {
    const auto lanes = std::max(1U, parameter.lanes);
    const auto control = [&](const Control& held) { return control_json(parameter, held); };
    const auto slot = Overloaded{
        [](const Picture& held) static {
            const auto page = held.page > 0U ? std::optional{glz::generic(static_cast<double>(held.page))} : std::nullopt;
            return json_object(glz::generic::object_t{}, "path", held.path, "page", page, "layer", text_json(held.layer), "content", name_of(held.content));
        },
        [&](const Guide& held) {
            return json_object(response_json(parameter, held.response, lanes),
                "field",
                source_json(held.source),
                "lane",
                name_of(held.lane),
                "extent",
                glz::generic(glz::generic::array_t{glz::generic(held.extent[0]), glz::generic(held.extent[1])}));
        },
        [&](const Response& held) { return response_json(parameter, held, lanes); },
        [](const Source& held) static { return source_json(held); }
    };
    return value.slot                                      ? value.slot->visit(slot)
           : is_list(parameter) && !value.controls.empty() ? json_array(value.controls, control)
           : is_list(parameter)                            ? json_array(value.records, [](const Record& held) static { return record_json(held); })
           : value.records.empty()                         ? control(value.controls.front())
                                                           : record_json(value.records.front());
}

auto record_json(const Record& record, glz::generic made, std::optional<glz::generic> stated) -> glz::generic {
    auto whole = json_object(std::move(made), "name", text_json(record.name), "base", text_json(record.base), "source", text_json(record.source), "stated", std::move(stated));
    auto rows =
        std::views::zip(record.definition->parameters, record.values) | std::views::filter([](const auto& row) static { return !is_title(std::get<0>(row)) && !is_supplied(std::get<0>(row)); });
    std::ranges::for_each(rows, [&](const auto& row) -> void {
        const auto& [parameter, value] = row;
        whole.get_object()[parameter.name] = value_json(parameter, value);
    });
    return whole;
}

auto input_json(const Input& input) -> glz::generic { return input.surface.empty() ? json_array(input.steps, step_json) : glz::generic(std::string_view{input.surface}); }

// --- [PRINTING]

auto printed_number(double value) -> std::string {
    const auto rounded = static_cast<float>(value);
    const auto positive = value + 0.0;
    return std::is_eq(std::trunc(positive) <=> positive) && std::abs(positive) < 1e15 ? std::format("{:.0f}", positive)
           : std::is_eq(double{rounded} <=> value)                                    ? std::format("{}", rounded)
                                                                                      : std::format("{}", positive);
}

auto block(char open, const std::vector<std::string>& items, char close, std::size_t indent) -> std::string {
    const auto* const padding = open == '{' ? " " : "";
    const auto whole = items.empty() ? std::format("{}{}", open, close)
                                     : std::format("{}{}{}{}{}", open, padding, items | std::views::join_with(std::string_view{", "}) | std::ranges::to<std::string>(), padding, close);
    const auto margin = std::string(indent + indentation, ' ');
    const auto rows = [&] {
        return std::format("{}\n{}{}\n{}{}", open, margin, items | std::views::join_with(std::format(",\n{}", margin)) | std::ranges::to<std::string>(), std::string(indent, ' '), close);
    };
    return whole.contains('\n') || indent + whole.size() > widest_line ? rows() : whole;
}

auto printed(const glz::generic& value, std::size_t indent) -> std::string {
    return value.data.visit(Overloaded{
        [](const One_of<std::nullptr_t, bool, std::string> auto& held) static { return glz::write_json(held).value_or(std::string{}); },
        [](double held) static { return printed_number(held); },
        [&](const glz::generic::array_t& held) {
            const auto items = held | std::views::transform([&](const glz::generic& item) { return printed(item, indent + indentation); }) | std::ranges::to<std::vector>();
            return block('[', items, ']', indent);
        },
        [&](const glz::generic::object_t& held) {
            const auto items = held
                               | std::views::transform([&](const auto& row) { return std::format("{}: {}", json_string(row.first), printed(row.second, indent + indentation)); })
                               | std::ranges::to<std::vector>();
            return block('{', items, '}', indent);
        }
    });
}

// --- [STATED]

auto stated_in(const Record& record, const auto&... enter) -> std::vector<std::string> {
    std::vector<std::string> places;
    each_value(
        record,
        [&](Seat seat, const material_parameter&, const Value&) { places.push_back(std::move(seat.place)); },
        [](const material_parameter&, const Value& value) static { return value.stated; },
        enter...);
    return places;
}

auto state_only(Record& record, std::vector<std::string> places) -> void {
    std::ranges::sort(places);
    each_value(
        record,
        [&](const Seat& seat, const material_parameter&, Value& value) { value.stated = std::ranges::binary_search(places, seat.place); },
        [](const material_parameter&, const Value&) static { return true; });
}

// --- [ENTRIES]

auto list_at(const Record& record [[clang::lifetimebound]], std::string_view path) -> std::optional<const std::vector<Record>&> {
    const auto dot = path.find('.');
    const bool last = dot == std::string_view::npos;
    const auto& definition = *record.definition;
    const auto index = definition.index(path.substr(0U, dot));
    const bool holds = index && definition.parts[*index] != nullptr && is_list(definition.parameters[*index]) == last;
    return !holds ? std::nullopt : last ? std::optional<const std::vector<Record>&>{record.values[*index].records} : list_at(record.values[*index].records.front(), path.substr(dot + 1U));
}

struct Scope {
    std::reference_wrapper<const Record> record;
    std::optional<std::reference_wrapper<const Scope>> parent;

    auto rows(std::string_view path) const -> std::optional<const std::vector<Record>&> {
        return list_at(record, path).or_else([&] { return parent.and_then([&](const Scope& outer) { return outer.rows(path); }); });
    }
};

auto name_entries(Record& record, std::optional<std::reference_wrapper<const Scope>> parent = {}) -> void {
    const Scope scope{.record = record, .parent = parent};
    std::ranges::for_each(std::views::zip(record.definition->parameters, record.values), [&](const auto& row) -> void {
        const auto& [parameter, value] = row;
        const auto counts = [&](const Control& control) { return parameter.kind == material_parameter_kind_entry && control.lanes[0] >= 1.0; };
        std::ranges::for_each(value.records, [&](Record& entry) { name_entries(entry, std::cref(scope)); });
        std::ranges::for_each(value.controls | std::views::filter(counts), [&](Control& control) {
            const auto rows = scope.rows(text_of(parameter.part));
            const auto index = static_cast<std::size_t>(control.lanes[0]) - 1U;
            control.name = rows && index < rows->size() ? (*rows)[index].name : std::string{};
            control.lanes[0] = control.name.empty() ? control.lanes[0] : 0.0;
        });
    });
}

auto trim(Record& record) -> void {
    const auto parameters = record.definition != nullptr ? std::span<const material_parameter>{record.definition->parameters} : std::span<const material_parameter>{};
    std::ranges::for_each(std::views::zip(parameters, record.values), [](const auto& row) static -> void {
        const auto& [parameter, value] = row;
        auto& entries = value.records;
        std::ranges::for_each(entries, trim);
        const auto last = std::ranges::find_last_if(entries, [&](const Record& entry) { return parameter.count == 0U || !is_blank(entry); });
        entries.erase(last.empty() ? entries.begin() : std::next(last.begin()), entries.end());
    });
}

// --- [ADDRESSES]

auto control_at(std::span<const Placed_value> values, const field_control& wanted) -> std::optional<Lane> {
    const auto includes = [&](const Placed_value& held) {
        const auto& seat = held.seat;
        const auto end = seat.offset + control_size(held.parameter) * held.value.get().controls.size();
        return wanted.rows != nested_list && seat.list == wanted.rows && seat.row == (wanted.rows != 0U ? wanted.row : 0U) && wanted.offset >= seat.offset && wanted.offset < end;
    };
    return data::outcomes::find(values, includes).and_then([&](const Placed_value& held) -> std::optional<Lane> {
        const auto inside = wanted.offset - held.seat.offset;
        const auto word = parameter_scalar_size(held.parameter.get().scalar);
        const auto lanes = held.parameter.get().lanes;
        const auto aligned = [&] -> std::optional<Lane> {
            const auto position = inside / word;
            const auto first = static_cast<std::uint32_t>(position % lanes);
            return wanted.lanes <= lanes - first ? std::optional{Lane{.control = held.value.get().controls[position / lanes], .index = first}} : std::nullopt;
        };
        return word != 0U && lanes != 0U && wanted.lanes != 0U && inside % word == 0U ? aligned() : std::nullopt;
    });
}

// --- [FOLLOWING]

auto overlaps(const Follower& held, std::uint32_t first, std::uint32_t lanes) -> bool { return held.first < first + lanes && first < held.first + held.lanes; }

auto split(Control& held, std::uint32_t lane) -> void {
    const auto projected = [](Follower whole, std::uint32_t channel) static {
        whole.first += channel;
        whole.lanes = 1U;
        whole.lane = whole.lane == field_lane_each ? static_cast<field_lane>(channel) : whole.lane;
        std::ranges::for_each(whole.response.knots, [channel](Knot& knot) { knot.value = {knot.value[channel]}; });
        return whole;
    };
    const auto parts = [&](const Follower& whole) {
        const bool parted = whole.lanes > 1U && overlaps(whole, lane, 1U);
        return std::views::indices(parted ? whole.lanes : 1U) | std::views::transform([&whole, parted, projected](std::uint32_t channel) { return parted ? projected(whole, channel) : whole; });
    };
    held.followers = held.followers | std::views::transform(parts) | std::views::join | std::ranges::to<std::vector>();
}

// --- [DECODING]

auto number(const glz::generic& value, const std::string& place) -> std::expected<double, Refusal> {
    const auto* const held = value.get_if<double>();
    return held == nullptr ? unfit(value, place, ", no number") : std::expected<double, Refusal>{*held};
}

auto number(const glz::generic& value, const std::string& place, parameter_scalar scalar) -> std::expected<double, Refusal> {
    return number(value, place).and_then([&](double held) {
        const auto kept = stored(scalar, held);
        return std::isfinite(kept)
                   ? std::expected<double, Refusal>{kept}
                   : refused(material_refusal_outside, place, std::format("is {}, more than its {} bits hold", shown(value), 8U * parameter_scalar_size(scalar)), finite_range(scalar), held);
    });
}

auto chosen(const material_parameter& parameter, double value, const std::string& place, std::uint32_t row = 0U) -> std::expected<void, Refusal> {
    return is_case(parameter, value)
               ? accepted()
               : refused(material_refusal_outside, place, std::format("is {}, no choice of it. {}", printed_number(value), offered({}, cases_of(parameter))), limits_of(parameter), value, row);
}

auto allowed(const material_parameter& parameter, double value, const std::string& place, std::uint32_t row = 0U) -> std::expected<void, Refusal> {
    const auto outside = [&] {
        const auto unit = text_of(parameter.code);
        const auto limits = is_combined(parameter) ? limits_of(parameter) : std::array{parameter.least, parameter.most};
        return refused(material_refusal_outside,
            place,
            std::format("is {}{}, outside {} to {}",
                printed_number(value),
                unit.empty() || unit == "1" ? std::string{} : std::format(" {}", unit),
                printed_number(limits.front()),
                printed_number(limits.back())),
            limits,
            value,
            row);
    };
    return chosen(parameter, value, place, row).and_then([&] { return fits(parameter, value) ? accepted() : outside(); });
}

auto lane_of(const material_parameter& parameter, const glz::generic& value, const std::string& place) -> std::expected<double, Refusal> {
    const bool combined = is_combined(parameter);
    const auto one = [&](const glz::generic& item, const std::string& at) -> std::expected<double, Refusal> {
        const auto* const text = item.get_if<std::string>();
        const auto choice = data::outcomes::find(borrowed(parameter.cases, parameter.case_count), [&](const material_case& held) { return text != nullptr && *text == held.name; });
        return choice                       ? std::expected<double, Refusal>{static_cast<double>(choice->value)}
               : text == nullptr            ? (combined ? number(item, at) : number(item, at, parameter.scalar))
               : parameter.case_count == 0U ? unfit(item, at, ", no number")
                                            : refused(material_refusal_unknown, at, std::format("is {}, no choice of it. {}", shown(item), offered(*text, cases_of(parameter))));
    };
    const auto joined_bits = [&](const glz::generic::array_t& parts) {
        return data::outcomes::fold(std::views::indices(parts.size()), 0U, [&](std::uint32_t held, std::size_t index) {
            const auto at = indexed(place, index);
            return one(parts[index], at).and_then([&](double bits) { return chosen(parameter, bits, at).transform([&] { return held | static_cast<std::uint32_t>(bits); }); });
        }).transform([](std::uint32_t held) static { return static_cast<double>(held); });
    };
    const auto combination = [&] {
        const auto* const parts = value.get_if<glz::generic::array_t>();
        return (parts != nullptr ? joined_bits(*parts) : one(value, place)).and_then([&](double held) { return allowed(parameter, held, place).transform([held] { return held; }); });
    };
    return combined ? combination() : one(value, place);
}

auto lanes_of(const material_parameter& parameter, const glz::generic& value, std::uint32_t lanes, const std::string& place) -> std::expected<std::array<double, 4U>, Refusal> {
    const auto* const row = is_combined(parameter) ? nullptr : value.get_if<glz::generic::array_t>();
    std::array<double, 4U> made{};
    const auto lane = [&](std::uint32_t index) {
        return lane_of(parameter, row != nullptr ? (*row)[index] : value, row != nullptr ? indexed(place, index) : place).transform([&](double held) { made[index] = held; });
    };
    return row != nullptr && row->size() != lanes ? unfit(value, place, std::format(" and needs {} numbers", lanes)) : each(std::views::indices(lanes), lane).transform([&] { return made; });
}

template <typename Enum>
auto choosing(Enum& held [[clang::lifetimebound]]) {
    return [&held](const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
        const auto* const text = value.get_if<std::string>();
        const auto counted = [](double number) static -> std::optional<Enum> {
            constexpr auto cases = magic_enum::enum_values<Enum>();
            return data::outcomes::find(cases, [=](Enum one) { return std::is_eq(static_cast<double>(std::to_underlying(one)) <=> number); });
        };
        const auto found = text != nullptr ? case_of<Enum>(*text) : borrowed(value.get_if<double>()).and_then(counted);
        return found ? accepted().transform([&] { held = *found; })
                     : refused(material_refusal_unknown, place, std::format("is {}. {}", shown(value), offered(text != nullptr ? *text : std::string{}, case_names<Enum>())));
    };
}

auto write_name(std::string& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
    return write_text(held, value, place).and_then([&] { return value.is_null() || is_name(held) ? accepted() : unfit(value, place, ". A name has no dot or bracket and is not empty"); });
}

template <typename Entry>
auto change_list(std::vector<Entry>& held, const glz::generic::object_t& changes, const std::string& place, const std::string& inserted, std::size_t most, auto name, auto read, auto fresh)
    -> std::expected<void, Refusal> {
    return each(changes, [&](const auto& row) -> std::expected<void, Refusal> {
        const auto named = std::ranges::find(held, row.first, name);
        const auto index = named != held.end() ? std::optional{static_cast<std::size_t>(named - held.begin())} : index_of(row.first);
        const auto at = index ? indexed(place, *index) : joined(place, row.first);
        const bool inside = index && *index < held.size();
        const bool grows = index && *index <= held.size() && (*index == held.size() || inserted == at);
        const auto spot = held.begin() + static_cast<std::ptrdiff_t>(std::min(index.value_or(0U), held.size()));
        const auto add = [&] {
            auto entry = fresh();
            return read(entry, row.second, at, held.size()).transform([&] { held.insert(spot, std::move(entry)); });
        };
        return row.second.is_null() && inside ? accepted().transform([&] { held.erase(spot); })
               : grows && held.size() == most
                   ? refused(material_refusal_outside, at, std::format("is one more than the {} that fit", most), {0.0, static_cast<double>(most)}, static_cast<double>(held.size() + 1U))
               : grows  ? add()
               : inside ? read(*spot, row.second, at, *index)
                        : refused(material_refusal_absent, at, std::format("is no entry of {}. {}", held.size(), offered(row.first, listed_names(held, name))));
    });
}

auto name_rows(std::span<Record> rows, const std::string& place, bool infer = false) -> std::expected<void, Refusal> {
    const auto named = [](const Record& row) static { return !row.name.empty(); };
    std::unordered_multiset<std::string_view> names(std::from_range, rows | std::views::filter(named) | std::views::transform(&Record::name));
    const auto twice = std::ranges::find_if(rows, [&](const Record& row) { return named(row) && names.count(row.name) > 1U; });
    const auto assign = [&] {
        const auto available = [&](const Record& row) { return !named(row) && !row.base.empty() && !names.contains(row.base); };
        std::ranges::for_each(rows.first(infer ? rows.size() : 0UZ) | std::views::filter(available), [&](Record& row) {
            row.name = row.base;
            names.emplace(row.name);
        });
    };
    return twice == rows.end()
               ? accepted().transform(assign)
               : refused(material_refusal_repeated, indexed(place, static_cast<std::size_t>(twice - rows.begin())), std::format("is named {}, as another entry is", json_string(twice->name)));
}

template <typename Held>
auto restored(Held& held, std::optional<const Held&> usual, const std::string& place) -> std::expected<void, Refusal> {
    std::ranges::for_each(usual, [&](const Held& own) { held = own; });
    return usual ? accepted() : refused(material_refusal_absent, place, "stands on no preset to return to");
}

auto write_knots(Response& held, const material_parameter& parameter, std::uint32_t lanes, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
    const auto* const rows = value.get_if<glz::generic::array_t>();
    const auto* const changes = value.get_if<glz::generic::object_t>();
    const auto knot = [&](const glz::generic& item, const std::string& at) -> std::expected<Knot, Refusal> {
        const auto* const pair = item.get_if<glz::generic::array_t>();
        return pair == nullptr || pair->size() != 2U ? unfit(item, at, ". A knot is [value of the field, value of the control]")
                                                     : number(pair->front(), indexed(at, 0U), parameter_scalar_float32).and_then([&](double level) {
                                                           return lanes_of(parameter, pair->back(), lanes, indexed(at, 1U)).transform([&](const std::array<double, 4U>& taken) {
                                                               return Knot{.at = static_cast<float>(level), .value = taken};
                                                           });
                                                       });
    };
    const auto replaced = [&] {
        held.knots.clear();
        return each(std::views::indices(rows->size()), [&](std::size_t index) { return knot((*rows)[index], indexed(place, index)).transform([&](const Knot& made) { held.knots.push_back(made); }); });
    };
    const auto change = [&](Knot& into, const glz::generic& item, const std::string& at, std::size_t) { return knot(item, at).transform([&](const Knot& made) { into = made; }); };
    const auto unnamed = [](const Knot&) static { return std::string{}; };
    const auto outcome = value.is_null()                                      ? accepted().transform([&] { held.knots.clear(); })
                         : rows != nullptr && rows->size() > field_rows_limit ? excess_rows(place, rows->size())
                         : rows != nullptr                                    ? replaced()
                         : changes != nullptr ? change_list(held.knots, *changes, place, {}, std::size_t{field_rows_limit}, unnamed, change, [] static { return Knot{}; })
                                              : unfit(value, place, ", no list of knots");
    return outcome.and_then(
        [&] { return std::ranges::is_sorted(held.knots, {}, &Knot::at) ? accepted() : refused(material_refusal_unfit, place, "is out of order. Knots rise by the value of their field"); });
}

auto read_response(Response& held,
    const material_parameter& parameter,
    std::uint32_t lanes,
    const glz::generic::object_t& stated,
    const std::string& place,
    std::string_view whole,
    std::initializer_list<Object_member> extra = {}) -> std::expected<void, Refusal> {
    return read_object(stated,
        place,
        whole,
        {{.name = "knots", .read = [&](const glz::generic& value, const std::string& at) { return write_knots(held, parameter, lanes, value, at); }},
            {.name = "blend", .read = choosing(held.blend)},
            {.name = "measure", .read = choosing(held.measure)}},
        extra);
}

auto traced(const std::string& path, const std::string& place, std::size_t most = std::numeric_limits<std::uint32_t>::max()) -> std::expected<std::vector<field_waypoint>, Refusal> {
    const auto* const text = std::bit_cast<const std::uint8_t*>(path.data());
    const auto reading = field_path_read(text, path.size(), nullptr, 0U);
    const auto draw = [&] {
        std::vector<field_waypoint> rows(reading.count);
        field_path_read(text, path.size(), rows.data(), reading.count);
        return rows;
    };
    return reading.stopped != 0U
               ? refused(material_refusal_unfit, place, std::format("is no SVG path data from letter {} on, {}", reading.stopped, json_string(path.substr(reading.stopped - 1U, longest_offer))))
           : reading.count > most ? excess_rows(place, reading.count, most)
                                  : std::expected<std::vector<field_waypoint>, Refusal>{draw()};
}

auto waypoints(std::span<const field_waypoint> rows) -> glz::generic {
    const auto lanes = [](packed_float3 at) static { return glz::generic(glz::generic::array_t{glz::generic(double{at.x}), glz::generic(double{at.y}), glz::generic(double{at.z})}); };
    return json_array(rows, [&](const field_waypoint& row) {
        return json_object(glz::generic::object_t{},
            "position",
            lanes(row.position),
            "width",
            double{row.width},
            "facing",
            lanes(row.facing),
            "pressure",
            double{row.pressure},
            "from",
            static_cast<double>(row.from),
            "smoothness",
            double{row.smoothness});
    });
}

auto fitted(const glz::generic& value, const std::string& place, std::size_t most) -> std::expected<glz::generic, Refusal> {
    Scroll_drawing design{};
    const auto description = printed(value, 0UZ);
    const auto fault = glz::read_json(design, description);
    const auto contour = [](const std::string& svg, const std::string& at, const auto& draw) static {
        return traced(svg, at).and_then([&](const auto& rows) {
            const vector_path path{.verb_count = static_cast<std::uint32_t>(rows.size())};
            const auto verbs =
                rows | std::views::transform([](const field_waypoint& row) static { return row.from == field_none ? vector_verb_move : vector_verb_line; }) | std::ranges::to<std::vector>();
            const auto points = rows | std::views::transform([](const field_waypoint& row) static { return packed_float2{row.position.x, row.position.y}; }) | std::ranges::to<std::vector>();
            return draw(vector_paths{.paths = &path, .path_count = rows.empty() ? 0UZ : 1UZ, .verbs = verbs.data(), .verb_count = verbs.size(), .points = points.data(), .point_count = points.size()});
        });
    };
    const auto made = [&](const vector_paths& panel, const vector_paths& leaf) -> std::expected<glz::generic, Refusal> {
        constexpr vector_paths guide{};
        const auto write = [&](std::span<std::byte> room) { return vector_paths_scroll(&design.scroll, &panel, &guide, &leaf, leaf.path_count, nullptr, 0U, room.data(), room.size(), nullptr); };
        std::vector<std::byte> storage(write({}));
        const auto drawn = [&](const vector_paths* paths) {
            std::vector<field_waypoint> rows(paths->sample_count);
            std::ranges::for_each(borrowed(rows.begin(), rows.end()), [&](field_waypoint& first) { vector_scroll_waypoints(paths, design.unit, &first); });
            return waypoints(rows);
        };
        const auto* const paths = static_cast<const vector_paths*>(__builtin_assume_aligned(storage.data(), alignof(vector_paths)));
        return storage.size() < sizeof(vector_paths) || write(storage) != storage.size() ? refused(material_refusal_unfit, place, "cannot draw this scroll")
               : paths->sample_count > most                                              ? excess_rows(place, paths->sample_count, most)
                                                                                         : std::expected<glz::generic, Refusal>{drawn(paths)};
    };
    return fault ? refused(material_refusal_unfit, place, glz::format_error(fault, description)) : contour(design.region, place + ".region", [&](const vector_paths& panel) {
        return contour(design.leaf, place + ".leaf", [&](const vector_paths& leaf) { return made(panel, leaf); });
    });
}

auto spelled(const Definition& part, const glz::generic& value, const std::string& place, std::size_t most) -> std::optional<std::expected<glz::generic, Refusal>> {
    const auto* const path = part.name == glz::name_v<field_waypoint> ? value.get_if<std::string>() : nullptr;
    const auto* const rows = value.get_if<glz::generic::array_t>();
    const bool alone = rows != nullptr && !rows->empty() && part.parameters.size() == 1U;
    const bool drawn = alone && part.parameters.front().kind == material_parameter_kind_entry && std::ranges::all_of(*rows, &glz::generic::is_string);
    const auto entry = [&](glz::generic only) { return json_object(glz::generic::object_t{}, part.parameters.front().name, std::move(only)); };
    const auto expand = [&](auto chunks, const auto& read) -> std::expected<glz::generic, Refusal> {
        const auto count = static_cast<std::size_t>(std::ranges::distance(chunks));
        return count > most ? excess_rows(place, count, most)
                            : std::expected<glz::generic, Refusal>{std::in_place, chunks | std::views::transform(read) | std::views::transform(entry) | std::ranges::to<glz::generic::array_t>()};
    };
    const auto letters = [](const glz::generic& row) static {
        return row.get_string() | std::views::chunk_by([](char, char after) static { return (std::bit_cast<std::uint8_t>(after) & 0xC0U) == 0x80U; });
    };
    const auto letter = [](const auto& text) static { return glz::generic(text | std::ranges::to<std::string>()); };
    const auto numbers = [&] {
        const auto size = std::max(std::size_t{part.parameters.front().lanes}, 1UZ) * std::max(std::size_t{part.parameters.front().count}, 1UZ);
        return expand(std::views::indices(rows->size()) | std::views::stride(static_cast<std::ptrdiff_t>(size)), [&](std::size_t first) {
            const auto held = std::span{*rows}.subspan(first, std::min(size, rows->size() - first));
            return size == 1UZ ? held.front() : glz::generic(held | std::ranges::to<glz::generic::array_t>());
        });
    };
    return part.name == glz::name_v<field_waypoint> && member(value, "scroll") ? std::optional{fitted(value, place, most)}
           : path != nullptr                                                   ? std::optional{traced(*path, place, most).transform(waypoints)}
           : drawn                                                             ? std::optional{expand(*rows | std::views::transform(letters) | std::views::join, letter)}
           : alone && std::ranges::all_of(*rows, &glz::generic::is_number)     ? std::optional{numbers()}
                                                                               : std::nullopt;
}

auto standing_on(const Catalog& catalog, const Record& record, const std::optional<const Record&>& inherited [[clang::lifetimebound]]) -> std::optional<const Record&> {
    const bool own = !record.base.empty() && !(inherited && inherited->base == record.base);
    return own ? preset_record(catalog, *record.definition, record.base).or_else([&] { return inherited; }) : inherited;
}

struct Record_decoder {
    Decoder decoder;
    bool listed{};

    auto source(Source& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
        const auto* const name = value.get_if<std::string>();
        const auto named = [&] {
            held = {.name = *name};
            return name->empty() || is_name(*name) ? accepted() : unfit(value, place, ", no name of a field");
        };
        const bool fresh = listed || member(value, "stage").has_value();
        const auto placed = [&] {
            const Decoder inner{.catalog = decoder.catalog, .inserted = decoder.inserted, .fields_only = true};
            auto own = fresh ? Step{} : held.own.front();
            const auto preset = [&] {
                return inner.step(own, json_object(glz::generic::object_t{}, "stage", text_in(value, "stage")), place).and_then([&] { return look(own.record, value, {}, place); });
            };
            return (listed ? preset() : inner.step(own, value, place)).transform([&] {
                held = {};
                held.own.push_back(std::move(own));
            });
        };
        return name != nullptr                                                 ? named()
               : listed || (value.is_object() && (fresh || !held.own.empty())) ? placed()
               : value.is_object() && !held.name.empty() ? refused(material_refusal_unfit, place, std::format("follows {}, which is changed at fields.{}", json_string(held.name), held.name))
                                                         : unfit(value, place, ". A field is its name or an object with a stage");
    }

    auto follow(Control& held, const material_parameter& parameter, const glz::generic::object_t& stated, const std::string& place, std::uint32_t first, std::uint32_t lanes) const
        -> std::expected<void, Refusal> {
        const auto known = std::ranges::find_if(held.followers, [&](const Follower& follower) { return follower.first == first && follower.lanes == lanes; });
        auto next = known != held.followers.end() ? *known : Follower{.lane = lanes > 1U ? field_lane_each : field_lane_x, .first = first, .lanes = lanes};
        auto numbers = held.lanes;
        bool ended = false;
        const auto drive = [&](const glz::generic& value, const std::string& at) {
            ended = value.is_null();
            next.follows = next.follows || (!ended && !stated.contains("follows"));
            return ended ? accepted() : source(next.source, value, at);
        };
        const auto hold = [&](const glz::generic& value, const std::string& at) {
            return lanes_of(parameter, value, lanes, at).and_then([&](const std::array<double, 4U>& kept) {
                return each(std::views::indices(lanes),
                    [&](std::uint32_t lane) { return allowed(parameter, kept[lane], lanes > 1U ? indexed(at, lane) : at).transform([&] { numbers[first + lane] = kept[lane]; }); });
            });
        };
        const auto turn = [&](const glz::generic& value, const std::string& at) -> std::expected<void, Refusal> {
            const auto* const on = value.get_if<bool>();
            next.follows = on != nullptr ? *on : next.follows;
            return on != nullptr ? accepted() : unfit(value, at, ", neither true nor false");
        };
        return read_response(next.response,
            parameter,
            lanes,
            stated,
            place,
            "a control",
            {{.name = "field", .read = drive},
                {.name = "lane", .read = choosing(next.lane)},
                {.name = "reach", .read = choosing(next.reach)},
                {.name = "value", .read = hold},
                {.name = "follows", .read = turn}})
            .and_then([&] -> std::expected<void, Refusal> {
                const bool sourced = !is_blank(next.source);
                const bool only_number = std::ranges::all_of(stated, [](const auto& row) static { return row.first == "value" || row.first == "follows"; });
                const auto keep = [&] {
                    std::erase_if(held.followers, [&](const Follower& follower) { return overlaps(follower, first, lanes); });
                    held.followers.insert(held.followers.end(), sourced && !ended ? 1U : 0U, next);
                    std::ranges::sort(held.followers, {}, &Follower::first);
                    held.lanes = numbers;
                    std::ranges::for_each(
                        held.lanes | std::views::drop(first) | std::views::take(sourced && !stated.contains("value") ? lanes : 0U), [&](double& lane) { lane = nearest(parameter, lane); });
                    return accepted();
                };
                return sourced || ended || only_number ? keep() : refused(material_refusal_unfit, place, "names no field to follow");
            });
    }

    auto control(Control& held, const material_parameter& parameter, const glz::generic& value, const std::string& place, std::optional<const Control&> standing) const
        -> std::expected<void, Refusal> {
        const auto* const text = value.get_if<std::string>();
        const auto* const row = is_combined(parameter) ? nullptr : value.get_if<glz::generic::array_t>();
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto driven = [](const glz::generic& field) static { return std::move(json_object(glz::generic::object_t{}, "field", field).get_object()); };
        const auto fixed = [&](std::uint32_t lane, const glz::generic& item, const std::string& at) {
            return lane_of(parameter, item, at).transform([&](double number) {
                std::erase_if(held.followers, [&](const Follower& follower) { return overlaps(follower, lane, 1U); });
                held.lanes[lane] = number;
                held.name.clear();
            });
        };
        const auto resumable = [&](const glz::generic& item, const std::string& at, std::uint32_t first, std::uint32_t lanes) {
            const bool resumes = as<bool>(member(item, "follows")).value_or(false) && !member(item, "field");
            const bool stands = std::ranges::any_of(held.followers, [&](const Follower& follower) { return follower.first == first && follower.lanes == lanes; });
            return !resumes || stands ? accepted() : refused(material_refusal_absent, at, "holds no field to follow again");
        };
        const auto returned = [&](std::uint32_t lane, const std::string& at) {
            Control usual{};
            return restored(usual, standing, at).transform([&] {
                const auto drives = [&](const Follower& follower) { return overlaps(follower, lane, 1U); };
                split(usual, lane);
                std::erase_if(held.followers, drives);
                held.followers.append_range(usual.followers | std::views::filter(drives));
                std::ranges::sort(held.followers, {}, &Follower::first);
                held.lanes[lane] = usual.lanes[lane];
                held.name = usual.name;
            });
        };
        const auto lane = [&](std::optional<std::size_t> index, const glz::generic& item, const std::string& at) -> std::expected<void, Refusal> {
            const auto place_in = static_cast<std::uint32_t>(index.value_or(0U));
            const auto inside = [&] {
                split(held, place_in);
                return item.is_object()                                 ? follow(held, parameter, item.get_object(), at, place_in, 1U)
                       : item.is_string() && parameter.case_count == 0U ? follow(held, parameter, driven(item), at, place_in, 1U)
                       : item.is_null()                                 ? returned(place_in, at)
                                                                        : fixed(place_in, item, at);
            };
            return index && *index < parameter.lanes ? resumable(item, at, place_in, 1U).and_then(inside) : refused(material_refusal_absent, at, std::format("is no lane of {}", parameter.lanes));
        };
        const auto name = [&] { return accepted().transform([&] { held = {.name = *text}; }); };
        const bool names = std::ranges::contains(name_kinds, parameter.kind);
        const auto supplied = member(value, "value");
        const bool lanes_changed = object != nullptr && !object->empty() && object->begin()->first.starts_with('[');
        const bool complete = row != nullptr && (row->size() == parameter.lanes || (parameter.kind == material_parameter_kind_color && row->size() + 1U == parameter.lanes));
        return value.is_null()                                                     ? restored(held, standing, place)
               : names && text != nullptr                                          ? name()
               : names && object != nullptr && supplied && !member(value, "field") ? control(held, parameter, *supplied, place, standing)
               : names && object != nullptr                                        ? refused(material_refusal_unfit, place, "names something and follows no field")
               : lanes_changed                                                     ? each(*object, [&](const auto& item) { return lane(index_of(item.first), item.second, joined(place, item.first)); })
               : object != nullptr                             ? resumable(value, place, 0U, parameter.lanes).and_then([&] { return follow(held, parameter, *object, place, 0U, parameter.lanes); })
               : text != nullptr && parameter.case_count == 0U ? follow(held, parameter, driven(value), place, 0U, parameter.lanes)
               : complete && parameter.lanes > 1U              ? each(std::views::indices(row->size()), [&](std::size_t index) { return lane(index, (*row)[index], indexed(place, index)); })
               : row != nullptr                                ? unfit(value, place, std::format(" and needs {} numbers", parameter.lanes))
                                                               : each(std::views::indices(parameter.lanes), [&](std::uint32_t index) { return fixed(index, value, place); });
    }

    auto controls(std::vector<Control>& held, const material_parameter& parameter, const glz::generic& value, const std::string& place, std::optional<const std::vector<Control>&> standing) const
        -> std::expected<void, Refusal> {
        const auto* const row = value.get_if<glz::generic::array_t>();
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto element = [&](std::optional<std::size_t> index, const glz::generic& item, const std::string& at) {
            return index && *index < held.size()
                       ? control(held[*index], parameter, item, at, standing.transform([&](const std::vector<Control>& rows [[clang::lifetimebound]]) -> const Control& { return rows[*index]; }))
                       : refused(material_refusal_absent, at, std::format("is no entry of {}", held.size()));
        };
        const auto first = [&] { return standing.transform([](const std::vector<Control>& rows [[clang::lifetimebound]]) static -> const Control& { return rows.front(); }); };
        const auto replaced = [&] {
            held.assign(held.size(), Control{});
            return each(std::views::indices(row->size()), [&](std::size_t index) { return element(index, (*row)[index], indexed(place, index)); });
        };
        return parameter.count == 0U ? control(held.front(), parameter, value, place, first())
               : value.is_null()     ? restored(held, standing, place)
               : row != nullptr      ? replaced()
               : object != nullptr   ? each(*object, [&](const auto& item) { return element(index_of(item.first), item.second, joined(place, item.first)); })
                                     : unfit(value, place, std::format(", no list of {}", held.size()));
    }

    static auto picture(Picture& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto file = [&](const glz::generic& stated, const std::string& at) { return write_text(held.path, stated, at); };
        const auto layer = [&](const glz::generic& stated, const std::string& at) { return write_text(held.layer, stated, at); };
        const auto page = [&](const glz::generic& stated, const std::string& at) {
            const auto* const index = stated.get_if<double>();
            const bool fits_page = index != nullptr && *index >= 0.0 && *index <= double{std::numeric_limits<std::int32_t>::max()} && std::is_eq(std::trunc(*index) <=> *index);
            return fits_page ? accepted().transform([&] { held.page = static_cast<std::uint32_t>(*index); }) : unfit(stated, at, ", no page number");
        };
        return object != nullptr ? read_object(*object,
                                       place,
                                       "a picture",
                                       {{.name = "path", .read = file}, {.name = "page", .read = page}, {.name = "layer", .read = layer}, {.name = "content", .read = choosing(held.content)}})
                                 : file(value, place);
    }

    static auto answer(Response& held, const material_parameter& parameter, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto lanes = std::max(1U, parameter.lanes);
        return object != nullptr ? read_response(held, parameter, lanes, *object, place, "a response") : write_knots(held, parameter, lanes, value, place);
    }

    auto guide(Guide& held, const material_parameter& parameter, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto lanes = std::max(1U, parameter.lanes);
        const material_parameter sized{.name = "extent", .least = 0.0, .most = std::numeric_limits<double>::infinity(), .lanes = 2U};
        const auto extent = [&](const glz::generic& item, const std::string& at) {
            return lanes_of(sized, item, 2U, at).transform([&](const std::array<double, 4U>& sides) { held.extent = {sides[0], sides[1]}; });
        };
        const auto drive = [&](const glz::generic& item, const std::string& at) { return item.is_null() ? accepted().transform([&] { held.source = {}; }) : source(held.source, item, at); };
        const auto constant = [&] { return lanes_of(parameter, value, lanes, place).transform([&](const std::array<double, 4U>& kept) { held = {.response = {.knots = {{.value = kept}}}}; }); };
        return object != nullptr   ? read_response(held.response,
                                         parameter,
                                         lanes,
                                         *object,
                                         place,
                                         "a guide",
                                         {{.name = "field", .read = drive}, {.name = "lane", .read = choosing(held.lane)}, {.name = "extent", .read = extent}})
               : value.is_string() ? drive(value, place)
                                   : constant();
    }

    auto slot(std::variant<Picture, Guide, Response, Source>& held, const material_parameter& parameter, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
        return held.visit(Overloaded{
            [&](Picture& own) { return picture(own, value, place); },
            [&](Guide& own) { return guide(own, parameter, value, place); },
            [&](Response& own) { return answer(own, parameter, value, place); },
            [&](Source& own) { return source(own, value, place); }
        });
    }

    auto entries(Value& owner, const material_parameter& parameter, const Definition& part, const glz::generic& stated, const std::string& place, std::optional<const Value&> standing) const
        -> std::expected<void, Refusal> {
        const auto most = parameter.count > 0U ? std::size_t{parameter.count} : std::size_t{field_rows_limit};
        const auto drawing = spelled(part, stated, place, most);
        const glz::generic& value = drawing && *drawing ? **drawing : stated;
        auto& held = owner.records;
        const auto* const row = value.get_if<glz::generic::array_t>();
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto stands = [&](const Record& entry, std::size_t index) {
            return standing.and_then([&](const Value& usual [[clang::lifetimebound]]) { return entry_of(usual.records, entry, index); });
        };
        const auto replaced = [&] {
            const auto before = std::exchange(held, {});
            held.reserve(row->size());
            return each(std::views::indices(row->size()), [&](std::size_t index) {
                const auto& item = (*row)[index];
                const auto name = text_in(item, "name");
                const auto same = name.empty() ? before.end() : std::ranges::find(before, name, &Record::name);
                const auto at = indexed(place, index);
                auto entry = same != before.end() ? *same : blank(part);
                return record(entry, item, at, stands(entry, index)).transform([&] { held.push_back(std::move(entry)); });
            });
        };
        const auto read = [&](Record& entry, const glz::generic& item, const std::string& at, std::size_t index) {
            return record(entry, item, at, index < held.size() ? stands(entry, index) : std::nullopt);
        };
        const auto change = [&] {
            const auto before = listed_names(held, &Record::name);
            return change_list(held, *object, place, decoder.inserted, most, &Record::name, read, [&] { return blank(part); }).transform([&] {
                owner.stated = owner.stated || !std::ranges::equal(before, held, {}, {}, &Record::name);
            });
        };
        const auto borrowed_title = [](const material_parameter& title) static { return is_title(title) && (title.flags & material_parameter_flags_own) == 0U; };
        const bool named = decoder.catalog.get().lists.contains(parameter.name) || std::ranges::any_of(part.parameters, borrowed_title);
        const auto outcome = drawing && !*drawing                   ? std::expected<void, Refusal>{std::unexpected{drawing->error()}}
                             : value.is_null()                      ? restored(held, standing.transform(&Value::records), place)
                             : row != nullptr && row->size() > most ? excess_rows(place, row->size(), most)
                             : row != nullptr                       ? replaced()
                             : object != nullptr                    ? change()
                                                                    : unfit(value, place, std::format(", no list of {}", part.name));
        return outcome.and_then([&] { return name_rows(held, place, named); });
    }

    auto value(Record& owner, std::size_t index, const glz::generic& stated, const std::string& place, std::optional<const Record&> standing) const -> std::expected<void, Refusal> {
        const auto& parameter = owner.definition->parameters[index];
        const auto* const part = owner.definition->parts[index];
        auto& held = owner.values[index];
        const auto usual = standing.transform([&](const Record& own [[clang::lifetimebound]]) -> const Value& { return own.values[index]; });
        const auto inner = [&] { return usual.transform([](const Value& own [[clang::lifetimebound]]) static -> const Record& { return own.records.front(); }); };
        const auto restore = [&] { return accepted().transform([&] { held.slot = usual.and_then(&Value::slot).or_else([&] { return slot_of(parameter.kind); }); }); };
        const auto filled = [&] { return stated.is_null() ? restore() : slot(*held.slot, parameter, stated, place); };
        const auto outcome = held.slot            ? filled()
                             : part == nullptr    ? controls(held.controls, parameter, stated, place, usual.transform(&Value::controls))
                             : is_list(parameter) ? entries(held, parameter, *part, stated, place, usual)
                                                  : record(held.records.front(), stated, place, inner());
        return outcome.transform([&] { held.stated = part != nullptr && stated.is_object() ? held.stated : !stated.is_null(); });
    }

    auto record(Record& into, const glz::generic& stated, const std::string& place, std::optional<const Record&> standing, std::span<const std::string_view> reserved = {}) const
        -> std::expected<void, Refusal> {
        const auto read = [&](const Definition& definition) {
            const bool reset = reserved.empty() && text_in(stated, "stage") == definition.name;
            auto held = reset ? blank(definition) : std::exchange(into, {});
            const bool untouched = is_blank(held);
            const glz::generic::object_t none{};
            const auto* const object = stated.is_string() ? &none : stated.get_if<glz::generic::object_t>();
            const auto preset = stated.is_string() ? std::optional<const glz::generic&>{stated} : member(stated, "base");
            const auto stand = [&] -> std::expected<void, Refusal> {
                const auto* const name = preset ? preset->get_if<std::string>() : nullptr;
                const auto found = name != nullptr ? preset_record(decoder.catalog, definition, *name) : std::nullopt;
                const auto alike = borrowed(name != nullptr && standing && standing->base == *name ? &*standing : nullptr);
                const auto lay = [&] {
                    auto kept = std::exchange(held.name, {});
                    held = *found;
                    held.name = std::move(kept);
                    std::ranges::for_each(alike, [&](const Record& usual) { state_changes(held, usual); });
                    return accepted();
                };
                const auto based = [&](std::string_view base) { return accepted().transform([&] { held.base = base; }); };
                return !preset                                                   ? accepted()
                       : preset->is_null() || (name != nullptr && name->empty()) ? based({})
                       : found                                                   ? lay()
                                                                                 : refused(material_refusal_unknown,
                                                                                       joined(place, "base"),
                                                                                       std::format("is {}, no preset of {}. {}",
                                                                                           shown(*preset),
                                                                                           definition.name,
                                                                                           offered(name != nullptr ? *name : std::string{}, listed_names(definition.presets, &material_preset::name))));
            };
            const auto change = [&] -> std::expected<void, Refusal> {
                auto controls = *object | std::views::filter([&](const auto& row) { return !std::ranges::contains(reserved, row.first); });
                const auto stands = standing_on(decoder.catalog, held, standing);
                const bool entry = definition.role == material_role_part;
                const auto key = [&](const auto& row) -> std::expected<void, Refusal> {
                    const auto at = joined(place, row.first);
                    const auto index = definition.index(row.first);
                    const auto kind = [&] { return reset ? accepted() : refused(material_refusal_unfit, place, std::format("holds a {}, and {} was written", definition.name, shown(row.second))); };
                    return row.first == "base" || row.first == "stated"          ? accepted()
                           : row.first == "stage"                                ? kind()
                           : row.first == "name"                                 ? (entry ? write_text : write_name)(held.name, row.second, at)
                           : row.first == "source"                               ? write_text(held.source, row.second, at)
                           : index && is_supplied(definition.parameters[*index]) ? refused(material_refusal_unfit, at, "is filled by the operation and takes no value")
                           : index ? value(held, *index, row.second, at, stands)
                                   : refused(material_refusal_unknown,
                                         at,
                                         std::format("is no control of {}. {}", definition.name, offered(row.first, listed_names(definition.parameters, &material_parameter::name))));
                };
                const auto finish = [&] {
                    const bool fresh = untouched && held.base.empty() && !controls.empty();
                    return fresh ? accepted().transform([&] { settle(held); }) : accepted();
                };
                const auto state = [&] {
                    const auto place_of = [](const glz::generic& item) static {
                        const auto* const text = item.get_if<std::string>();
                        return text != nullptr ? *text : std::string{};
                    };
                    std::ranges::for_each(as<glz::generic::array_t>(member(stated, "stated")), [&](const glz::generic::array_t& rows) { state_only(held, listed_names(rows, place_of)); });
                };
                return each(controls, key).and_then(finish).transform(state);
            };
            const auto restore = [&] {
                auto name = held.name;
                return restored(held, standing, place).transform([&] { held.name = std::move(name); });
            };
            return (stated.is_null()    ? restore()
                    : object == nullptr ? unfit(stated, place, std::format(", neither a preset of {} nor its controls", definition.name))
                                        : stand().and_then(change))
                .transform([&] { into = std::move(held); });
        };
        return into.definition != nullptr ? read(*into.definition) : refused(material_refusal_absent, place, "has no stage definition");
    }

    auto look(Record& into, const glz::generic& row, const std::string& path, const std::string& place) const -> std::expected<void, Refusal> {
        const auto stated = [&](std::string_view group, const std::string& at) {
            return member(row, group).and_then([&](const glz::generic& held [[clang::lifetimebound]]) { return member(held, at); });
        };
        const auto told = [&](std::string_view group, const std::string& at) { return as<std::string>(stated(group, at)).value_or(std::string{}); };
        const auto rows_at = [&](std::string_view group, const std::string& at) {
            return member(row, group).transform([&](const glz::generic& held [[clang::lifetimebound]]) { return rows_in(held, at); }).value_or(std::span<const glz::generic>{});
        };
        const auto read = [&](const auto& item) -> std::expected<void, Refusal> {
            const auto& [index, held] = item;
            const auto& parameter = into.definition->parameters[index];
            const auto* const part = into.definition->parts[index];
            const auto at = joined(path, parameter.name);
            const auto spot = joined(place, parameter.name);
            const auto entry = [&](const std::string& whole, std::size_t number) { return is_list(parameter) ? indexed(whole, number) : whole; };
            const auto slotted = [&] {
                const auto drives = stated("follows", at);
                const auto whole = drives.or_else([&] { return stated("responses", at); }).or_else([&] { return stated("pictures", at); });
                const auto own =
                    parameter.kind == material_parameter_kind_field ? drives.and_then([](const glz::generic& driver [[clang::lifetimebound]]) static { return member(driver, "field"); }) : whole;
                return own ? slot(*held.slot, parameter, *own, spot) : accepted();
            };
            const auto records = [&] -> std::expected<void, Refusal> {
                const bool lists = parameter.kind == material_parameter_kind_rows;
                const auto rows = rows_at("rows", at);
                const auto count = lists ? rows.size() : std::size_t{std::max(1U, parameter.count)};
                const auto one = [&](std::size_t number) {
                    const auto inside = lists ? std::string{} : entry(at, number);
                    auto inner = blank(*part);
                    inner.name = lists ? std::string{text_in(rows[number], "name")} : told("names", inside);
                    return look(inner, lists ? rows[number] : row, inside, entry(spot, number)).transform([&] { return std::move(inner); });
                };
                return lists && count > field_rows_limit ? excess_rows(spot, count) : data::outcomes::traverse(std::views::indices(count), one).and_then([&](std::vector<Record> all) {
                    held.records = std::move(all);
                    return name_rows(held.records, spot);
                });
            };
            const auto controls = [&] {
                const auto together = rows_at("values", at);
                return each(numbered(held.controls), [&](const auto& line) {
                    const auto& [number, one] = line;
                    const auto inside = entry(at, number);
                    const auto there = entry(spot, number);
                    const auto own = rows_at("values", inside);
                    const auto first = std::min(number * parameter.lanes, together.size());
                    const auto numbers = own.empty() ? together.subspan(first, std::min(std::size_t{parameter.lanes}, together.size() - first)) : own;
                    const auto whole = as<glz::generic::object_t>(stated("follows", inside));
                    const auto fixed = [&](std::size_t lane) {
                        return lane_of(parameter, numbers[lane], parameter.lanes > 1U ? indexed(there, lane) : there).transform([&](double value) { one.lanes[lane] = value; });
                    };
                    const auto turned = [&](std::uint32_t lane) {
                        const auto drives = as<glz::generic::object_t>(stated("follows", indexed(inside, lane)));
                        return drives ? follow(one, parameter, *drives, indexed(there, lane), lane, 1U) : accepted();
                    };
                    one.name = told("names", inside);
                    return each(std::views::indices(one.name.empty() ? std::min(numbers.size(), std::size_t{parameter.lanes}) : 0UZ), fixed)
                        .and_then([&] { return whole ? follow(one, parameter, *whole, there, 0U, parameter.lanes) : accepted(); })
                        .and_then([&] { return each(std::views::indices(parameter.lanes > 1U ? parameter.lanes : 0U), turned); })
                        .transform([&] { held.stated = held.stated || !is_blank(one); });
                });
            };
            return is_supplied(parameter) ? accepted() : held.slot ? slotted() : part != nullptr ? records() : controls();
        };
        into.base = told("bases", path);
        return each(numbered(into.values), read).and_then([&] { return is_blank(into) ? accepted() : accepted().transform([&] { settle(into); }); });
    }
};

// --- [BYTES]

auto drawn(const material_parameter& parameter, double value, std::uint32_t seed) -> double {
    return seed != 0U && (parameter.flags & material_parameter_flags_seed) != 0U ? static_cast<double>(static_cast<std::uint32_t>(value) ^ shading_mixed_word(seed)) : value;
}

struct Writer {
    std::reference_wrapper<const Numbering> numbering;
    std::string root{};
    bool limited{true};
    Record_bytes made{};
    std::vector<Entry> words{};
    std::map<std::string, Control> nested{};

    auto local(const std::string& place) const -> std::string { return place.substr(root.empty() ? 0U : root.size() + 1U); }

    auto tell(const std::string& place, const std::string& word) -> void { words.push_back({.place = local(place), .name = word}); }

    auto laid(const Response& response, const material_parameter& parameter, std::uint32_t lanes, const std::string& place) -> std::expected<Laid_response, Refusal> {
        const bool combined = is_combined(parameter);
        const auto within = [&](std::size_t index) {
            const auto row = static_cast<std::uint32_t>(index + 1U);
            const auto at = indexed(indexed(place, index), 1U);
            return each(std::views::indices(limited || combined ? lanes : 0U), [&](std::uint32_t lane) {
                const auto value = response.knots[index].value[lane];
                const auto spot = lanes > 1U ? indexed(at, lane) : at;
                const bool exact = !combined || std::is_eq(stored(parameter_scalar_float32, value) <=> value);
                return allowed(parameter, value, spot, row).and_then([&] {
                    return exact ? accepted() : refused(material_refusal_outside, spot, std::format("is {}, more bits than a knot holds", printed_number(value)), limits_of(parameter), value, row);
                });
            });
        };
        const auto list = [&] {
            const auto rows = std::span{made.lists.emplace_back(response.knots.size() * sizeof(field_knot))};
            std::ranges::for_each(std::views::indices(response.knots.size()), [&](std::size_t index) {
                const auto& knot = response.knots[index];
                const auto lane = [&](std::size_t number) { return number < lanes ? static_cast<float>(knot.value[number]) : 0.0F; };
                put(rows.subspan(index * sizeof(field_knot)), field_knot{.at = knot.at, .value = {lane(0U), lane(1U), lane(2U), lane(3U)}});
            });
            return made.lists.size();
        };
        const auto lay = [&] {
            return Laid_response{
                .response = {.knots = {.first = nullptr, .count = static_cast<std::uint32_t>(response.knots.size()), .offset = 0U}, .blend = response.blend, .measure = response.measure},
                .list = response.knots.empty() ? 0UZ : list(),
            };
        };
        return each(std::views::indices(response.knots.size()), within).transform(lay);
    }

    auto answer(const Response& response, const material_parameter& parameter, const std::string& place, const Address& at) -> std::expected<void, Refusal> {
        return laid(response, parameter, std::max(1U, parameter.lanes), place).transform([&](const Laid_response& held) {
            put(made.at(at), held.response);
            made.links.insert(made.links.end(), held.list != 0U ? 1U : 0U, List_link{.at = at, .target = held.list});
        });
    }

    auto control(const Control& held, const material_parameter& parameter, const std::string& place, const Address& at, const Row& row, const Scope& scope) -> std::expected<void, Refusal> {
        const auto word = parameter_scalar_size(parameter.scalar);
        const bool combined = is_combined(parameter);
        const bool deep = at.list != 0U && row.list == 0U;
        const auto bytes_at = [&](std::uint32_t lane) { return made.at({.list = at.list, .offset = at.offset + std::size_t{lane} * word}); };
        const auto write = [&](std::uint32_t lane, double value) { with_scalar(parameter.scalar, [&]<typename Number> { put(bytes_at(lane), static_cast<Number>(value)); }); };
        const auto named = [&] -> std::expected<void, Refusal> {
            const auto counted = [&](const std::vector<Record>& rows) -> std::expected<std::uint32_t, Refusal> {
                const auto found = std::ranges::find(rows, held.name, &Record::name);
                return found != rows.end() ? std::expected<std::uint32_t, Refusal>{static_cast<std::uint32_t>(found - rows.begin() + 1)}
                                           : refused(material_refusal_unknown,
                                                 place,
                                                 std::format("is {}, no entry of {}. {}", json_string(held.name), parameter.part, offered(held.name, listed_names(rows, &Record::name))));
            };
            const auto told = [&] -> std::expected<std::uint32_t, Refusal> {
                tell(place, held.name);
                return parameter.kind == material_parameter_kind_word ? word_number(held.name) : 0U;
            };
            const auto rows = parameter.kind == material_parameter_kind_entry ? scope.rows(text_of(parameter.part)) : std::nullopt;
            auto number = parameter.kind == material_parameter_kind_surface ? numbering.get().surface(held.name, place)
                          : is_title(parameter)                             ? std::expected<std::uint32_t, Refusal>{word_number(held.name)}
                          : rows                                            ? counted(*rows)
                                                                            : told();
            return (limited ? std::move(number) : std::expected<std::uint32_t, Refusal>{number.value_or(0U)}).transform([&](std::uint32_t found) { write(0U, found); });
        };
        const auto lane = [&](std::uint32_t index) {
            return (limited || combined ? allowed(parameter, held.lanes[index], parameter.lanes > 1U ? indexed(place, index) : place, row.list != 0U ? row.index + 1U : 0U) : accepted())
                .transform([&] { write(index, drawn(parameter, held.lanes[index], numbering.get().seed)); });
        };
        const auto followed = [&](const Follower& follower) -> std::expected<std::uint32_t, Refusal> {
            const auto spot = parameter.lanes == follower.lanes ? place : indexed(place, follower.first);
            const auto field = joined(spot, "field");
            const auto offset = at.offset - row.start + std::size_t{follower.first} * word;
            const bool once = (parameter.flags & (material_parameter_flags_piece | material_parameter_flags_surface)) != 0U;
            const bool whole = follower.reach == field_reach_surface || (once && ((parameter.flags | row.flags) & material_parameter_flags_surface) != 0U);
            const auto reach = whole ? field_reach_surface : once ? field_reach_piece : follower.reach;
            const auto fitting = [&](std::uint32_t number) -> std::expected<std::uint32_t, Refusal> {
                const auto& laid = numbering.get().fields.get();
                const auto reads = reads_of(laid, number);
                const auto refuse = [&](std::string_view needs, std::uint32_t reader, std::string_view reading) {
                    return refused(material_refusal_unfit, spot, std::format("{}, and {} reads {}", needs, laid[reader - 1U].place, reading));
                };
                const auto measure = follower.response.measure;
                return number == 0U ? refused(material_refusal_absent, field, "names no field to follow")
                       : at.list != 0U && varies(laid, number)
                           ? refused(material_refusal_unfit, field, "varies over the surface. One list serves the whole surface, so its controls follow what is the same all over")
                       : whole && reads.reader != 0U                         ? refuse("takes one number for the whole surface", reads.reader, "the surface or its pieces")
                       : reach == field_reach_piece && reads.uneven != 0U    ? refuse("takes one number for a whole piece", reads.uneven, "what changes inside one. Follow the field that formed it")
                       : measure == field_measure_piece                      ? refused(material_refusal_unfit, spot, "has a knot at a share of the pieces, which no bake counts yet")
                       : measure == field_measure_area && reads.reader != 0U ? refuse("has a knot at a share of the surface, measured before there is one", reads.reader, "the surface or its pieces")
                                                                             : std::expected<std::uint32_t, Refusal>{number};
            };
            const auto [least, most] = limits_of(parameter);
            const auto answers = combined ? combined_limits(parameter, std::numeric_limits<float>::digits) : std::nullopt;
            const bool fixed = combined && std::is_eq(least <=> most);
            const auto bounds = [&] {
                const auto high = static_cast<float>(most);
                const auto exact = answers.value_or(std::array<std::uint32_t, 2U>{});
                return combined ? std::array{static_cast<float>(exact.front()), static_cast<float>(exact.back())}
                                : std::array{static_cast<float>(least), double{high} > most ? std::nextafter(high, 0.0F) : high};
            }();
            const auto keep = [&](std::uint32_t number) {
                return laid(follower.response, parameter, follower.lanes, joined(spot, "knots")).and_then([&](const Laid_response& answer) {
                    field_control control{
                        .response = answer.response,
                        .field = number,
                        .lane = follower.lane,
                        .reach = reach,
                        .lanes = static_cast<std::uint16_t>(follower.lanes),
                        .offset = static_cast<std::uint32_t>(offset),
                        .mask = answers ? combined_mask(parameter) : 0U,
                        .scalar = parameter.scalar,
                        .rows = row.list,
                        .row = row.index,
                        .least = bounds.front(),
                        .most = bounds.back(),
                    };
                    const auto settle_row = [&] {
                        const void* const knots = answer.list == 0U ? nullptr : made.lists[answer.list - 1U].data();
                        control.response.knots.first = static_cast<const field_knot*>(knots);
                        return settled(numbering.get().fields.get(), control, made.lists[at.list - 1U]).transform_error([](scheduling::Failure error) static { return Refusal{std::move(error)}; });
                    };
                    const auto attach = [&] {
                        made.fixed.insert(made.fixed.end(), fixed && follower.follows ? 1U : 0U, made.controls.size());
                        (follower.follows ? made.control_lists : made.held_lists).push_back(answer.list);
                        (follower.follows ? made.controls : made.held).push_back(control);
                        return accepted();
                    };
                    const bool answerless = combined && follower.follows && !fixed && !answers;
                    return (answerless                   ? refused(material_refusal_unfit, spot, std::format("follows a field, and no choice from {} to {} is a number one can answer", least, most))
                            : !deep                      ? attach()
                            : follower.follows && !fixed ? settle_row()
                                                         : accepted())
                        .transform([number] { return number; });
                });
            };
            return numbering.get().field(follower.source, field).and_then(fitting).and_then(keep);
        };
        const auto follow = [&] {
            Control kept{};
            std::ranges::transform(std::views::indices(parameter.lanes), kept.lanes.begin(), [&](std::uint32_t index) { return number_at(bytes_at(index), parameter.scalar); });
            return each(held.followers, [&](const Follower& follower) {
                return followed(follower).transform([&](std::uint32_t number) { kept.followers.emplace_back(follower).source = {.name = indexed({}, number - 1U)}; });
            }).transform([&] { nested.insert_range(std::views::repeat(std::pair{local(place), std::move(kept)}, deep ? 1 : 0)); });
        };
        return !held.name.empty() ? named() : each(std::views::indices(parameter.lanes), lane).and_then([&] { return limited && !held.followers.empty() ? follow() : accepted(); });
    }

    auto record(const Record& held, const std::string& place, const Address& at, const Row& row, std::optional<std::reference_wrapper<const Scope>> parent = {}) -> std::expected<void, Refusal> {
        const auto& definition = *held.definition;
        const bool absent = parent && is_blank(held);
        const Scope scope{.record = held, .parent = parent};
        return each(std::views::indices(absent ? 0UZ : held.values.size()), [&](std::size_t index) {
            const auto& parameter = definition.parameters[index];
            const auto* const part = definition.parts[index];
            const auto spot = joined(place, parameter.name);
            const Address own{.list = at.list, .offset = at.offset + parameter.offset};
            const auto& value = held.values[index];
            const auto entry = [&](std::size_t number) { return is_list(parameter) ? indexed(spot, number) : spot; };
            const auto controls = [&] {
                const Control title{.name = held.name};
                return each(numbered(value.controls), [&](const auto& item) -> std::expected<void, Refusal> {
                    const auto& [number, stated] = item;
                    const auto& one = is_title(parameter) && !held.name.empty() ? title : stated;
                    const Address there{.list = own.list, .offset = own.offset + number * control_size(parameter)};
                    return parameter.count > 0U && is_blank(one) ? accepted() : control(one, parameter, entry(number), there, row, scope);
                });
            };
            const auto parts = [&] {
                const bool list = parameter.kind == material_parameter_kind_rows;
                const auto open = [&] {
                    put(made.at({.list = own.list, .offset = own.offset + sizeof(void*)}), static_cast<std::uint32_t>(value.records.size()));
                    return made.list(own, std::vector<std::byte>(value.records.size() * part->size));
                };
                const auto target = list ? open() : own.list;
                return each(numbered(value.records), [&](const auto& item) {
                    const auto& [number, one] = item;
                    const auto start = number * part->size;
                    const Row own_row{.list = static_cast<std::uint32_t>(own.offset) + 1U, .index = static_cast<std::uint32_t>(number), .start = start};
                    auto inside = !list ? row : at.list == 0U ? own_row : Row{};
                    inside.flags = row.flags | parameter.flags;
                    return record(one, entry(number), {.list = target, .offset = list ? start : own.offset + start}, inside, scope);
                });
            };
            const auto field = [&](const Source& from, const std::string& stated) {
                return limited && !is_blank(from) ? numbering.get().field(from, stated) : std::expected<std::uint32_t, Refusal>{0U};
            };
            const auto picture = [&](const Picture& slot) {
                const auto bind = [&] {
                    put(made.at(own), field_picture_slot{.texture = slot.texture, .path = nullptr, .content = slot.content, .slot = 0U});
                    made.pictures.push_back({.place = spot, .path = slot.path, .page = slot.page, .layer = slot.layer, .at = own});
                    return accepted();
                };
                return !slot.path.empty() || slot.texture != nullptr || reads_picture(definition.name, made.at(at)) ? bind() : accepted();
            };
            const auto guide = [&](const Guide& slot) {
                const auto bare = [&](std::uint32_t number) -> std::expected<std::uint32_t, Refusal> {
                    const auto& laid = numbering.get().fields.get();
                    const auto formed = reads_of(laid, number).formed;
                    return formed != 0U ? refused(material_refusal_unfit, spot, std::format("is drawn before there is a surface, and {} reads one or its pieces", laid[formed - 1U].place))
                                        : std::expected<std::uint32_t, Refusal>{number};
                };
                return field(slot.source, joined(spot, "field")).and_then(bare).and_then([&](std::uint32_t number) {
                    const auto side = [&](std::size_t axis) { return static_cast<float>(slot.extent[axis]); };
                    put(made.at(own), material_guide{.field = number, .lane = slot.lane, .extent = {side(0U), side(1U)}});
                    return answer(slot.response, parameter, joined(spot, "knots"), {.list = own.list, .offset = own.offset + __builtin_offsetof(material_guide, response)});
                });
            };
            const auto response = [&](const Response& slot) { return answer(slot, parameter, joined(spot, "knots"), own); };
            const auto source = [&](const Source& from) { return field(from, spot).transform([&](std::uint32_t number) { put(made.at(own), number); }); };
            return value.slot ? value.slot->visit(Overloaded{picture, guide, response, source}) : part != nullptr ? parts() : controls();
        });
    }
};

// --- [STANDARDS]

auto stands_on_presets(const Record& record) -> bool {
    return !record.base.empty() || std::ranges::any_of(record.values | std::views::transform(&Value::records) | std::views::join, stands_on_presets);
}

auto laid_on(const Catalog& catalog, const Record& record, std::optional<const Record&> inherited, bool keeps) -> Record {
    const auto today = standing_on(catalog, record, inherited);
    const auto values = [&](const auto& row) -> Value {
        const auto& [index, own] = row;
        const auto theirs = today.transform([&](const Record& held [[clang::lifetimebound]]) -> const Value& { return held.values[index]; });
        const bool stays = !theirs || (keeps && own.stated);
        const auto entries = [&] {
            const auto& rows = !stays && is_list(record.definition->parameters[index]) ? theirs->records : own.records;
            const auto inherited_row = [&](const auto& entry) {
                const auto& [number, inner] = entry;
                return entry_of(own.records, inner, number)
                    .transform([&](const Record& mine) {
                        return laid_on(catalog, mine, theirs.and_then([&](const Value& held [[clang::lifetimebound]]) { return entry_of(held.records, mine, number); }), keeps);
                    })
                    .value_or(inner);
            };
            return Value{.records = numbered(rows) | std::views::transform(inherited_row) | std::ranges::to<std::vector>(), .stated = own.stated};
        };
        return record.definition->parts[index] != nullptr ? entries() : stays ? own : *theirs;
    };
    return {
        .definition = record.definition,
        .name = record.name,
        .base = record.base,
        .source = record.source,
        .values = numbered(record.values) | std::views::transform(values) | std::ranges::to<std::vector>()
    };
}

}

// --- [PLACES]

auto index_of(std::string_view token) -> std::optional<std::size_t> {
    return token.size() > 2U && token.starts_with('[') && token.ends_with(']') ? decimal<std::size_t>(token.substr(1U, token.size() - 2U)) : std::nullopt;
}

// --- [REFUSING]

auto refused(material_refusal kind, const std::string& place, std::string_view reason, std::array<double, 2U> limits, double value, std::uint32_t row) -> std::unexpected<Refusal> {
    const auto cause = kind == material_refusal_unknown || kind == material_refusal_absent ? Cause::missing : Cause::invalid;
    scheduling::Failure held{.cause = cause, .message = std::format("{} {}", place.empty() ? "the design" : place, reason), .place = place};
    const auto detail = [](bool given, std::string_view key, double number) static { return given ? std::optional{scheduling::Detail{.key = std::string{key}, .value = number}} : std::nullopt; };
    const bool outside = kind == material_refusal_outside;
    std::array details{
        detail(outside || kind == material_refusal_approved, SCHEDULING_ERROR_VALUE_KEY, value),
        detail(outside, SCHEDULING_ERROR_LEAST_KEY, limits.front()),
        detail(outside, SCHEDULING_ERROR_MOST_KEY, limits.back()),
        detail(row != 0U, SCHEDULING_ERROR_ROW_KEY, static_cast<double>(row) - 1.0)
    };
    held.details.assign_range(details | std::views::join | std::views::as_rvalue);
    return std::unexpected{Refusal{std::move(held), kind}};
}

auto unfit(const glz::generic& value, const std::string& place, std::string_view reason) -> std::unexpected<Refusal> {
    return refused(material_refusal_unfit, place, std::format("is {}{}", shown(value), reason));
}

auto excess_rows(const std::string& place, std::size_t count, std::size_t most) -> std::unexpected<Refusal> {
    return refused(material_refusal_outside, place, std::format("has {} entries and {} fit", count, most), {0.0, static_cast<double>(most)}, static_cast<double>(count));
}

auto offered(std::string_view wanted, std::vector<std::string> names) -> std::string {
    std::erase(names, std::string{});
    const auto listed = [&](std::string_view opening) {
        return names.empty() ? std::string{"Nothing fits"} : std::format("{}: {}", opening, names | std::views::join_with(std::string_view{", "}) | std::ranges::to<std::string>());
    };
    const auto closest = [&] {
        auto ranked = std::views::indices(names.size()) | std::views::transform([&](std::size_t index) { return std::pair{distance(wanted, names[index]), index}; }) | std::ranges::to<std::vector>();
        std::ranges::partial_sort(ranked, ranked.begin() + nearest_offers);
        names = ranked | std::views::take(nearest_offers) | std::views::values | std::views::transform([&](std::size_t index) { return std::move(names[index]); }) | std::ranges::to<std::vector>();
        return listed("Nearest");
    };
    return names.size() > longest_offer ? closest() : listed("Fits");
}

// --- [OBJECTS]

auto shown(const glz::generic& value) -> std::string {
    const auto whole = glz::write_json(value).value_or(std::string{});
    return whole.size() > 64U ? whole.substr(0U, 61U) + "..." : whole;
}

auto word_number(std::string_view word) -> std::uint32_t { return material_word_number(word.data(), word.size()); }

auto is_name(std::string_view text) -> bool { return !text.empty() && !text.contains('.') && !text.contains('[') && !text.contains(']'); }

auto write_count(std::uint32_t& held, const glz::generic& value, const std::string& place, std::uint32_t least, std::uint32_t most) -> std::expected<void, Refusal> {
    const material_parameter count{.name = place.c_str(), .code = "1", .least = static_cast<double>(least), .most = static_cast<double>(most), .scalar = parameter_scalar_uint32, .lanes = 1U};
    return lane_of(count, value, place).and_then([&](double stated) { return allowed(count, stated, place).transform([&] { held = static_cast<std::uint32_t>(stated); }); });
}

auto write_text(std::string& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
    const auto* const text = value.get_if<std::string>();
    held = text != nullptr ? *text : std::string{};
    return text != nullptr || value.is_null() ? accepted() : unfit(value, place, ", no text");
}

auto parsed(std::string_view text) -> std::expected<glz::generic, Refusal> {
    glz::generic made{};
    const auto fault = glz::read<glz::opts{.null_terminated = false}>(made, text);
    return fault ? refused(material_refusal_malformed, {}, std::format("is no JSON: {}", glz::format_error(fault, text))) : std::expected<glz::generic, Refusal>{std::move(made)};
}

auto read_object(const glz::generic::object_t& stated, const std::string& place, std::string_view whole, std::initializer_list<Object_member> members, std::initializer_list<Object_member> extra)
    -> std::expected<void, Refusal> {
    const auto known = std::views::concat(members, extra);
    return each(stated, [&](const auto& row) -> std::expected<void, Refusal> {
        const auto at = joined(place, row.first);
        const auto found = std::ranges::find(known, row.first, &Object_member::name);
        const auto names = [&] { return known | std::views::transform(&Object_member::name) | std::views::join_with(std::string_view{", "}) | std::ranges::to<std::string>(); };
        return found != known.end() ? (*found).read(row.second, at) : refused(material_refusal_unknown, at, std::format("is no part of {}. Fits: {}", whole, names()));
    });
}

// --- [NODES]

auto name_in(std::span<const material_node> nodes, std::uint32_t number) -> std::string {
    const auto name = [](const material_node& node) static {
        const auto whole = [](const material_entry& row) static { return *row.place == '\0' && row.name != nullptr; };
        return data::outcomes::find(borrowed(node.entries, node.entry_count), whole).transform([](const material_entry& row) static { return std::string{text_of(row.name)}; });
    };
    return number != 0U ? data::outcomes::at(nodes, number - 1U).and_then(name).value_or(std::string{}) : std::string{};
}

// --- [DECODER]

auto Decoder::step(Step& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
    const auto* const object = value.get_if<glz::generic::object_t>();
    const auto stage = member(value, "stage");
    const auto chain = fields_only ? std::nullopt : member(value, "chain");
    const auto wanted = text_in(value, "stage");
    const auto definition = catalog.get().record(wanted);
    const auto usable = [&](const Definition& found) { return found.role != material_role_part && (found.role == material_role_field) == fields_only; };
    const auto names = [&] { return listed_names(catalog.get().records | std::views::filter(usable), &Definition::name); };
    const auto begin = [&] -> std::expected<void, Refusal> {
        const auto lay = [&] {
            const bool alone = std::ranges::all_of(*object, [](const auto& row) static { return row.first == "stage" || row.first == "name" || row.first == "on" || row.first == "with"; });
            const auto usual = alone && !definition->presets.empty() ? preset_record(catalog, *definition, definition->presets.front().name) : std::nullopt;
            held = {.record = usual ? *usual : blank(*definition)};
            return accepted();
        };
        return definition && usable(*definition) ? lay()
                                                 : refused(material_refusal_unknown,
                                                       joined(place, "stage"),
                                                       std::format("is {}, no {} of the opened libraries. {}", shown(*stage), fields_only ? "field" : "stage", offered(wanted, names())));
    };
    const auto begin_chain = [&] {
        held = {};
        return write_name(held.chain, *chain, joined(place, "chain"));
    };
    const auto input = [&](std::optional<Input>& into, const glz::generic& stated, const std::string& at) -> std::expected<void, Refusal> {
        const auto* const name = stated.get_if<std::string>();
        const auto reset = [&] { return accepted().transform([&] { into.reset(); }); };
        const auto named = [&] {
            into = Input{.surface = *name};
            return is_name(*name) ? accepted() : unfit(stated, at, ", no name of a surface");
        };
        const auto branch = [&] {
            const bool one = member(stated, "stage") || member(stated, "chain");
            auto next = !one && into && into->surface.empty() ? *into : Input{};
            return (one ? step(next.steps.emplace_back(), stated, indexed(at, 0U)) : steps(next.steps, stated, at)).transform([&] { into = std::move(next); });
        };
        return stated.is_null() ? reset() : name != nullptr ? named() : branch();
    };
    const auto handed = [&](const glz::generic& stated, const std::string& at) -> std::expected<void, Refusal> {
        const auto* const rows = stated.get_if<glz::generic::object_t>();
        const auto one = [&](const auto& row) -> std::expected<void, Refusal> {
            const auto drop = [&] { return accepted().transform([&] { held.handed.erase(row.first); }); };
            return row.second.is_null() ? drop() : Record_decoder{.decoder = *this}.source(held.handed[row.first], row.second, joined(at, row.first));
        };
        return rows != nullptr ? each(*rows, one) : unfit(stated, at, ", no fields for the chain");
    };
    const auto repeated = [&](const glz::generic& stated, const std::string& at) -> std::expected<void, Refusal> {
        const auto count = [&](const glz::generic& item, const std::string& spot) { return write_count(held.repeat.times, item, spot, 1U, 1024U); };
        const auto field = [&](const glz::generic& item, const std::string& spot) { return write_text(held.repeat.field, item, spot); };
        const auto once = [&] { return accepted().transform([&] { held.repeat = {}; }); };
        const auto* const parts = stated.get_if<glz::generic::object_t>();
        return stated.is_null() ? once() : parts != nullptr ? read_object(*parts, at, "a repeat", {{.name = "times", .read = count}, {.name = "field", .read = field}}) : count(stated, at);
    };
    const auto laid = [&] {
        return read_object(*object,
            place,
            "a laid chain",
            {{.name = "chain", .read = [](const glz::generic&, const std::string&) static { return accepted(); }},
                {.name = "on", .read = std::bind_front(input, std::ref(held.on))},
                {.name = "fields", .read = handed},
                {.name = "repeat", .read = repeated},
                {.name = "name", .read = std::bind_front(write_name, std::ref(held.record.name))}});
    };
    const auto formed = [&] {
        const auto branch = [&](std::optional<Input>& into, std::string_view word) {
            const auto stated = fields_only ? std::nullopt : member(value, word);
            return stated ? input(into, *stated, joined(place, word)) : accepted();
        };
        const auto rest = [&] {
            constexpr std::array<std::string_view, 4U> words{"stage", "chain", "on", "with"};
            return Record_decoder{.decoder = *this}.record(held.record, value, place, std::nullopt, std::span{words}.first(fields_only ? 2U : words.size()));
        };
        return branch(held.on, "on").and_then([&] { return branch(held.with, "with"); }).and_then(rest);
    };
    const auto change = [&] { return held.chain.empty() ? formed() : laid(); };
    return object == nullptr ? unfit(value, place, std::format(", no {}", fields_only ? "field" : "stage or chain"))
           : !stage && !chain && held.record.definition == nullptr && held.chain.empty()
               ? refused(material_refusal_unfit, place, std::format("names no {}", fields_only ? "field type in stage" : "stage or chain"))
               : (stage      ? begin()
                     : chain ? begin_chain()
                             : accepted())
                     .and_then(change);
}

auto Decoder::steps(std::vector<Step>& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
    const auto* const rows = value.get_if<glz::generic::array_t>();
    const auto* const object = value.get_if<glz::generic::object_t>();
    const auto replaced = [&] {
        std::vector<Step> made{};
        return each(std::views::indices(rows->size()), [&](std::size_t index) { return step(made.emplace_back(), (*rows)[index], indexed(place, index)); }).transform([&] { held = std::move(made); });
    };
    const auto name = [](const Step& one [[clang::lifetimebound]]) static -> const std::string& { return one.record.name; };
    const auto read = [&](Step& into, const glz::generic& item, const std::string& at, std::size_t) { return step(into, item, at); };
    return value.is_null()     ? accepted().transform([&] { held.clear(); })
           : rows != nullptr   ? replaced()
           : object != nullptr ? change_list(held, *object, place, inserted, std::numeric_limits<std::size_t>::max(), name, read, [] static { return Step{}; })
                               : unfit(value, place, ", no list of stages");
}

auto Decoder::rows(std::vector<Step>& held, const std::string& record, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
    const auto part = catalog.get().record(record);
    const auto usable = [](const Definition& one) static { return one.role == material_role_part; };
    const auto read = [&] {
        Value owner{.records = held | std::views::transform(&Step::record) | std::views::as_rvalue | std::ranges::to<std::vector>()};
        return Record_decoder{.decoder = *this}.entries(owner, {.name = record.c_str(), .kind = material_parameter_kind_rows}, *part, value, place, std::nullopt).transform([&] {
            held = owner.records | std::views::transform([](Record& row) static { return Step{.record = std::move(row)}; }) | std::ranges::to<std::vector>();
        });
    };
    return part && usable(*part) ? read()
                                 : refused(material_refusal_unknown,
                                       place,
                                       std::format("is no record a list holds. {}", offered(record, listed_names(catalog.get().records | std::views::filter(usable), &Definition::name))));
}

// --- [IMPORTER]

auto Importer::source(std::uint32_t number, const std::string& at) const -> std::expected<Source, Refusal> {
    auto name = name_in(fields, number);
    const auto placed = [&] {
        const Importer before{.catalog = catalog, .surfaces = surfaces, .fields = fields.first(number - 1U), .originals = originals.first(std::min(originals.size(), std::size_t{number} - 1U))};
        return before.step(fields[number - 1U], at, data::outcomes::at(originals, number - 1U)).transform([](Step made) static {
            Source source{};
            source.own.push_back(std::move(made));
            return source;
        });
    };
    const auto known = fields.size() + added.size();
    return number == 0U             ? std::expected<Source, Refusal>{Source{}}
           : number > known         ? refused(material_refusal_absent, at, std::format("counts field {} of {}", number, known))
           : number > fields.size() ? std::expected<Source, Refusal>{Source{.name = added[number - fields.size() - 1U]}}
           : name.empty()           ? placed()
                                    : std::expected<Source, Refusal>{Source{.name = std::move(name)}};
}

auto Importer::step(const material_node& node, const std::string& place, std::optional<const Node&> original) const -> std::expected<Step, Refusal> {
    const auto definition = catalog.get().record(node.stage);
    const auto entries = borrowed(node.entries, node.entry_count);
    auto marks = borrowed(node.stated, node.stated_count) | std::views::transform([](const char* name [[clang::lifetimebound]]) static { return text_of(name); }) | std::ranges::to<std::vector>();
    std::ranges::sort(marks);
    const auto entry_at = [&](const std::string& path) { return data::outcomes::find(entries, path, &material_entry::place); };
    const auto tree = [&](this const auto& self, const Definition& of, std::span<const std::byte> bytes, const std::string& path) -> std::expected<Record, Refusal> {
        auto made = blank(of);
        std::ranges::for_each(entry_at(path), [&](const material_entry& held) {
            made.name = text_of(held.name);
            made.base = text_of(held.base);
            made.source = text_of(held.source);
        });
        const auto read = [&](const auto& item) -> std::expected<void, Refusal> {
            const auto& [index, value] = item;
            const auto& parameter = of.parameters[index];
            const auto* const part = of.parts[index];
            const auto at = joined(path, parameter.name);
            value.stated = (part == nullptr || is_list(parameter)) && std::ranges::binary_search(marks, at);
            const auto own = bytes.subspan(parameter.offset);
            const auto spot = [&](std::size_t number) { return is_list(parameter) ? indexed(at, number) : at; };
            const auto records = [&] -> std::expected<void, Refusal> {
                const bool rows = parameter.kind == material_parameter_kind_rows;
                const auto count = rows ? got<std::uint32_t>(own.subspan(sizeof(void*))) : 0U;
                const auto one = [&](const auto& row) { return self(*part, std::get<1>(row), spot(static_cast<std::size_t>(std::get<0>(row)))); };
                return count > field_rows_limit ? excess_rows(joined(place, at), count)
                       : count != 0U && got<const void*>(own) == nullptr
                           ? refused(material_refusal_malformed, joined(place, at), "counts entries it does not hold")
                           : data::outcomes::traverse(std::views::enumerate(records_in(parameter, *part, own)), one).transform([&](std::vector<Record> all) { value.records = std::move(all); });
            };
            const auto named = [&](const Control& one, const std::string& there) {
                const auto number = static_cast<std::uint32_t>(one.lanes[0]);
                const auto told = [&](const material_entry& held) {
                    const auto name = text_of(held.name);
                    const bool same = parameter.kind == material_parameter_kind_entry ? number == 0U : !name.empty() && number == word_number(name);
                    return same ? std::string{name} : std::string{};
                };
                return parameter.kind == material_parameter_kind_surface ? name_in(surfaces, number) : entry_at(there).transform(told).value_or(std::string{});
            };
            const auto controls = [&] {
                const auto word = parameter_scalar_size(parameter.scalar);
                return each(numbered(value.controls), [&](const auto& row) -> std::expected<void, Refusal> {
                    const auto& [number, one] = row;
                    const auto there = spot(number);
                    const auto settled_control = original.and_then([](const Node& held [[clang::lifetimebound]]) static { return borrowed(held.nested.get()); })
                                                     .and_then([&](const std::map<std::string, Control>& rows [[clang::lifetimebound]]) { return data::outcomes::find(rows, there); });
                    std::ranges::for_each(std::views::indices(std::size_t{parameter.lanes}), [&](std::size_t lane) {
                        const auto stands = number_at(own.subspan((number * parameter.lanes + lane) * word), parameter.scalar);
                        one.lanes[lane] = drawn(parameter, settled_control ? settled_control->lanes[lane] : stands, seed);
                    });
                    one.name = std::ranges::contains(name_kinds, parameter.kind) ? named(one, there) : std::string{};
                    one.lanes[0] = one.name.empty() ? one.lanes[0] : 0.0;
                    const auto follow = [&](const Follower& follower) {
                        const auto field = static_cast<std::uint32_t>(index_of(follower.source.name).value_or(0UZ)) + 1U;
                        return source(field, joined(joined(place, there), "field")).transform([&](Source from) { one.followers.emplace_back(follower).source = std::move(from); });
                    };
                    return each(settled_control.transform(&Control::followers) | std::views::join, follow);
                });
            };
            const auto slot = Overloaded{
                [&](Picture& held) {
                    const auto stated = got<field_picture_slot>(own);
                    held = {.path = std::string{text_of(stated.path)}, .content = stated.content, .texture = stated.texture};
                    return accepted();
                },
                [&](Guide& held) {
                    const auto stated = got<material_guide>(own);
                    const auto there = joined(place, at);
                    return source(stated.field, joined(there, "field")).and_then([&](Source from) {
                        return response(stated.response, there).transform([&](Response answer) {
                            held = {.source = std::move(from), .response = std::move(answer), .lane = stated.lane, .extent = {double{stated.extent.x}, double{stated.extent.y}}};
                        });
                    });
                },
                [&](Response& held) { return response(got<field_response>(own), joined(place, at)).transform([&](Response answer) { held = std::move(answer); }); },
                [&](Source& held) { return source(got<std::uint32_t>(own), joined(place, at)).transform([&](Source from) { held = std::move(from); }); }
            };
            return value.slot ? value.slot->visit(slot) : part != nullptr ? records() : controls();
        };
        return each(numbered(made.values), read).transform([&] { return std::move(made); });
    };
    const auto attach = [&](std::span<const Placed_value> values, const field_control& control, std::size_t index, bool follows) -> std::expected<void, Refusal> {
        const auto at = std::format("{}.{}[{}]", place, follows ? "controls" : "held", index);
        const auto lane = control_at(values, control);
        const auto drive = [&](Source from) -> std::expected<void, Refusal> {
            auto& followers = lane->control.get().followers;
            const bool taken = std::ranges::any_of(followers, [&](const Follower& follower) { return overlaps(follower, lane->index, control.lanes); });
            return taken ? refused(material_refusal_repeated, at, "follows a field on a lane that follows one already") : response(control.response, at).transform([&](Response answer) {
                followers.push_back({
                    .source = std::move(from),
                    .response = std::move(answer),
                    .lane = control.lane,
                    .reach = control.reach,
                    .first = lane->index,
                    .lanes = control.lanes,
                    .follows = follows,
                });
            });
        };
        return !lane                 ? refused(material_refusal_absent, at, std::format("addresses no lanes of one control of {}", node.stage))
               : control.field == 0U ? refused(material_refusal_unfit, at, "names no field to follow")
                                     : source(control.field, joined(at, "field")).and_then(drive);
    };
    const auto controls = borrowed(node.controls, node.control_count);
    const auto rested = borrowed(node.held, node.held_count);
    const auto finish = [&](Record held) {
        const auto controlled = [](const material_parameter&, const Value& value) static { return !value.controls.empty(); };
        const auto connect = [&] {
            const auto values = values_in(held, controlled);
            const auto attached = [&](std::span<const field_control> given, bool follows) {
                return each(numbered(given), [&](const auto& row) {
                    const auto& [index, control] = row;
                    return attach(values, control, index, follows);
                });
            };
            return attached(controls, true).and_then([&] { return attached(rested, false); });
        };
        return (controls.empty() && rested.empty() ? accepted() : connect()).transform([&] {
            trim(held);
            name_entries(held);
            const auto basis = node.stated == nullptr && stands_on_presets(held) ? std::optional{laid_on(catalog, held, std::nullopt, false)} : std::nullopt;
            std::ranges::for_each(basis, [&](const Record& usual) { state_changes(held, usual); });
            return Step{.record = std::move(held)};
        });
    };
    return !definition                                               ? refused(material_refusal_unknown, place, std::format("is {}, which no opened listing describes", node.stage))
           : node.size != definition->size || node.record == nullptr ? refused(material_refusal_malformed, place, std::format("holds {} bytes, and {} has {}", node.size, node.stage, definition->size))
           : definition->role == material_role_field && (node.before != 0U || node.second != 0U)
               ? refused(material_refusal_unfit, place, "names the fields it takes in its record, not in before or second")
           : controls.size() != node.control_count || rested.size() != node.held_count ? refused(material_refusal_malformed, place, "counts controls it does not hold")
           : entries.size() != node.entry_count || marks.size() != node.stated_count   ? refused(material_refusal_malformed, place, "counts entries or places it does not hold")
                                                                                       : tree(*definition, borrowed(static_cast<const std::byte*>(node.record), node.size), {}).and_then(finish);
}

// --- [PRESETS]

auto preset_graph(const Catalog& catalog, Definition& definition, const glz::generic& row) -> std::expected<void, scheduling::Failure> {
    std::vector<Node> fields{};
    const Numbering numbering{
        .field =
            [&](const Source& source, const std::string& at) {
                return source.own.empty() ? std::expected<std::uint32_t, Refusal>{0U} : node_of(catalog, source.own.front().record, at, numbering).transform([&](Node made) {
                    fields.push_back(std::move(made));
                    return static_cast<std::uint32_t>(fields.size());
                });
            },
        .fields = fields,
    };
    const auto place = std::format("{}.{}", definition.name, text_in(row, "name"));
    auto held = blank(definition);
    return Record_decoder{.decoder = {.catalog = catalog}, .listed = true}.look(held, row, {}, place).and_then([&] {
        state_only(held, {});
        trim(held);
        name_entries(held);
        return node_of(catalog, held, place, numbering).transform([&](Node made) { definition.looks.emplace_back(std::move(made), std::move(fields)); });
    });
}

auto preset_record(const Catalog& catalog, const Definition& definition [[clang::lifetimebound]], std::string_view name) -> std::optional<const Record&> {
    return definition.preset(name).and_then([&](const material_preset& preset) {
        const auto& look = definition.looks[static_cast<std::size_t>(&preset - definition.presets.data())];
        std::call_once(look.decoded, [&] {
            const Importer reader{.catalog = catalog, .fields = borrowed(preset.fields, preset.field_count), .originals = look.graph.fields};
            look.basis = reader.step(*preset.node, preset.name, look.graph.nodes.front())
                             .transform([&](Step step) {
                                 step.record.name.clear();
                                 step.record.base = preset.name;
                                 step.record.source.clear();
                                 return std::make_shared<const Record>(std::move(step.record));
                             })
                             .value_or(nullptr);
        });
        return borrowed(look.basis.get());
    });
}

auto updated(const Catalog& catalog, const Record& record) -> Record { return laid_on(catalog, record, std::nullopt, true); }

auto state_changes(Record& record, const Record& usual) -> void {
    each_pair(record, usual, [](const material_parameter& parameter, Value& mine, std::optional<const Value&> theirs, const std::string&) static {
        const bool authored = mine.stated && (is_list(parameter) || mine.records.empty());
        mine.stated = authored || !theirs || !alike(parameter, mine, *theirs);
    });
}

// --- [CONVERSIONS]

auto node_of(const Catalog& catalog, const Record& record, const std::string& place, const Numbering& numbering) -> std::expected<Node, Refusal> {
    const auto written = [&](const Record& held, bool limited) {
        Writer writer{.numbering = numbering, .root = place, .limited = limited};
        const auto write = [&](const Definition& definition) {
            writer.made.record.resize(definition.size);
            return writer.record(held, place, {}, {}).transform([&] {
                writer.made.linked();
                return std::move(writer);
            });
        };
        return held.definition != nullptr ? write(*held.definition) : refused(material_refusal_absent, place, "has no stage definition");
    };
    return written(record, true).and_then([&](Writer laid) {
        std::vector<Entry> entries{};
        auto stated = stated_in(record, [&](const Record& own, const Seat& seat) {
            const auto named = borrowed(own.name.empty() && own.base.empty() && own.source.empty() ? nullptr : &own);
            std::ranges::for_each(named, [&](const Record& value) { entries.push_back({.place = seat.place, .name = value.name, .base = value.base, .source = value.source}); });
        });
        const bool inherited = std::ranges::any_of(entries, [](const Entry& entry) static { return !entry.base.empty(); });
        entries.append_range(laid.words | std::views::as_rvalue);
        const auto usual = [&] { return written(laid_on(catalog, record, std::nullopt, false), false).transform([](Writer held) static { return std::optional{std::move(held.made)}; }); };
        auto standard = inherited ? usual() : std::expected<std::optional<Record_bytes>, Refusal>{std::nullopt};
        return std::move(standard).transform([&](std::optional<Record_bytes> held) {
            return Node{
                .definition = *record.definition,
                .place = place,
                .made = std::move(laid.made),
                .standard = std::move(held),
                .entries = std::move(entries),
                .stated = std::move(stated),
                .nested = laid.nested.empty() ? nullptr : std::make_shared<const std::map<std::string, Control>>(std::move(laid.nested)),
            };
        });
    });
}

auto step_json(const Step& step) -> glz::generic {
    const auto& record = step.record;
    const auto formed = [&](glz::generic made) {
        const auto places = [&] { return json_array(stated_in(record), [](const std::string& at) static { return glz::generic(std::string_view{at}); }); };
        return record_json(record, std::move(made), stands_on_presets(record) ? std::optional{places()} : std::nullopt);
    };
    const auto laid = [&](glz::generic made) {
        const bool once = step.repeat.times == 1U && step.repeat.field.empty();
        auto handed = step.handed | std::views::transform([](const auto& row) static { return std::pair{row.first, source_json(row.second)}; }) | std::ranges::to<glz::generic::object_t>();
        return json_object(std::move(made),
            "fields",
            handed.empty() ? std::nullopt : std::optional{glz::generic(std::move(handed))},
            "repeat",
            once ? std::nullopt : std::optional{json_object(glz::generic::object_t{}, "times", static_cast<double>(step.repeat.times), "field", text_json(step.repeat.field))});
    };
    auto made = json_object(glz::generic::object_t{},
        "chain",
        text_json(step.chain),
        "stage",
        record.definition != nullptr ? text_json(record.definition->name) : std::nullopt,
        "name",
        text_json(record.name),
        "on",
        step.on.transform(input_json),
        "with",
        step.with.transform(input_json));
    return record.definition != nullptr ? formed(std::move(made)) : laid(std::move(made));
}

auto control_json(const field_control& control, const Source& source, const std::string& place) -> std::expected<glz::generic, Refusal> {
    return control.lanes == 0U || control.lanes > std::tuple_size_v<decltype(Knot::value)>
               ? refused(material_refusal_malformed, place, "addresses no lanes of a control")
               : response(control.response, place).transform([&](Response answer) {
                     return follower_json({}, {.source = source, .response = std::move(answer), .lane = control.lane, .reach = control.reach, .lanes = control.lanes});
                 });
}

auto text_of(const glz::generic& value) -> std::string { return printed(value, 0U); }

// --- [WALKING]

auto entry_of(const std::vector<Record>& rows [[clang::lifetimebound]], const Record& wanted, std::size_t index) -> std::optional<const Record&> {
    const auto position = data::outcomes::at(std::span{rows}, index);
    return wanted.name.empty() || (position && position->name == wanted.name)
               ? position
               : data::outcomes::find(rows, wanted.name, &Record::name).or_else([&] { return position && position->name.empty() ? position : std::nullopt; });
}

// --- [COMPARISON]

auto alike(const material_parameter& parameter, const Control& one, const Control& other) -> bool { return text_of(control_json(parameter, one)) == text_of(control_json(parameter, other)); }

auto alike(const material_parameter& parameter, const Value& one, const Value& other) -> bool {
    return one.records.empty() && other.records.empty() ? text_of(value_json(parameter, one)) == text_of(value_json(parameter, other))
                                                        : std::ranges::equal(one.records, other.records, {}, &Record::name, &Record::name);
}

}
