#include "records.hpp"

#include <glaze/json/generic.hpp>
#include <glaze/json/write.hpp>

#include <algorithm>
#include <charconv>
#include <cmath>
#include <concepts>
#include <format>
#include <limits>
#include <ranges>
#include <type_traits>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "following.hpp"
#include "graphics/shading/fields/paths.h"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::Overloaded;
using graphics::scheduling::Cause;

namespace graphics::materials {

struct Told_error : material_error {
    std::string text{};
    std::string spot{};
};

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto widest_line = 160UZ;
constexpr auto indentation = 4UZ;
constexpr auto longest_offer = 12UZ;
constexpr auto nearest_offers = 5UZ;
constexpr auto nested_list = std::numeric_limits<std::uint32_t>::max();
constexpr std::array<std::string_view, 4U> step_words{"stage", "chain", "on", "with"};

// --- [TYPES] ---------------------------------------------------------------------------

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

struct Seat {
    std::string place{};
    std::uint32_t list{};
    std::uint32_t row{};
    std::size_t offset{};
};

template <typename Held>
struct Placed_record {
    Seat seat;
    std::reference_wrapper<Held> record;
};

template <typename Held>
struct Placed_value {
    Seat seat;
    std::reference_wrapper<const material_parameter> parameter;
    std::reference_wrapper<std::conditional_t<std::is_const_v<Held>, const Value, Value>> value;
};

struct Scope {
    const Record* record;
    const Scope* _Nullable around{};
};

constexpr Overloaded passed{[](Picture&) static {}, [](Guide&) static {}, [](Response&) static {}, [](Source&) static {}};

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

auto cases_of(const material_parameter& parameter) -> std::vector<std::string> {
    return listed_names(borrowed(parameter.cases, parameter.case_count), [](const material_case& held) static { return held.name; });
}

auto quoted(std::string_view text) -> std::string { return glz::write_json(text).value_or(std::string{}); }

// --- [DEFINITIONS]

auto is_title(const material_parameter& parameter) -> bool { return parameter.kind == material_parameter_kind_word && std::string_view{parameter.name} == "name"; }

auto is_supplied(const material_parameter& parameter) -> bool { return (parameter.flags & material_parameter_flags_supplied) != 0U; }

auto is_list(const material_parameter& parameter) -> bool { return parameter.count > 0U || parameter.kind == material_parameter_kind_rows; }

auto entry_size(const material_parameter& parameter, const Definition* _Nullable part) -> std::size_t {
    return part != nullptr ? part->size : std::size_t{parameter.lanes} * parameter_scalar_size(parameter.scalar);
}

auto members(const Definition& definition) { return std::views::zip(definition.parameters, definition.parts); }

auto shape_of(material_parameter_kind kind) -> decltype(Value::held) {
    switch (kind) {
    case material_parameter_kind_number:
    case material_parameter_kind_color:
    case material_parameter_kind_choice:
    case material_parameter_kind_entry:
    case material_parameter_kind_surface:
    case material_parameter_kind_word:
        return std::vector<Control>{};
    case material_parameter_kind_part:
    case material_parameter_kind_rows:
        return std::vector<Record>{};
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

auto is_blank(const Source& source) -> bool { return source.name.empty() && source.own.empty(); }

auto is_blank(const Control& control) -> bool {
    return control.name.empty() && control.followers.empty() && std::ranges::all_of(control.lanes, [](double lane) static { return std::is_eq(lane <=> 0.0); });
}

auto is_blank(const Record& record) -> bool {
    const auto empty = Overloaded{
        [](const std::vector<Control>& held) static { return std::ranges::all_of(held, [](const Control& control) static { return is_blank(control); }); },
        [](const std::vector<Record>& held) static { return std::ranges::all_of(held, [](const Record& entry) static { return is_blank(entry); }); },
        [](const Picture& held) static { return held.path.empty() && held.texture == nullptr; },
        [](const Guide& held) static { return is_blank(held.source) && held.response.knots.empty(); },
        [](const Response& held) static { return held.knots.empty(); },
        [](const Source& held) static { return is_blank(held); }
    };
    return record.name.empty() && record.base.empty() && std::ranges::all_of(record.values, [&](const Value& value) { return std::visit(empty, value.held); });
}

auto fits(const material_parameter& parameter, double value) -> bool {
    const bool held = with_scalar(parameter.scalar,
        Overloaded{
            [&]<typename Number> { return std::isfinite(static_cast<double>(static_cast<Number>(value))); },
            [&]<std::integral Number> {
                return value >= static_cast<double>(std::numeric_limits<Number>::lowest()) && value <= static_cast<double>(std::numeric_limits<Number>::max())
                       && std::is_eq(std::trunc(value) <=> value);
            }
        });
    return held && value >= parameter.least && value <= parameter.most;
}

auto is_combined(const material_parameter& parameter) -> bool { return (parameter.flags & material_parameter_flags_combined) != 0U; }

auto is_case(const material_parameter& parameter, double value) -> bool {
    const auto cases = borrowed(parameter.cases, parameter.case_count);
    const auto every = std::ranges::fold_left(cases | std::views::transform(&material_case::value), std::int64_t{}, std::bit_or{});
    const bool sums = is_combined(parameter) && value >= 0.0 && value <= static_cast<double>(every) && std::is_eq(std::trunc(value) <=> value) && (static_cast<std::int64_t>(value) & ~every) == 0;
    return cases.empty() || sums || std::ranges::any_of(cases, [&](const material_case& held) { return std::is_eq(static_cast<double>(held.value) <=> value); });
}

auto nearest(const material_parameter& parameter, double value) -> double {
    const auto cases = borrowed(parameter.cases, parameter.case_count);
    return cases.empty() ? std::clamp(value, parameter.usual_least, parameter.usual_most) : is_case(parameter, value) ? value : static_cast<double>(cases.front().value);
}

auto entry_of(auto& rows, const Record& wanted, std::size_t index) -> decltype(rows.data()) {
    const auto named = std::ranges::find_if(rows, [&](const Record& held) { return !wanted.name.empty() && held.name == wanted.name; });
    return named != rows.end() ? &*named : index < rows.size() && (wanted.name.empty() || rows[index].name.empty()) ? &rows[index] : nullptr;
}

// --- [ENCODING]

auto number_json(const material_parameter& parameter, double value) -> glz::generic {
    const auto cases = borrowed(parameter.cases, parameter.case_count);
    const auto choice = std::ranges::find_if(cases, [&](const material_case& held) { return std::is_eq(static_cast<double>(held.value) <=> value); });
    const auto sum = [&] {
        const auto held = static_cast<std::int64_t>(value);
        return cases | std::views::filter([&](const material_case& one) { return one.value != 0 && (one.value & held) == one.value; }) | std::views::transform([](const material_case& one) static {
            return glz::generic(std::string_view{one.name});
        }) | std::ranges::to<glz::generic::array_t>();
    };
    return choice != cases.end() ? glz::generic(std::string_view{choice->name}) : is_combined(parameter) && is_case(parameter, value) ? glz::generic(sum()) : glz::generic(value);
}

auto lanes_json(const material_parameter& parameter, const std::array<double, 4U>& value, std::uint32_t lanes) -> glz::generic {
    const auto held = value | std::views::take(lanes);
    const bool even = parameter.kind != material_parameter_kind_color && std::ranges::all_of(held, [&](double lane) { return std::is_eq(lane <=> value.front()); });
    const auto row = [&] { return held | std::views::transform([&](double lane) { return number_json(parameter, lane); }) | std::ranges::to<glz::generic::array_t>(); };
    return even ? number_json(parameter, value.front()) : glz::generic(row());
}

auto source_json(const Source& source) -> glz::generic { return source.own.empty() ? glz::generic(std::string_view{source.name}) : json_of(source.own.front()); }

auto knots_json(const material_parameter& parameter, const Response& response, std::uint32_t lanes) -> glz::generic {
    return response.knots
           | std::views::transform([&](const Knot& knot) { return glz::generic(glz::generic::array_t{glz::generic(double{knot.at}), lanes_json(parameter, knot.value, lanes)}); })
           | std::ranges::to<glz::generic::array_t>();
}

auto response(const field_response& held) -> Response {
    return {
        .knots = borrowed(held.knots.first, held.knots.count) | std::views::transform([](const field_knot& knot) static {
            return Knot{.at = knot.at, .value = {double{knot.value.x}, double{knot.value.y}, double{knot.value.z}, double{knot.value.w}}};
        }) | std::ranges::to<std::vector>(),
        .blend = held.blend,
        .measure = held.measure,
    };
}

auto response_json(const material_parameter& parameter, const Response& held, std::uint32_t lanes) -> glz::generic::object_t {
    glz::generic::object_t made{};
    made["knots"] = knots_json(parameter, held, lanes);
    made["blend"] = glz::generic(name_of(held.blend));
    made["measure"] = glz::generic(name_of(held.measure));
    return made;
}

auto follower_json(const material_parameter& parameter, const Follower& follower) -> glz::generic::object_t {
    auto made = response_json(parameter, follower.response, follower.lanes);
    made["field"] = source_json(follower.source);
    made["lane"] = glz::generic(name_of(follower.lane));
    made["reach"] = glz::generic(name_of(follower.reach));
    return made;
}

auto control_json(const material_parameter& parameter, const Control& held) -> glz::generic {
    const auto followed = [&](const Follower& follower) {
        std::array<double, 4U> numbers{};
        std::ranges::copy(held.lanes | std::views::drop(follower.first) | std::views::take(follower.lanes), numbers.begin());
        auto made = follower_json(parameter, follower);
        made["value"] = lanes_json(parameter, numbers, follower.lanes);
        made["follows"] = glz::generic(follower.follows);
        return glz::generic(std::move(made));
    };
    const auto lane = [&](std::uint32_t index) {
        const auto found = std::ranges::find_if(held.followers, [&](const Follower& follower) { return follower.first == index; });
        return found != held.followers.end() ? followed(*found) : number_json(parameter, held.lanes[index]);
    };
    const auto row = [&] { return std::views::indices(parameter.lanes) | std::views::transform(lane) | std::ranges::to<glz::generic::array_t>(); };
    return !held.name.empty()                                                               ? glz::generic(std::string_view{held.name})
           : held.followers.size() == 1U && held.followers.front().lanes == parameter.lanes ? followed(held.followers.front())
           : held.followers.empty()                                                         ? lanes_json(parameter, held.lanes, parameter.lanes)
                                                                                            : glz::generic(row());
}

auto record_rows(const Record& record, glz::generic::object_t& made) -> void;

auto record_json(const Record& record) -> glz::generic {
    glz::generic::object_t made{};
    set(made, "name", text_json(record.name));
    set(made, "base", text_json(record.base));
    set(made, "source", text_json(record.source));
    record_rows(record, made);
    return made;
}

auto value_json(const material_parameter& parameter, const Value& value) -> glz::generic {
    const auto rows = [&](const auto& held, auto made) { return glz::generic(held | std::views::transform(made) | std::ranges::to<glz::generic::array_t>()); };
    return std::visit(Overloaded{
                          [&](const std::vector<Control>& held) {
                              const auto made = [&](const Control& control) { return control_json(parameter, control); };
                              return is_list(parameter) ? rows(held, made) : made(held.front());
                          },
                          [&](const std::vector<Record>& held) { return is_list(parameter) ? rows(held, record_json) : record_json(held.front()); },
                          [](const Picture& held) static {
                              glz::generic::object_t made{};
                              made["path"] = glz::generic(std::string_view{held.path});
                              made["content"] = glz::generic(name_of(held.content));
                              return glz::generic(std::move(made));
                          },
                          [&](const Guide& held) {
                              auto made = response_json(parameter, held.response, std::max(1U, parameter.lanes));
                              made["field"] = source_json(held.source);
                              made["lane"] = glz::generic(name_of(held.lane));
                              made["extent"] = glz::generic(glz::generic::array_t{glz::generic(held.extent[0]), glz::generic(held.extent[1])});
                              return glz::generic(std::move(made));
                          },
                          [&](const Response& held) { return glz::generic(response_json(parameter, held, std::max(1U, parameter.lanes))); },
                          [](const Source& held) static { return source_json(held); }
                      },
        value.held);
}

auto record_rows(const Record& record, glz::generic::object_t& made) -> void {
    std::ranges::for_each(std::views::zip(record.definition->parameters, record.values), [&](const auto& row) {
        const auto& [parameter, value] = row;
        set(made, parameter.name, is_title(parameter) || is_supplied(parameter) ? std::nullopt : std::optional{value_json(parameter, value)});
    });
}

auto input_json(const Input& input) -> glz::generic {
    return input.surface.empty() ? glz::generic(input.steps | std::views::transform([](const Step& step) static { return json_of(step); }) | std::ranges::to<glz::generic::array_t>())
                                 : glz::generic(std::string_view{input.surface});
}

// --- [PRINTING]

auto printed_number(double value) -> std::string {
    const auto rounded = static_cast<float>(value);
    const auto positive = value + 0.0;
    return std::is_eq(std::trunc(positive) <=> positive) && std::abs(positive) < 1e15 ? std::format("{:.0f}", positive)
           : std::is_eq(double{rounded} <=> value)                                    ? std::format("{}", rounded)
                                                                                      : std::format("{}", positive);
}

auto block(char open, const std::vector<std::string>& items, char close, std::size_t indent) -> std::string {
    const auto padding = open == '{' ? " " : "";
    const auto whole = items.empty() ? std::format("{}{}", open, close)
                                     : std::format("{}{}{}{}{}", open, padding, items | std::views::join_with(std::string_view{", "}) | std::ranges::to<std::string>(), padding, close);
    const auto margin = std::string(indent + indentation, ' ');
    const auto rows = [&] {
        return std::format("{}\n{}{}\n{}{}", open, margin, items | std::views::join_with(std::format(",\n{}", margin)) | std::ranges::to<std::string>(), std::string(indent, ' '), close);
    };
    return whole.contains('\n') || indent + whole.size() > widest_line ? rows() : whole;
}

auto printed(const glz::generic& value, std::size_t indent) -> std::string {
    return std::visit(Overloaded{
                          [](std::nullptr_t) static { return std::string{"null"}; },
                          [](double held) static { return printed_number(held); },
                          [](const std::string& held) static { return quoted(held); },
                          [](bool held) static { return std::string{held ? "true" : "false"}; },
                          [&](const glz::generic::array_t& held) {
                              const auto items = held | std::views::transform([&](const glz::generic& item) { return printed(item, indent + indentation); }) | std::ranges::to<std::vector>();
                              return block('[', items, ']', indent);
                          },
                          [&](const glz::generic::object_t& held) {
                              const auto items = held
                                                 | std::views::transform([&](const auto& row) { return std::format("{}: {}", quoted(row.first), printed(row.second, indent + indentation)); })
                                                 | std::ranges::to<std::vector>();
                              return block('{', items, '}', indent);
                          }
                      },
        value.data);
}

// --- [STATED]

template <typename Held>
auto records_in(Held& record, const Seat& seat = {}) -> std::vector<Placed_record<Held>> {
    std::vector<Placed_record<Held>> made{{.seat = seat, .record = record}};
    std::ranges::for_each(std::views::zip(record.definition->parameters, record.definition->parts, record.values), [&](const auto& row) {
        const auto& [parameter, part, value] = row;
        auto* const parts = std::get_if<std::vector<Record>>(&value.held);
        const bool apart = parameter.kind == material_parameter_kind_rows;
        const auto at = joined(seat.place, parameter.name);
        const auto own = seat.offset + parameter.offset;
        std::ranges::for_each(std::views::indices(parts != nullptr ? parts->size() : 0UZ), [&](std::size_t index) {
            const auto place = is_list(parameter) ? indexed(at, index) : at;
            const auto number = static_cast<std::uint32_t>(index);
            const auto list = seat.list == 0U ? static_cast<std::uint32_t>(own) + 1U : nested_list;
            made.append_range(
                records_in((*parts)[index], apart ? Seat{.place = place, .list = list, .row = number} : Seat{.place = place, .list = seat.list, .row = seat.row, .offset = own + index * part->size}));
        });
    });
    return made;
}

template <typename Held>
auto values_in(Held& record) -> std::vector<Placed_value<Held>> {
    std::vector<Placed_value<Held>> made{};
    std::ranges::for_each(records_in(record), [&](const Placed_record<Held>& held) {
        std::ranges::for_each(std::views::zip(held.record.get().definition->parameters, held.record.get().values), [&](const auto& row) {
            const auto& [parameter, value] = row;
            const bool own = is_list(parameter) || !std::holds_alternative<std::vector<Record>>(value.held);
            std::ranges::for_each(borrowed(own ? &value : nullptr), [&](auto& leaf) {
                made.push_back({
                    .seat = {.place = joined(held.seat.place, parameter.name), .list = held.seat.list, .row = held.seat.row, .offset = held.seat.offset + parameter.offset},
                    .parameter = parameter,
                    .value = leaf,
                });
            });
        });
    });
    return made;
}

auto stated_in(const Record& record) -> std::vector<std::string> {
    return values_in(record) | std::views::filter([](const auto& held) static { return held.value.get().stated; }) | std::views::transform([](const auto& held) static {
        return held.seat.place;
    }) | std::ranges::to<std::vector>();
}

auto state_only(Record& record, std::span<const std::string> places) -> void {
    std::ranges::for_each(values_in(record), [&](const auto& held) { held.value.get().stated = std::ranges::contains(places, held.seat.place); });
}

auto state_differences(Record& record, const Record& standard) -> void {
    const auto written = [](const Value& value) static { return text_of(value_json({.lanes = 4U, .count = std::holds_alternative<std::vector<Control>>(value.held) ? 1U : 0U}, value)); };
    std::ranges::for_each(std::views::zip(record.definition->parameters, record.values, standard.values), [&](const auto& row) {
        const auto& [parameter, value, usual] = row;
        auto* const parts = std::get_if<std::vector<Record>>(&value.held);
        const auto entries = parts != nullptr ? std::span{*parts} : std::span<Record>{};
        const auto names = [&] { return listed_names(*parts, &Record::name) != listed_names(std::get<std::vector<Record>>(usual.held), &Record::name); };
        value.stated = parts == nullptr ? written(value) != written(usual) : is_list(parameter) && names();
        std::ranges::for_each(std::views::indices(entries.size()), [&](std::size_t index) {
            const auto* const known = entry_of(std::get<std::vector<Record>>(usual.held), entries[index], index);
            std::ranges::for_each(borrowed(known), [&](const Record& held) { state_differences(entries[index], held); });
            std::ranges::for_each(borrowed(known == nullptr ? &entries[index] : nullptr),
                [](Record& own) static { std::ranges::for_each(values_in(own), [](const auto& leaf) static { leaf.value.get().stated = true; }); });
        });
    });
}

// --- [ENTRIES]

auto list_at(const Record& record, std::string_view path) -> const std::vector<Record>* _Nullable {
    const auto dot = path.find('.');
    const auto& parameters = record.definition->parameters;
    const auto found = std::ranges::find(parameters, path.substr(0U, dot), [](const material_parameter& held) static { return std::string_view{held.name}; });
    const auto* const rows = found != parameters.end() ? std::get_if<std::vector<Record>>(&record.values[static_cast<std::size_t>(found - parameters.begin())].held) : nullptr;
    return rows == nullptr || (dot == std::string_view::npos) != is_list(*found) ? nullptr : dot == std::string_view::npos ? rows : list_at(rows->front(), path.substr(dot + 1U));
}

auto entry_names(const material_parameter& parameter, const Scope& scope) -> std::optional<std::vector<std::string>> {
    const auto* const rows = list_at(*scope.record, parameter.part);
    return rows != nullptr ? std::optional{listed_names(*rows, &Record::name)} : scope.around != nullptr ? entry_names(parameter, *scope.around) : std::nullopt;
}

auto name_entries(Record& record, const Scope* _Nullable around) -> void {
    const auto before = record;
    const Scope scope{.record = &before, .around = around};
    std::ranges::for_each(std::views::zip(record.definition->parameters, record.values), [&](const auto& row) {
        const auto& [parameter, value] = row;
        const auto name = [&](std::vector<Control>& held) {
            std::ranges::for_each(held | std::views::filter([&](const Control& control) { return parameter.kind == material_parameter_kind_entry && control.lanes[0] >= 1.0; }), [&](Control& control) {
                const auto names = entry_names(parameter, scope).value_or(std::vector<std::string>{});
                const auto index = static_cast<std::size_t>(control.lanes[0]) - 1U;
                control.name = index < names.size() ? names[index] : std::string{};
                control.lanes[0] = control.name.empty() ? control.lanes[0] : 0.0;
            });
        };
        std::visit(Overloaded{name, [&](std::vector<Record>& held) { std::ranges::for_each(held, [&](Record& entry) { name_entries(entry, &scope); }); }, passed}, value.held);
    });
}

auto trim(Record& record) -> void {
    std::ranges::for_each(values_in(record) | std::views::reverse, [](const auto& held) static {
        auto* const rows = std::get_if<std::vector<Record>>(&held.value.get().held);
        std::ranges::for_each(borrowed(held.parameter.get().count > 0U ? rows : nullptr), [](std::vector<Record>& entries) static {
            const auto last = std::ranges::find_last_if(entries, [](const Record& entry) static { return !is_blank(entry); });
            entries.erase(last.empty() ? entries.begin() : std::next(last.begin()), entries.end());
        });
    });
}

// --- [ADDRESSES]

auto control_at(Record& record, const field_control& wanted) -> std::optional<Lane> {
    const auto size_of = [](const material_parameter& parameter) static { return entry_size(parameter, nullptr); };
    const auto values = values_in(record);
    const auto found = std::ranges::find_if(values, [&](const auto& held) {
        const auto end = held.seat.offset + size_of(held.parameter) * std::max(1U, held.parameter.get().count);
        return std::holds_alternative<std::vector<Control>>(held.value.get().held) && held.seat.list == wanted.rows && held.seat.row == (wanted.rows != 0U ? wanted.row : 0U)
               && wanted.offset >= held.seat.offset && wanted.offset < end;
    });
    const auto here = [&] -> std::optional<Lane> {
        const auto inside = wanted.offset - found->seat.offset;
        const auto word = parameter_scalar_size(found->parameter.get().scalar);
        auto& controls = std::get<std::vector<Control>>(found->value.get().held);
        return inside % word == 0U ? std::optional{Lane{.control = controls[inside / size_of(found->parameter)], .index = static_cast<std::uint32_t>(inside % size_of(found->parameter) / word)}}
                                   : std::nullopt;
    };
    return found != values.end() ? here() : std::nullopt;
}

// --- [FOLLOWING]

auto overlaps(const Follower& held, std::uint32_t first, std::uint32_t lanes) -> bool { return held.first < first + lanes && first < held.first + held.lanes; }

auto split(Control& held) -> void {
    std::vector<Follower> single{};
    std::ranges::for_each(held.followers, [&](const Follower& whole) {
        std::ranges::for_each(std::views::indices(whole.lanes), [&](std::uint32_t lane) {
            auto made = whole;
            made.first = whole.first + lane;
            made.lanes = 1U;
            made.lane = whole.lane == field_lane_each ? static_cast<field_lane>(lane) : whole.lane;
            std::ranges::for_each(made.response.knots, [&](Knot& knot) { knot.value = {knot.value[lane]}; });
            single.push_back(std::move(made));
        });
    });
    held.followers = std::move(single);
}

// --- [DECODING]

auto number(const glz::generic& value, const std::string& place, parameter_scalar scalar) -> std::expected<double, Refusal> {
    const auto* const held = value.get_if<double>();
    const auto kept = [&] { return stored(scalar, *held); };
    const double widest = scalar == parameter_scalar_float16 ? 65504.0 : double{std::numeric_limits<float>::max()};
    return held == nullptr          ? refused(material_refusal_unfit, place, std::format("is {}, no number", shown(value)))
           : !std::isfinite(kept()) ? refused(material_refusal_outside, place, std::format("is {}, more than its {} bits hold", shown(value), 8U * parameter_scalar_size(scalar)), {-widest, widest})
                                    : std::expected<double, Refusal>{kept()};
}

auto lane_of(const material_parameter& parameter, const glz::generic& value, const std::string& place) -> std::expected<double, Refusal> {
    const auto* const names = is_combined(parameter) ? value.get_if<glz::generic::array_t>() : nullptr;
    const auto sum = [&] {
        return data::outcomes::fold(std::views::indices(names->size()), std::int64_t{}, [&](std::int64_t held, std::size_t index) {
            return lane_of(parameter, (*names)[index], indexed(place, index)).transform([&](double one) { return held | static_cast<std::int64_t>(one); });
        }).transform([](std::int64_t held) static { return static_cast<double>(held); });
    };
    const auto* const text = value.get_if<std::string>();
    const auto cases = borrowed(parameter.cases, parameter.case_count);
    const auto choice = std::ranges::find_if(cases, [&](const material_case& held) { return text != nullptr && *text == held.name; });
    return names != nullptr        ? sum()
           : text == nullptr       ? number(value, place, parameter.scalar)
           : cases.empty()         ? refused(material_refusal_unfit, place, std::format("is {}, no number", shown(value)))
           : choice == cases.end() ? refused(material_refusal_unknown, place, std::format("is {}, no choice of it. {}", shown(value), offered(*text, cases_of(parameter))))
                                   : std::expected<double, Refusal>{static_cast<double>(choice->value)};
}

auto lanes_of(const material_parameter& parameter, const glz::generic& value, std::uint32_t lanes, const std::string& place) -> std::expected<std::array<double, 4U>, Refusal> {
    const auto* const row = is_combined(parameter) ? nullptr : value.get_if<glz::generic::array_t>();
    std::array<double, 4U> made{};
    const auto lane = [&](std::uint32_t index) {
        return lane_of(parameter, row != nullptr ? (*row)[index] : value, row != nullptr ? indexed(place, index) : place).transform([&](double held) { made[index] = held; });
    };
    return row != nullptr && row->size() != lanes ? refused(material_refusal_unfit, place, std::format("is {} and needs {} numbers", shown(value), lanes))
                                                  : each(std::views::indices(lanes), lane).transform([&] { return made; });
}

template <typename Enum>
auto choose(Enum& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
    const auto& cases = magic_enum::enum_values<Enum>();
    const auto* const text = value.get_if<std::string>();
    const auto* const number = value.get_if<double>();
    const auto counted = std::ranges::find_if(cases, [&](Enum one) { return number != nullptr && std::is_eq(static_cast<double>(std::to_underlying(one)) <=> *number); });
    const auto found = text != nullptr ? case_of<Enum>(*text) : counted != cases.end() ? std::optional{*counted} : std::nullopt;
    held = found.value_or(held);
    return found ? accepted() : refused(material_refusal_unknown, place, std::format("is {}. {}", shown(value), offered(text != nullptr ? *text : std::string{}, case_names<Enum>())));
}

auto write_name(std::string& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
    return write_text(held, value, place).and_then([&] {
        return value.is_null() || is_name(held) ? accepted() : refused(material_refusal_unfit, place, std::format("is {}. A name has no dot or bracket and is not empty", shown(value)));
    });
}

auto choosing(auto& held [[clang::lifetimebound]]) {
    return [&held](const glz::generic& value, const std::string& place) { return choose(held, value, place); };
}

template <typename Entry>
auto change_list(std::vector<Entry>& held, const glz::generic::object_t& changes, const std::string& place, const std::string& inserted, std::size_t most, auto name, const Entry& fresh, auto read)
    -> std::expected<void, Refusal> {
    return each(changes, [&](const auto& row) -> std::expected<void, Refusal> {
        const auto named = std::ranges::find(held, row.first, name);
        const auto index = named != held.end() ? std::optional{static_cast<std::size_t>(named - held.begin())} : index_of(row.first);
        const auto at = index ? indexed(place, *index) : joined(place, row.first);
        const bool inside = index && *index < held.size();
        const bool grows = index && *index <= held.size() && (*index == held.size() || inserted == at);
        const auto spot = held.begin() + static_cast<std::ptrdiff_t>(std::min(index.value_or(0U), held.size()));
        const auto add = [&] {
            auto entry = fresh;
            return read(entry, row.second, at, held.size()).transform([&] { held.insert(spot, std::move(entry)); });
        };
        return row.second.is_null() && inside ? accepted().transform([&] { held.erase(spot); })
               : grows && held.size() == most ? refused(material_refusal_outside, at, std::format("is one more than the {} that fit", most), {0.0, static_cast<double>(most)})
               : grows                        ? add()
               : inside                       ? read(*spot, row.second, at, *index)
                                              : refused(material_refusal_absent, at, std::format("is no entry of {}. {}", held.size(), offered(row.first, listed_names(held, name))));
    });
}

template <typename Held>
auto restored(Held& held, const Held* _Nullable usual, const std::string& place) -> std::expected<void, Refusal> {
    held = usual != nullptr ? *usual : held;
    return usual != nullptr ? accepted() : refused(material_refusal_absent, place, "stands on no preset to return to");
}

auto write_knots(Response& held, const material_parameter& parameter, std::uint32_t lanes, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
    const auto* const rows = value.get_if<glz::generic::array_t>();
    const auto* const changes = value.get_if<glz::generic::object_t>();
    const auto knot = [&](const glz::generic& item, const std::string& at) -> std::expected<Knot, Refusal> {
        const auto* const pair = item.get_if<glz::generic::array_t>();
        return pair == nullptr || pair->size() != 2U ? refused(material_refusal_unfit, at, std::format("is {}. A knot is [value of the field, value of the control]", shown(item)))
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
    const auto outcome = value.is_null()      ? accepted().transform([&] { held.knots.clear(); })
                         : rows != nullptr    ? replaced()
                         : changes != nullptr ? change_list(held.knots, *changes, place, {}, std::size_t{field_rows_limit}, unnamed, Knot{}, change)
                                              : refused(material_refusal_unfit, place, std::format("is {}, no list of knots", shown(value)));
    return outcome.and_then(
        [&] { return std::ranges::is_sorted(held.knots, {}, &Knot::at) ? accepted() : refused(material_refusal_unfit, place, "is out of order. Knots rise by the value of their field"); });
}

auto response_members(Response& held, const material_parameter& parameter, std::uint32_t lanes) -> std::vector<Object_member> {
    return {
        {.name = "knots", .read = [&held, &parameter, lanes](const glz::generic& value, const std::string& place) { return write_knots(held, parameter, lanes, value, place); }},
        {.name = "blend", .read = choosing(held.blend)},
        {.name = "measure", .read = choosing(held.measure)}
    };
}

auto traced(const std::string& path, const std::string& place) -> std::expected<glz::generic, Refusal> {
    const auto text = std::vector<std::uint8_t>(path.begin(), path.end());
    std::vector<field_waypoint> rows(field_path_read(text.data(), text.size(), nullptr, 0U).count);
    const auto reading = field_path_read(text.data(), text.size(), rows.data(), static_cast<std::uint32_t>(rows.size()));
    const auto lanes = [](packed_float3 at) static { return glz::generic(glz::generic::array_t{glz::generic(double{at.x}), glz::generic(double{at.y}), glz::generic(double{at.z})}); };
    const auto listed = [&](const field_waypoint& row) {
        glz::generic::object_t made{};
        made["position"] = lanes(row.position);
        made["facing"] = lanes(row.facing);
        made["pressure"] = glz::generic(double{row.pressure});
        made["from"] = glz::generic(static_cast<double>(row.from));
        made["smoothness"] = glz::generic(double{row.smoothness});
        return glz::generic(std::move(made));
    };
    return reading.stopped == 0U
               ? std::expected<glz::generic, Refusal>{glz::generic(rows | std::views::transform(listed) | std::ranges::to<glz::generic::array_t>())}
               : refused(material_refusal_unfit, place, std::format("is no SVG path data from letter {} on, {}", reading.stopped, quoted(path.substr(reading.stopped - 1U, longest_offer))));
}

auto spelled(const Definition& part, const glz::generic& value, const std::string& place) -> std::optional<std::expected<glz::generic, Refusal>> {
    const auto* const path = part.name == "field_waypoint" ? value.get_if<std::string>() : nullptr;
    const auto* const rows = value.get_if<glz::generic::array_t>();
    const bool alone = rows != nullptr && !rows->empty() && part.parameters.size() == 1U;
    const bool drawn = alone && part.parameters.front().kind == material_parameter_kind_entry && std::ranges::all_of(*rows, &glz::generic::is_string);
    const auto entry = [&](glz::generic only) {
        glz::generic::object_t made{};
        made[part.parameters.front().name] = std::move(only);
        return glz::generic(std::move(made));
    };
    const auto letters = [&](const glz::generic& row) {
        return row.get_string() | std::views::chunk_by([](char, char after) static { return (std::bit_cast<std::uint8_t>(after) & 0xC0U) == 0x80U; }) | std::views::transform([&](const auto& letter) {
            return entry(glz::generic(letter | std::ranges::to<std::string>()));
        }) | std::ranges::to<glz::generic::array_t>();
    };
    const auto numbers = [&] {
        const auto size = std::max(std::size_t{part.parameters.front().lanes}, 1UZ) * std::max(std::size_t{part.parameters.front().count}, 1UZ);
        return std::views::stride(std::views::indices(rows->size()), static_cast<std::ptrdiff_t>(size)) | std::views::transform([&, size](std::size_t first) {
            const auto held = std::span{*rows}.subspan(first, std::min(size, rows->size() - first));
            return entry(size == 1UZ ? held.front() : glz::generic(held | std::ranges::to<glz::generic::array_t>()));
        }) | std::ranges::to<glz::generic::array_t>();
    };
    return path != nullptr ? std::optional{traced(*path, place)}
           : drawn         ? std::optional{std::expected<glz::generic, Refusal>{glz::generic(*rows | std::views::transform(letters) | std::views::join | std::ranges::to<glz::generic::array_t>())}}
           : alone && std::ranges::all_of(*rows, &glz::generic::is_number) ? std::optional{std::expected<glz::generic, Refusal>{glz::generic(numbers())}}
                                                                           : std::nullopt;
}

auto standing_on(const Catalog& catalog, const Record& record, const Record* _Nullable inherited) -> std::optional<Record> {
    const auto given = inherited != nullptr ? std::optional{*inherited} : std::nullopt;
    return record.base.empty() || (given && given->base == record.base) ? given : preset_record(catalog, *record.definition, record.base);
}

struct Record_decoder {
    Decoder decoder;

    // --- [SOURCES]

    auto source(Source& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
        const auto* const name = value.get_if<std::string>();
        const auto named = [&] {
            held = {.name = *name};
            return name->empty() || is_name(*name) ? accepted() : refused(material_refusal_unfit, place, std::format("is {}, no name of a field", shown(value)));
        };
        const auto placed = [&] {
            const bool fresh = member(value, "stage").has_value();
            auto own = fresh || held.own.empty() ? Step{} : held.own.front();
            auto inner = decoder;
            inner.fields_only = true;
            return inner.step(own, value, place).transform([&] { held = {.own = {std::move(own)}}; });
        };
        return name != nullptr                                                      ? named()
               : value.is_object() && (member(value, "stage") || !held.own.empty()) ? placed()
               : value.is_object() && !held.name.empty() ? refused(material_refusal_unfit, place, std::format("follows {}, which is changed at fields.{}", quoted(held.name), held.name))
                                                         : refused(material_refusal_unfit, place, std::format("is {}. A field is its name or an object with a stage", shown(value)));
    }

    // --- [CONTROLS]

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
            return lanes_of(parameter, value, lanes, at).transform([&](const std::array<double, 4U>& kept) { std::ranges::copy(kept | std::views::take(lanes), numbers.begin() + first); });
        };
        const auto turn = [&](const glz::generic& value, const std::string& at) -> std::expected<void, Refusal> {
            const auto* const on = value.get_if<bool>();
            next.follows = on != nullptr ? *on : next.follows;
            return on != nullptr ? accepted() : refused(material_refusal_unfit, at, std::format("is {}, neither true nor false", shown(value)));
        };
        auto parts = response_members(next.response, parameter, lanes);
        parts.append_range(std::vector<Object_member>{
            {.name = "field", .read = drive},
            {.name = "lane", .read = choosing(next.lane)},
            {.name = "reach", .read = choosing(next.reach)},
            {.name = "value", .read = hold},
            {.name = "follows", .read = turn}
        });
        return read_object(stated, place, "a control", parts).and_then([&] -> std::expected<void, Refusal> {
            const bool sourced = !is_blank(next.source);
            const bool only_number = std::ranges::all_of(stated, [](const auto& row) static { return row.first == "value" || row.first == "follows"; });
            const auto keep = [&] {
                std::erase_if(held.followers, [&](const Follower& follower) { return overlaps(follower, first, lanes); });
                held.followers.insert(held.followers.end(), sourced && !ended ? 1U : 0U, next);
                std::ranges::sort(held.followers, {}, &Follower::first);
                held.lanes = numbers;
                std::ranges::for_each(held.lanes | std::views::drop(first) | std::views::take(sourced && !stated.contains("value") ? lanes : 0U),
                    [&](double& lane) { lane = fits(parameter, lane) && is_case(parameter, lane) ? lane : nearest(parameter, lane); });
                return accepted();
            };
            return sourced || ended || only_number ? keep() : refused(material_refusal_unfit, place, "names no field to follow");
        });
    }

    auto control(Control& held, const material_parameter& parameter, const glz::generic& value, const std::string& place, const Control* _Nullable standing) const -> std::expected<void, Refusal> {
        const auto* const text = value.get_if<std::string>();
        const auto* const row = is_combined(parameter) ? nullptr : value.get_if<glz::generic::array_t>();
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto driven = [](const glz::generic& field) static {
            glz::generic::object_t made{};
            made["field"] = field;
            return made;
        };
        const auto fixed = [&](std::uint32_t lane, const glz::generic& item, const std::string& at) {
            return lane_of(parameter, item, at).transform([&](double number) {
                std::erase_if(held.followers, [&](const Follower& follower) { return overlaps(follower, lane, 1U); });
                held.lanes[lane] = number;
                held.name.clear();
            });
        };
        const auto lane = [&](std::optional<std::size_t> index, const glz::generic& item, const std::string& at) -> std::expected<void, Refusal> {
            const auto place_in = static_cast<std::uint32_t>(index.value_or(0U));
            const auto inside = [&] {
                split(held);
                return item.is_object()                                 ? follow(held, parameter, item.get_object(), at, place_in, 1U)
                       : item.is_string() && parameter.case_count == 0U ? follow(held, parameter, driven(item), at, place_in, 1U)
                       : item.is_null() && standing != nullptr          ? fixed(place_in, glz::generic(standing->lanes[place_in]), at)
                                                                        : fixed(place_in, item, at);
            };
            return index && *index < parameter.lanes ? inside() : refused(material_refusal_absent, at, std::format("is no lane of {}", parameter.lanes));
        };
        const auto name = [&] { return accepted().transform([&] { held = {.name = *text}; }); };
        const bool names = parameter.kind == material_parameter_kind_entry || parameter.kind == material_parameter_kind_surface || parameter.kind == material_parameter_kind_word;
        const bool lanes_changed = object != nullptr && !object->empty() && object->begin()->first.starts_with('[');
        const bool complete = row != nullptr && (row->size() == parameter.lanes || (parameter.kind == material_parameter_kind_color && row->size() + 1U == parameter.lanes));
        return value.is_null()                                                                   ? restored(held, standing, place)
               : names && text != nullptr                                                        ? name()
               : names && object != nullptr && member(value, "value") && !member(value, "field") ? control(held, parameter, *member(value, "value"), place, standing)
               : names && object != nullptr                                                      ? refused(material_refusal_unfit, place, "names something and follows no field")
               : lanes_changed                                 ? each(*object, [&](const auto& item) { return lane(index_of(item.first), item.second, joined(place, item.first)); })
               : object != nullptr                             ? follow(held, parameter, *object, place, 0U, parameter.lanes)
               : text != nullptr && parameter.case_count == 0U ? follow(held, parameter, driven(value), place, 0U, parameter.lanes)
               : complete && parameter.lanes > 1U              ? each(std::views::indices(row->size()), [&](std::size_t index) { return lane(index, (*row)[index], indexed(place, index)); })
               : row != nullptr                                ? refused(material_refusal_unfit, place, std::format("is {} and needs {} numbers", shown(value), parameter.lanes))
                                                               : each(std::views::indices(parameter.lanes), [&](std::uint32_t index) { return fixed(index, value, place); });
    }

    auto controls(Value& owner, const material_parameter& parameter, const glz::generic& value, const std::string& place, const Value* _Nullable standing) const -> std::expected<void, Refusal> {
        auto& held = std::get<std::vector<Control>>(owner.held);
        const auto* const usual = standing != nullptr ? std::get_if<std::vector<Control>>(&standing->held) : nullptr;
        const auto* const row = value.get_if<glz::generic::array_t>();
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto element = [&](std::optional<std::size_t> index, const glz::generic& item, const std::string& at) {
            return index && *index < held.size() ? control(held[*index], parameter, item, at, usual != nullptr ? &(*usual)[*index] : nullptr)
                                                 : refused(material_refusal_absent, at, std::format("is no entry of {}", held.size()));
        };
        const auto replaced = [&] {
            held.assign(held.size(), Control{});
            return each(std::views::indices(row->size()), [&](std::size_t index) { return element(index, (*row)[index], indexed(place, index)); });
        };
        return parameter.count == 0U ? control(held.front(), parameter, value, place, usual != nullptr ? &usual->front() : nullptr)
               : value.is_null()     ? restored(held, usual, place)
               : row != nullptr      ? replaced()
               : object != nullptr   ? each(*object, [&](const auto& item) { return element(index_of(item.first), item.second, joined(place, item.first)); })
                                     : refused(material_refusal_unfit, place, std::format("is {}, no list of {}", shown(value), held.size()));
    }

    // --- [SLOTS]

    auto picture(Picture& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto file = [&](const glz::generic& stated, const std::string& at) { return write_text(held.path, stated, at); };
        return object != nullptr ? read_object(*object, place, "a picture", {{.name = "path", .read = file}, {.name = "content", .read = choosing(held.content)}}) : file(value, place);
    }

    auto answer(Response& held, const material_parameter& parameter, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto lanes = std::max(1U, parameter.lanes);
        return object != nullptr ? read_object(*object, place, "a response", response_members(held, parameter, lanes)) : write_knots(held, parameter, lanes, value, place);
    }

    auto guide(Guide& held, const material_parameter& parameter, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto lanes = std::max(1U, parameter.lanes);
        const material_parameter sized{.name = "extent", .least = 0.0, .most = std::numeric_limits<double>::infinity(), .lanes = 2U};
        const auto extent = [&](const glz::generic& item, const std::string& at) {
            return lanes_of(sized, item, 2U, at).transform([&](const std::array<double, 4U>& sides) { held.extent = {sides[0], sides[1]}; });
        };
        const auto drive = [&](const glz::generic& item, const std::string& at) {
            held.source = item.is_null() ? Source{} : held.source;
            return item.is_null() ? accepted() : source(held.source, item, at);
        };
        const auto constant = [&] { return lanes_of(parameter, value, lanes, place).transform([&](const std::array<double, 4U>& kept) { held = {.response = {.knots = {{.value = kept}}}}; }); };
        auto parts = response_members(held.response, parameter, lanes);
        parts.append_range(std::vector<Object_member>{{.name = "field", .read = drive}, {.name = "lane", .read = choosing(held.lane)}, {.name = "extent", .read = extent}});
        return object != nullptr ? read_object(*object, place, "a guide", parts) : value.is_string() ? drive(value, place) : constant();
    }

    // --- [LISTS]

    auto entries(Value& owner, const material_parameter& parameter, const Definition& part, const glz::generic& stated, const std::string& place, const Value* _Nullable standing) const
        -> std::expected<void, Refusal> {
        const auto drawing = spelled(part, stated, place);
        const glz::generic& value = drawing && *drawing ? **drawing : stated;
        auto& held = std::get<std::vector<Record>>(owner.held);
        const auto* const usual = standing != nullptr ? std::get_if<std::vector<Record>>(&standing->held) : nullptr;
        const auto most = parameter.count > 0U ? std::size_t{parameter.count} : std::size_t{field_rows_limit};
        const auto* const row = value.get_if<glz::generic::array_t>();
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto stands = [&](const Record& entry, std::size_t index)->const Record* _Nullable { return usual != nullptr ? entry_of(*usual, entry, index) : nullptr; };
        const auto replaced = [&] {
            const auto before = std::exchange(held, {});
            return each(std::views::indices(row->size()), [&](std::size_t index) {
                const auto& item = (*row)[index];
                const std::string name{text_in(item, "name")};
                const auto same = std::ranges::find_if(before, [&](const Record& entry) { return !name.empty() && entry.name == name; });
                const auto at = indexed(place, index);
                auto entry = same != before.end() ? *same : blank(part);
                return record(entry, item, at, stands(entry, index)).transform([&] { held.push_back(std::move(entry)); });
            });
        };
        const auto read = [&](Record& entry, const glz::generic& item, const std::string& at, std::size_t index) {
            return record(entry, item, at, index < held.size() ? stands(entry, index) : nullptr);
        };
        const auto change = [&] {
            const auto before = listed_names(held, &Record::name);
            return change_list(held, *object, place, decoder.inserted, most, &Record::name, blank(part), read).transform([&] {
                owner.stated = owner.stated || before != listed_names(held, &Record::name);
            });
        };
        const auto distinct = [&] {
            const auto named = held | std::views::transform(&Record::name) | std::views::filter([](const std::string& name) static { return !name.empty(); }) | std::ranges::to<std::vector>();
            const auto twice = std::ranges::find_if(named, [&](const std::string& name) { return std::ranges::count(named, name) > 1; });
            const auto first = [&] { return static_cast<std::size_t>(std::ranges::find(held, *twice, &Record::name) - held.begin()); };
            return twice == named.end() ? accepted() : refused(material_refusal_repeated, indexed(place, first()), std::format("is named {}, as another entry is", quoted(*twice)));
        };
        const bool named = !decoder.listed && (decoder.catalog.get().lists.contains(parameter.name) || std::ranges::any_of(part.parameters, is_title));
        const auto name = [&] {
            std::ranges::for_each(held, [&](Record& entry) { entry.name = named && entry.name.empty() && !std::ranges::contains(held, entry.base, &Record::name) ? entry.base : entry.name; });
        };
        const auto outcome = drawing && !*drawing ? std::expected<void, Refusal>{std::unexpected{drawing->error()}}
                             : value.is_null()    ? restored(held, usual, place)
                             : row != nullptr && row->size() > most
                                 ? refused(material_refusal_outside, place, std::format("has {} entries and {} fit", row->size(), most), {0.0, static_cast<double>(most)})
                             : row != nullptr    ? replaced()
                             : object != nullptr ? change()
                                                 : refused(material_refusal_unfit, place, std::format("is {}, no list of {}", shown(value), part.name));
        return outcome.and_then(distinct).transform(name);
    }

    // --- [RECORDS]

    auto value(Value& held, const material_parameter& parameter, const Definition* _Nullable part, const glz::generic& stated, const std::string& place, const Value* _Nullable standing) const
        -> std::expected<void, Refusal> {
        const auto* const object = stated.get_if<glz::generic::object_t>();
        const bool inner = part != nullptr && object != nullptr;
        const auto slot = [&]<typename Slot>(Slot& own, auto write) {
            const auto* const usual = standing != nullptr ? std::get_if<Slot>(&standing->held) : nullptr;
            const auto restore = [&] { return accepted().transform([&] { own = usual != nullptr ? *usual : Slot{}; }); };
            return stated.is_null() ? restore() : write(own);
        };
        const auto outcome =
            std::visit(Overloaded{
                           [&](std::vector<Control>&) { return controls(held, parameter, stated, place, standing); },
                           [&](std::vector<Record>& own) {
                               const auto* const usual = standing != nullptr ? std::get_if<std::vector<Record>>(&standing->held) : nullptr;
                               return is_list(parameter) ? entries(held, parameter, *part, stated, place, standing) : record(own.front(), stated, place, usual != nullptr ? &usual->front() : nullptr);
                           },
                           [&](Picture& own) { return slot(own, [&](Picture& into) { return picture(into, stated, place); }); },
                           [&](Guide& own) { return slot(own, [&](Guide& into) { return guide(into, parameter, stated, place); }); },
                           [&](Response& own) { return slot(own, [&](Response& into) { return answer(into, parameter, stated, place); }); },
                           [&](Source& own) { return slot(own, [&](Source& into) { return source(into, stated, place); }); }
                       },
                held.held);
        return outcome.transform([&] { held.stated = inner ? held.stated : !stated.is_null(); });
    }

    auto record(Record& held, const glz::generic& stated, const std::string& place, const Record* _Nullable standing) const -> std::expected<void, Refusal> {
        const auto& definition = *held.definition;
        held = text_in(stated, "stage") == definition.name ? blank(definition) : std::move(held);
        const bool untouched = is_blank(held);
        const glz::generic::object_t none{};
        const auto* const object = stated.is_string() ? &none : stated.get_if<glz::generic::object_t>();
        const auto preset = stated.is_string() ? std::optional{stated} : member(stated, "base").transform([](const glz::generic& base) static { return base; });
        const auto stand = [&] -> std::expected<void, Refusal> {
            const auto* const name = preset ? preset->get_if<std::string>() : nullptr;
            const auto found = name != nullptr && !decoder.listed ? preset_record(decoder.catalog, definition, *name) : std::nullopt;
            const auto lay = [&] {
                auto kept = std::exchange(held.name, {});
                held = *found;
                held.name = std::move(kept);
                std::ranges::for_each(borrowed(standing != nullptr && standing->base == held.base ? standing : nullptr), [&](const Record& usual) { state_changes(held, usual); });
                return accepted();
            };
            const auto based = [&](std::string_view base) { return accepted().transform([&] { held.base = base; }); };
            return !preset                                                   ? accepted()
                   : preset->is_null() || (name != nullptr && name->empty()) ? based({})
                   : name != nullptr && decoder.listed                       ? based(*name)
                   : found                                                   ? lay()
                                                                             : refused(material_refusal_unknown,
                                                                                   joined(place, "base"),
                                                                                   std::format("is {}, no preset of {}. {}",
                                                                                       shown(*preset),
                                                                                       definition.name,
                                                                                       offered(name != nullptr ? *name : std::string{}, listed_names(definition.presets, &material_preset::name))));
        };
        const auto change = [&] -> std::expected<void, Refusal> {
            const auto own = standing_on(decoder.catalog, held, standing);
            const auto* const stands = own ? &*own : standing;
            const bool entry = definition.role == material_role_part;
            std::vector<std::size_t> touched{};
            const auto key = [&](const auto& row) -> std::expected<void, Refusal> {
                const auto at = joined(place, row.first);
                const auto found = std::ranges::find(definition.parameters, row.first, [](const material_parameter& parameter) static { return std::string_view{parameter.name}; });
                const auto index = static_cast<std::size_t>(found - definition.parameters.begin());
                const auto write = [&] {
                    touched.push_back(index);
                    return value(held.values[index], *found, definition.parts[index], row.second, at, stands != nullptr ? &stands->values[index] : nullptr);
                };
                const auto kind = [&] {
                    return text_in(stated, "stage") == definition.name ? accepted()
                                                                       : refused(material_refusal_unfit, place, std::format("holds a {}, and {} was written", definition.name, shown(row.second)));
                };
                return row.first == "base" || row.first == "stated"                         ? accepted()
                       : row.first == "stage"                                               ? kind()
                       : row.first == "name" && !(decoder.listed && row.second.is_number()) ? (entry ? write_text : write_name)(held.name, row.second, at)
                       : row.first == "source"                                              ? write_text(held.source, row.second, at)
                       : found != definition.parameters.end() && is_supplied(*found)        ? refused(material_refusal_unfit, at, "is filled by the operation and takes no value")
                       : found != definition.parameters.end()
                           ? write()
                           : refused(material_refusal_unknown,
                                 at,
                                 std::format("is no control of {}. {}", definition.name, offered(row.first, listed_names(definition.parameters, &material_parameter::name))));
            };
            const auto settle = [&] {
                std::ranges::for_each(std::views::indices(untouched && (decoder.listed || held.base.empty()) && !object->empty() ? held.values.size() : 0UZ), [&](std::size_t index) {
                    auto* const controls_held = std::get_if<std::vector<Control>>(&held.values[index].held);
                    const auto& parameter = definition.parameters[index];
                    const bool open = controls_held != nullptr && parameter.count == 0U && !std::ranges::contains(touched, index);
                    std::ranges::for_each(open ? std::span{*controls_held} : std::span<Control>{}, [&](Control& own_control) {
                        std::ranges::for_each(
                            own_control.lanes | std::views::take(parameter.lanes), [&](double& lane) { lane = fits(parameter, lane) && is_case(parameter, lane) ? lane : nearest(parameter, lane); });
                    });
                });
                const auto places = rows_in(stated, "stated") | std::views::transform([](const glz::generic& item) static {
                    const auto* const text = item.get_if<std::string>();
                    return text != nullptr ? *text : std::string{};
                }) | std::ranges::to<std::vector>();
                std::ranges::for_each(borrowed(object->contains("stated") ? &held : nullptr), [&](Record& own_record) { state_only(own_record, places); });
            };
            return each(*object, key).transform(settle);
        };
        const auto restore = [&] {
            auto name = held.name;
            return restored(held, standing, place).transform([&] { held.name = std::move(name); });
        };
        return stated.is_null()    ? restore()
               : object == nullptr ? refused(material_refusal_unfit, place, std::format("is {}, neither a preset of {} nor its controls", shown(stated), definition.name))
                                   : stand().and_then(change);
    }
};

// --- [BYTES]

struct Writer {
    std::reference_wrapper<const Numbering> numbering;
    bool limited{true};
    Record_bytes made{};
    std::vector<const Control*> unlisted{};

    auto listed(std::span<const std::byte> bytes, const Address& at) -> std::size_t {
        const void* const first = made.lists.emplace_back(bytes | std::ranges::to<std::vector>()).data();
        put(made.at(at), first);
        made.links.push_back({.block = at.list, .offset = at.offset, .target = made.lists.size()});
        return made.lists.size();
    }

    auto knots(const Response& response, const material_parameter& parameter, std::uint32_t lanes, const std::string& place) const -> std::expected<std::vector<field_knot>, Refusal> {
        auto rows = response.knots | std::views::transform([](const Knot& knot) static {
            const auto lane = [&](std::size_t index) { return static_cast<float>(knot.value[index]); };
            return field_knot{.at = knot.at, .value = {.x = lane(0U), .y = lane(1U), .z = lane(2U), .w = lane(3U)}};
        }) | std::ranges::to<std::vector>();
        return each(std::views::enumerate(response.knots), [&](const auto& row) {
            const auto& [index, knot] = row;
            return each(
                std::views::indices(limited ? lanes : 0U), [&](std::uint32_t lane) { return allowed(parameter, knot.value[lane], indexed(indexed(place, static_cast<std::size_t>(index)), 1U)); });
        }).transform([&] { return std::move(rows); });
    }

    auto answer(const Response& response, const material_parameter& parameter, const std::string& place, const Address& at) -> std::expected<void, Refusal> {
        return knots(response, parameter, std::max(1U, parameter.lanes), place).transform([&](const std::vector<field_knot>& rows) {
            put(made.at(at), field_response{.knots = {.first = nullptr, .count = static_cast<std::uint32_t>(rows.size()), .offset = 0U}, .blend = response.blend, .measure = response.measure});
            std::ranges::for_each(borrowed(rows.empty() ? nullptr : &rows), [&](const std::vector<field_knot>& stated) { listed(std::as_bytes(std::span{stated}), at); });
        });
    }

    static auto allowed(const material_parameter& parameter, double value, const std::string& place) -> std::expected<void, Refusal> {
        const auto unit = std::string_view{parameter.code} == "1" || std::string_view{parameter.code}.empty() ? std::string{} : std::format(" {}", parameter.code);
        const auto [least, most] = parameter.case_count > 0U ? std::ranges::minmax(borrowed(parameter.cases, parameter.case_count) | std::views::transform(&material_case::value))
                                                             : std::ranges::min_max_result<std::int64_t>{};
        return !is_case(parameter, value) ? refused(material_refusal_outside,
                                                place,
                                                std::format("is {}, no choice of it. {}", printed_number(value), offered({}, cases_of(parameter))),
                                                {static_cast<double>(least), static_cast<double>(most)})
               : !fits(parameter, value)  ? refused(material_refusal_outside,
                                                place,
                                                std::format("is {}{}, outside {} to {}", printed_number(value), unit, printed_number(parameter.least), printed_number(parameter.most)),
                                                {parameter.least, parameter.most})
                                          : accepted();
    }

    auto control(const Control& held, const material_parameter& parameter, const std::string& place, const Address& at, const Row& row, const Scope& scope) -> std::expected<void, Refusal> {
        const auto word = parameter_scalar_size(parameter.scalar);
        const auto write = [&](std::uint32_t lane, double value) {
            with_scalar(parameter.scalar, [&]<typename Number> { put(made.at({.list = at.list, .offset = at.offset + lane * word}), static_cast<Number>(value)); });
        };
        const auto named = [&] -> std::expected<void, Refusal> {
            const auto entry = [&] -> std::expected<std::uint32_t, Refusal> {
                const auto around = entry_names(parameter, scope);
                const auto names = around.value_or(std::vector<std::string>{});
                const auto found = std::ranges::find(names, held.name);
                unlisted.insert(unlisted.end(), around ? 0U : 1U, &held);
                return !around                ? std::expected<std::uint32_t, Refusal>{0U}
                       : found != names.end() ? std::expected<std::uint32_t, Refusal>{static_cast<std::uint32_t>(found - names.begin() + 1)}
                                              : refused(material_refusal_unknown, place, std::format("is {}, no entry of {}. {}", quoted(held.name), parameter.part, offered(held.name, names)));
            };
            const auto spoken = [&] -> std::expected<std::uint32_t, Refusal> {
                unlisted.insert(unlisted.end(), is_title(parameter) ? 0U : 1U, &held);
                return word_number(held.name);
            };
            const auto number = [&] {
                return parameter.kind == material_parameter_kind_surface ? numbering.get().surface(held.name, place) : parameter.kind == material_parameter_kind_word ? spoken() : entry();
            };
            return (limited ? number() : std::expected<std::uint32_t, Refusal>{number().value_or(0U)}).transform([&](std::uint32_t found) { write(0U, found); });
        };
        const auto lane = [&](std::uint32_t index) {
            return (limited ? allowed(parameter, held.lanes[index], parameter.lanes > 1U ? indexed(place, index) : place) : accepted()).transform([&] { write(index, held.lanes[index]); });
        };
        const auto followed = [&](const Follower& follower) -> std::expected<void, Refusal> {
            const auto spot = parameter.lanes == follower.lanes ? place : indexed(place, follower.first);
            const auto field = joined(spot, "field");
            const auto offset = at.offset - row.start + follower.first * word;
            const bool once = (parameter.flags & (material_parameter_flags_piece | material_parameter_flags_surface)) != 0U;
            const bool whole = follower.reach == field_reach_surface || (once && ((parameter.flags | row.flags) & material_parameter_flags_surface) != 0U);
            const auto reach = whole ? field_reach_surface : once ? field_reach_piece : follower.reach;
            const auto fitting = [&](std::uint32_t number) -> std::expected<std::uint32_t, Refusal> {
                const auto laid = numbering.get().fields();
                const auto reads = reads_of(laid, number);
                const auto refuse = [&](std::string_view needs, std::uint32_t reader, std::string_view reading) {
                    return refused(material_refusal_unfit, spot, std::format("{}, and {} reads {}", needs, laid[reader - 1U].place, reading));
                };
                const auto measure = follower.response.measure;
                return at.list != 0U && varies(laid, number)
                           ? refused(material_refusal_unfit, field, "varies over the surface. One list serves the whole surface, so its controls follow what is the same all over")
                       : whole && reads.reader != 0U                         ? refuse("takes one number for the whole surface", reads.reader, "the surface or its pieces")
                       : reach == field_reach_piece && reads.uneven != 0U    ? refuse("takes one number for a whole piece", reads.uneven, "what changes inside one. Follow the field that formed it")
                       : measure == field_measure_piece                      ? refused(material_refusal_unfit, spot, "has a knot at a share of the pieces, which no bake counts yet")
                       : measure == field_measure_area && reads.reader != 0U ? refuse("has a knot at a share of the surface, measured before there is one", reads.reader, "the surface or its pieces")
                                                                             : std::expected<std::uint32_t, Refusal>{number};
            };
            const auto keep = [&](std::uint32_t number) {
                return knots(follower.response, parameter, follower.lanes, joined(spot, "knots")).transform([&](const std::vector<field_knot>& rows) {
                    const auto bytes = std::as_bytes(std::span{rows});
                    const void* const first = rows.empty() ? nullptr : made.lists.emplace_back(bytes | std::ranges::to<std::vector>()).data();
                    (follower.follows ? made.control_lists : made.held_lists).push_back(rows.empty() ? 0UZ : made.lists.size());
                    (follower.follows ? made.controls : made.held)
                        .push_back({
                            .response =
                                {.knots = {.first = static_cast<const field_knot*>(first), .count = static_cast<std::uint32_t>(rows.size()), .offset = 0U},
                                    .blend = follower.response.blend,
                                    .measure = follower.response.measure},
                            .field = number,
                            .lane = follower.lane,
                            .reach = reach,
                            .offset = static_cast<std::uint32_t>(offset),
                            .lanes = follower.lanes,
                            .scalar = parameter.scalar,
                            .rows = row.list,
                            .row = row.index,
                        });
                });
            };
            return at.list != 0U && row.list == 0U ? refused(material_refusal_unfit, spot, "lies in a list inside a list, where no control follows a field")
                                                   : numbering.get().field(follower.source, field).and_then(fitting).and_then(keep);
        };
        return !held.name.empty() ? named()
                                  : each(std::views::indices(parameter.lanes), lane).and_then([&] { return each(limited ? std::span{held.followers} : std::span<const Follower>{}, followed); });
    }

    auto record(const Record& held, const std::string& place, const Address& at, const Row& row, const Scope* _Nullable around) -> std::expected<void, Refusal> {
        const Scope scope{.record = &held, .around = around};
        const auto& definition = *held.definition;
        const bool absent = around != nullptr && is_blank(held);
        return each(std::views::indices(absent ? 0UZ : held.values.size()), [&](std::size_t index) {
            const auto& parameter = definition.parameters[index];
            const auto* const part = definition.parts[index];
            const auto spot = joined(place, parameter.name);
            const Address own{.list = at.list, .offset = at.offset + parameter.offset};
            const auto controls = [&](const std::vector<Control>& stated) {
                const std::array title{Control{.name = held.name}};
                const auto titled = is_title(parameter) && !held.name.empty() ? std::span<const Control>{title} : std::span<const Control>{stated};
                return each(std::views::enumerate(titled), [&](const auto& item) -> std::expected<void, Refusal> {
                    const auto& [entry, one] = item;
                    const auto number = static_cast<std::size_t>(entry);
                    const Address there{.list = own.list, .offset = own.offset + number * entry_size(parameter, nullptr)};
                    return parameter.count > 0U && is_blank(one) ? accepted() : control(one, parameter, is_list(parameter) ? indexed(spot, number) : spot, there, row, scope);
                });
            };
            const auto parts = [&](const std::vector<Record>& held_records) {
                const bool list = parameter.kind == material_parameter_kind_rows;
                const auto target = list ? listed(std::vector<std::byte>(held_records.size() * part->size), own) : own.list;
                std::ranges::for_each(borrowed(list ? &held_records : nullptr),
                    [&](const std::vector<Record>& entries) { put(made.at({.list = own.list, .offset = own.offset + sizeof(void*)}), static_cast<std::uint32_t>(entries.size())); });
                return each(std::views::enumerate(held_records), [&](const auto& item) {
                    const auto& [entry, one] = item;
                    const auto number = static_cast<std::size_t>(entry);
                    const auto start = number * part->size;
                    const auto numbered = is_list(parameter) ? indexed(spot, number) : spot;
                    const Row own_row{.list = static_cast<std::uint32_t>(own.offset) + 1U, .index = static_cast<std::uint32_t>(number), .start = start};
                    auto inside = !list ? row : at.list == 0U ? own_row : Row{};
                    inside.flags = row.flags | parameter.flags;
                    return record(one, numbered, {.list = target, .offset = list ? start : own.offset + start}, inside, &scope);
                });
            };
            const auto field = [&](const Source& from, const std::string& stated) {
                return limited && !is_blank(from) ? numbering.get().field(from, stated) : std::expected<std::uint32_t, Refusal>{0U};
            };
            const auto picture = [&](const Picture& slot) {
                const auto bind = [&] {
                    const auto& text = made.texts.emplace_back(slot.path);
                    put(made.at(own), field_picture_slot{.texture = slot.texture, .path = text.c_str(), .content = slot.content, .slot = 0U});
                    made.pictures.push_back({.place = spot, .at = own});
                    return accepted();
                };
                return !slot.path.empty() || slot.texture != nullptr || reads_picture(definition.name, made.at(at)) ? bind() : accepted();
            };
            const auto guide = [&](const Guide& slot) {
                const auto bare = [&](std::uint32_t number) -> std::expected<std::uint32_t, Refusal> {
                    const auto laid = numbering.get().fields();
                    const auto reader = reads_of(laid, number).reader;
                    return reader != 0U ? refused(material_refusal_unfit, spot, std::format("is drawn before there is a surface, and {} reads one or its pieces", laid[reader - 1U].place))
                                        : std::expected<std::uint32_t, Refusal>{number};
                };
                return field(slot.source, joined(spot, "field")).and_then(bare).and_then([&](std::uint32_t number) {
                    const auto side = [&](std::size_t axis) { return static_cast<float>(slot.extent[axis]); };
                    put(made.at(own), material_guide{.field = number, .lane = slot.lane, .extent = {.x = side(0U), .y = side(1U)}});
                    return answer(slot.response, parameter, joined(spot, "knots"), {.list = own.list, .offset = own.offset + __builtin_offsetof(material_guide, response)});
                });
            };
            const auto response = [&](const Response& slot) { return answer(slot, parameter, joined(spot, "knots"), own); };
            const auto source = [&](const Source& from) { return field(from, spot).transform([&](std::uint32_t number) { put(made.at(own), number); }); };
            return std::visit(Overloaded{controls, parts, picture, guide, response, source}, held.values[index].held);
        });
    }
};

// --- [LISTED_PRESETS]

auto look_json(const Catalog& catalog, const Definition& definition, const glz::generic& row, const std::string& place) -> glz::generic::object_t {
    const auto stated = [&](std::string_view group, const std::string& at) {
        return member(row, group).and_then([&](const glz::generic& held) { return member(held, at).transform([](const glz::generic& found) static { return found; }); });
    };
    const auto number = [](const glz::generic& held) static {
        const auto* const lanes = held.get_if<glz::generic::array_t>();
        return lanes != nullptr && lanes->size() == 1U ? lanes->front() : held;
    };
    const auto leaf = [&](const material_parameter& parameter, const std::string& at) {
        const auto driven = [&](glz::generic held) {
            const auto field = member(held, "field").transform([&](const glz::generic& driver) {
                const auto stage = text_in(driver, "stage");
                auto made = catalog.record(stage).transform([&](const Definition& type) { return look_json(catalog, type, driver, {}); }).value_or(glz::generic::object_t{});
                set(made, "stage", text_json(stage));
                return glz::generic(std::move(made));
            });
            set(held.get_object(), "field", field);
            return parameter.kind == material_parameter_kind_field ? field.value_or(glz::generic{}) : held;
        };
        const auto lanes = [&](const glz::generic& followers) {
            const auto fixed = stated("values", at).value_or(glz::generic(glz::generic::array_t(parameter.lanes, glz::generic(0.0))));
            const auto following = std::views::indices(parameter.lanes)
                                   | std::views::transform([&](std::uint32_t lane) { return member(followers, indexed(at, lane)).transform(driven); })
                                   | std::ranges::to<std::vector>();
            return std::ranges::any_of(following, [](const auto& lane) static { return lane.has_value(); })
                       ? std::optional{glz::generic(std::views::zip_transform([](const auto& lane, const glz::generic& held) static { return lane.value_or(held); }, following, fixed.get_array())
                                                    | std::ranges::to<glz::generic::array_t>())}
                       : std::nullopt;
        };
        const auto each_lane = parameter.lanes > 1U ? member(row, "follows").and_then(lanes) : std::nullopt;
        return each_lane.or_else([&] { return stated("names", at); })
            .or_else([&] { return stated("values", at).transform(number); })
            .or_else([&] { return stated("follows", at).transform(driven); })
            .or_else([&] { return stated("responses", at); })
            .or_else([&] { return stated("pictures", at); });
    };
    const auto one = [&](const material_parameter& parameter, const Definition* _Nullable part, const std::string& at) {
        const auto inner = [&] -> std::optional<glz::generic> {
            auto made = look_json(catalog, *part, row, at);
            set(made, "name", stated("names", at));
            return made.empty() ? std::nullopt : std::optional{glz::generic(std::move(made))};
        };
        return part != nullptr ? inner() : leaf(parameter, at);
    };
    const auto counted = [&](const material_parameter& parameter, const Definition* _Nullable part, const std::string& at) {
        const auto together = stated("values", at);
        const auto lanes = [&](std::uint32_t index) {
            return together.and_then([&](const glz::generic& all) {
                auto own = all.get_array() | std::views::drop(index * parameter.lanes) | std::views::take(parameter.lanes) | std::ranges::to<glz::generic::array_t>();
                return own.empty() ? std::nullopt : std::optional{number(glz::generic(std::move(own)))};
            });
        };
        const auto entries = std::views::indices(parameter.count)
                             | std::views::transform([&](std::uint32_t index) { return one(parameter, part, indexed(at, index)).or_else([&] { return lanes(index); }); })
                             | std::ranges::to<std::vector>();
        const auto absent = part != nullptr ? glz::generic(glz::generic::object_t{}) : glz::generic(0.0);
        return std::ranges::any_of(entries, [](const auto& entry) static { return entry.has_value(); })
                   ? std::optional{glz::generic(entries | std::views::transform([&](const auto& entry) { return entry.value_or(absent); }) | std::ranges::to<glz::generic::array_t>())}
                   : std::nullopt;
    };
    const auto rows = [&](const Definition& part, const std::string& at) {
        return stated("rows", at).transform([&](const glz::generic& entries) {
            return glz::generic(entries.get_array() | std::views::transform([&](const glz::generic& entry) {
                auto made = look_json(catalog, part, entry, {});
                set(made, "name", text_json(text_in(entry, "name")));
                return glz::generic(std::move(made));
            }) | std::ranges::to<glz::generic::array_t>());
        });
    };
    glz::generic::object_t made{};
    set(made, "base", stated("bases", place));
    std::ranges::for_each(members(definition), [&](const auto& item) {
        const auto& [parameter, part] = item;
        const auto at = joined(place, parameter.name);
        set(made,
            parameter.name,
            is_supplied(parameter)                           ? std::nullopt
            : parameter.kind == material_parameter_kind_rows ? rows(*part, at)
            : parameter.count > 0U                           ? counted(parameter, part, at)
                                                             : one(parameter, part, at));
    });
    return made;
}

struct Preset_fields {
    std::reference_wrapper<const Catalog> catalog;
    std::vector<Node> nodes{};

    auto number(const Source& held, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        const auto placed = [&](const Step& own) {
            return node_of(catalog, own.record, place, numbering()).transform([&](Node made) {
                nodes.push_back(std::move(made));
                return static_cast<std::uint32_t>(nodes.size());
            });
        };
        return held.own.empty() ? std::expected<std::uint32_t, Refusal>{0U} : placed(held.own.front());
    }

    auto numbering() -> Numbering {
        return {
            .field = [this](const Source& held, const std::string& place) { return number(held, place); },
            .surface = [](const std::string&, const std::string&) static { return std::expected<std::uint32_t, Refusal>{0U}; },
            .fields = [this] { return std::span<const Node>{nodes}; },
        };
    }
};

// --- [STANDARDS]

auto standard_of(const Catalog& catalog, const Record& record, const Record* _Nullable inherited) -> std::optional<Record> {
    auto start = standing_on(catalog, record, inherited);
    const bool stands = start.has_value();
    auto made = std::move(start).value_or(blank(*record.definition));
    bool inner = false;
    std::ranges::for_each(std::views::zip(record.definition->parameters, record.values, made.values), [&](const auto& row) {
        const auto& [parameter, own, usual] = row;
        const auto* const parts = std::get_if<std::vector<Record>>(&own.held);
        const auto count = parts != nullptr && !is_list(parameter) ? parts->size() : 0UZ;
        std::ranges::for_each(std::views::indices(count), [&](std::size_t index) {
            auto& held = std::get<std::vector<Record>>(usual.held);
            auto nested = standard_of(catalog, (*parts)[index], stands ? &held[index] : nullptr);
            inner = inner || nested.has_value();
            held[index] = std::move(nested).value_or(held[index]);
        });
    });
    return stands || inner ? std::optional{std::move(made)} : std::nullopt;
}

auto refreshed(const Catalog& catalog, const Record& record, const Record* _Nullable inherited) -> Record {
    const auto today = standing_on(catalog, record, inherited);
    const auto* const usual = today ? &*today : inherited;
    auto made = record;
    std::ranges::for_each(std::views::zip(record.definition->parameters, std::views::indices(record.values.size())), [&](const auto& row) {
        const auto& [parameter, index] = row;
        const auto& own = record.values[index];
        const auto* const stands = usual != nullptr ? &usual->values[index] : nullptr;
        const auto* const parts = std::get_if<std::vector<Record>>(&own.held);
        const auto* const usual_parts = stands != nullptr ? std::get_if<std::vector<Record>>(&stands->held) : nullptr;
        const auto nested = [&] {
            auto rows = !own.stated && usual_parts != nullptr && is_list(parameter) ? *usual_parts : *parts;
            std::ranges::for_each(std::views::indices(rows.size()), [&](std::size_t entry) {
                const auto* const mine = entry_of(*parts, rows[entry], entry);
                rows[entry] = mine != nullptr ? refreshed(catalog, *mine, usual_parts != nullptr ? entry_of(*usual_parts, *mine, entry) : nullptr) : rows[entry];
            });
            return Value{.held = std::move(rows), .stated = own.stated};
        };
        made.values[index] = parts != nullptr ? nested() : own.stated || stands == nullptr ? own : *stands;
    });
    return made;
}

}

// --- [PLACES]

auto index_of(std::string_view token) -> std::optional<std::size_t> {
    const auto digits = token.size() > 2U && token.starts_with('[') && token.ends_with(']') ? token.substr(1U, token.size() - 2U) : std::string_view{};
    std::size_t index{};
    const auto held = std::from_chars(std::to_address(digits.begin()), std::to_address(digits.end()), index);
    return !digits.empty() && held.ec == std::errc{} && held.ptr == std::to_address(digits.end()) ? std::optional{index} : std::nullopt;
}

// --- [REFUSING]

auto refused(material_refusal kind, const std::string& place, std::string_view reason, std::array<double, 2U> limits) -> std::unexpected<Refusal> {
    const auto cause = kind == material_refusal_unknown || kind == material_refusal_absent ? Cause::missing : Cause::invalid;
    return std::unexpected{Refusal{{.cause = cause, .message = std::format("{} {}", place.empty() ? "the design" : place, reason), .place = place}, kind, limits}};
}

auto offered(std::string_view wanted, std::vector<std::string> names) -> std::string {
    std::erase(names, std::string{});
    const auto listed = [&](std::string_view opening) {
        return names.empty() ? std::string{"Nothing fits"} : std::format("{}: {}", opening, names | std::views::join_with(std::string_view{", "}) | std::ranges::to<std::string>());
    };
    const auto closest = [&] {
        std::ranges::stable_sort(names, {}, [&](const std::string& name) { return distance(wanted, name); });
        names.resize(nearest_offers);
        return listed("Nearest");
    };
    return names.size() > longest_offer ? closest() : listed("Fits");
}

// --- [OBJECTS]

auto shown(const glz::generic& value) -> std::string {
    const auto whole = value.dump().value_or(std::string{});
    return whole.size() > 64U ? whole.substr(0U, 61U) + "..." : whole;
}

auto word_number(std::string_view word) -> std::uint32_t {
    const auto held = std::ranges::fold_left(word, 0U, [](std::uint32_t sum, char byte) static { return sum * 31U + std::bit_cast<std::uint8_t>(byte); });
    return held != 0U ? held : 1U;
}

auto is_name(std::string_view text) -> bool { return !text.empty() && !text.contains('.') && !text.contains('[') && !text.contains(']'); }

auto write_text(std::string& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
    const auto* const text = value.get_if<std::string>();
    held = text != nullptr ? *text : std::string{};
    return text != nullptr || value.is_null() ? accepted() : refused(material_refusal_unfit, place, std::format("is {}, no text", shown(value)));
}

auto read_object(const glz::generic::object_t& stated, const std::string& place, std::string_view whole, const std::vector<Object_member>& known) -> std::expected<void, Refusal> {
    return each(stated, [&](const auto& row) -> std::expected<void, Refusal> {
        const auto at = joined(place, row.first);
        const auto found = std::ranges::find(known, row.first, &Object_member::name);
        const auto names = [&] { return known | std::views::transform(&Object_member::name) | std::views::join_with(std::string_view{", "}) | std::ranges::to<std::string>(); };
        return found != known.end() ? found->read(row.second, at) : refused(material_refusal_unknown, at, std::format("is no part of {}. Fits: {}", whole, names()));
    });
}

// --- [NODES]

auto name_in(const material_node& node) -> std::string {
    const auto rows = borrowed(node.entries, node.entry_count);
    const auto whole = std::ranges::find_if(rows, [](const material_entry& row) static { return *row.place == '\0' && row.name != nullptr; });
    return whole != rows.end() ? std::string{whole->name} : std::string{};
}

// --- [DECODER]

auto Decoder::step(Step& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
    const auto* const object = value.get_if<glz::generic::object_t>();
    const auto stage = member(value, "stage");
    const auto chain = fields_only ? std::nullopt : member(value, "chain");
    const auto wanted = std::string{text_in(value, "stage")};
    const auto definition = catalog.get().record(wanted);
    const auto usable = [&](const Definition& found) { return found.role != material_role_part && (found.role == material_role_field) == fields_only; };
    const auto names = [&] { return listed_names(catalog.get().records | std::views::filter(usable), &Definition::name); };
    const auto begin = [&] -> std::expected<void, Refusal> {
        const auto lay = [&] {
            const bool alone = std::ranges::all_of(*object, [](const auto& row) static { return row.first == "stage" || row.first == "name" || row.first == "on" || row.first == "with"; });
            const auto usual = alone && !definition->presets.empty() ? preset_record(catalog, *definition, definition->presets.front().name) : std::nullopt;
            held = {.record = usual.value_or(blank(*definition))};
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
            return is_name(*name) ? accepted() : refused(material_refusal_unfit, at, std::format("is {}, no name of a surface", shown(stated)));
        };
        const auto branch = [&] {
            auto next = into && into->surface.empty() ? *into : Input{};
            const bool one = member(stated, "stage") || member(stated, "chain");
            return steps(next.steps, one ? glz::generic(glz::generic::array_t{stated}) : stated, at).transform([&] { into = std::move(next); });
        };
        return stated.is_null() ? reset() : name != nullptr ? named() : branch();
    };
    const auto handed = [&](const glz::generic& stated, const std::string& at) -> std::expected<void, Refusal> {
        const auto* const rows = stated.get_if<glz::generic::object_t>();
        const auto one = [&](const auto& row) -> std::expected<void, Refusal> {
            const auto drop = [&] { return accepted().transform([&] { held.handed.erase(row.first); }); };
            return row.second.is_null() ? drop() : Record_decoder{*this}.source(held.handed[row.first], row.second, joined(at, row.first));
        };
        return rows != nullptr ? each(*rows, one) : refused(material_refusal_unfit, at, std::format("is {}, no fields for the chain", shown(stated)));
    };
    const auto repeated = [&](const glz::generic& stated, const std::string& at) -> std::expected<void, Refusal> {
        const material_parameter times{.name = "times", .code = "1", .least = 1.0, .most = 1024.0, .scalar = parameter_scalar_uint32, .lanes = 1U};
        const auto count = [&](const glz::generic& item, const std::string& spot) {
            return lane_of(times, item, spot).and_then([&](double number) { return Writer::allowed(times, number, spot).transform([&] { held.repeat.times = static_cast<std::uint32_t>(number); }); });
        };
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
            glz::generic::object_t kept{};
            std::ranges::for_each(*object | std::views::filter([this](const auto& row) { return !std::ranges::contains(std::span{step_words}.first(fields_only ? 2U : 4U), row.first); }),
                [&](const auto& row) { kept[row.first] = row.second; });
            return kept.empty() ? accepted() : Record_decoder{*this}.record(held.record, glz::generic(std::move(kept)), place, nullptr);
        };
        return branch(held.on, "on").and_then([&] { return branch(held.with, "with"); }).and_then(rest);
    };
    const auto change = [&] { return held.chain.empty() ? formed() : laid(); };
    return object == nullptr ? refused(material_refusal_unfit, place, std::format("is {}, no {}", shown(value), fields_only ? "field" : "stage or chain"))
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
    const auto name = [](const Step& one) static { return one.record.name; };
    const auto read = [&](Step& into, const glz::generic& item, const std::string& at, std::size_t) { return step(into, item, at); };
    return value.is_null()     ? accepted().transform([&] { held.clear(); })
           : rows != nullptr   ? replaced()
           : object != nullptr ? change_list(held, *object, place, inserted, std::numeric_limits<std::size_t>::max(), name, Step{}, read)
                               : refused(material_refusal_unfit, place, std::format("is {}, no list of stages", shown(value)));
}

auto Decoder::rows(std::vector<Step>& held, const std::string& record, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
    const auto part = catalog.get().record(record);
    const auto usable = [](const Definition& one) static { return one.role == material_role_part; };
    const auto read = [&] {
        Value owner{.held = held | std::views::transform(&Step::record) | std::ranges::to<std::vector>()};
        return Record_decoder{*this}.entries(owner, {.name = record.c_str(), .kind = material_parameter_kind_rows}, *part, value, place, nullptr).transform([&] {
            held = std::get<std::vector<Record>>(owner.held) | std::views::transform([](const Record& row) static { return Step{.record = row}; }) | std::ranges::to<std::vector>();
        });
    };
    return part && usable(*part) ? read()
                                 : refused(material_refusal_unknown,
                                       place,
                                       std::format("is no record a list holds. {}", offered(record, listed_names(catalog.get().records | std::views::filter(usable), &Definition::name))));
}

// --- [IMPORTER]

auto Importer::source(std::uint32_t number, const std::string& at) const -> std::expected<Source, Refusal> {
    const auto field = [&] -> const material_node& { return fields[number - 1U]; };
    const auto placed = [&] {
        const Importer before{.catalog = catalog, .fields = fields.first(number - 1U), .surface = surface};
        return before.step(field(), at).transform([](Step made) static { return Source{.own = {std::move(made)}}; });
    };
    const auto known = fields.size() + added.size();
    return number == 0U               ? std::expected<Source, Refusal>{Source{}}
           : number > known           ? refused(material_refusal_absent, at, std::format("counts field {} of {}", number, known))
           : number > fields.size()   ? std::expected<Source, Refusal>{Source{.name = added[number - fields.size() - 1U]}}
           : name_in(field()).empty() ? placed()
                                      : std::expected<Source, Refusal>{Source{.name = name_in(field())}};
}

auto Importer::step(const material_node& node, const std::string& place) const -> std::expected<Step, Refusal> {
    const auto definition = catalog.get().record(node.stage);
    const auto entries = borrowed(node.entries, node.entry_count);
    const auto text = [](const char* _Nullable held) static { return std::string{held != nullptr ? held : ""}; };
    const auto entry_at = [&](const std::string& path) { return borrowed(std::ranges::find_if(entries, [&](const material_entry& held) { return path == held.place; }), entries.end()); };
    const auto tree = [&](this const auto& self, const Definition& of, std::span<const std::byte> bytes, const std::string& path) -> std::expected<Record, Refusal> {
        Record made{.definition = &of};
        std::ranges::for_each(entry_at(path), [&](const material_entry& held) {
            made.name = text(held.name);
            made.base = text(held.base);
            made.source = text(held.source);
        });
        const auto read = [&](const auto& row) -> std::expected<void, Refusal> {
            const auto& [parameter, part] = row;
            const auto at = joined(path, parameter.name);
            const auto own = bytes.subspan(parameter.offset);
            const auto keep = [&](auto held) { made.values.push_back({.held = std::move(held)}); };
            const auto records = [&](std::span<const std::byte> held, std::size_t count) {
                std::vector<Record> rows{};
                return each(std::views::indices(count), [&](std::size_t index) {
                    return self(*part, held.subspan(index * part->size, part->size), is_list(parameter) ? indexed(at, index) : at).transform([&](Record one) { rows.push_back(std::move(one)); });
                }).transform([&] { keep(std::move(rows)); });
            };
            const auto controls = [&] {
                const auto word = parameter_scalar_size(parameter.scalar);
                keep(std::views::indices(std::max(1U, parameter.count)) | std::views::transform([&](std::uint32_t index) {
                    Control one{};
                    std::ranges::for_each(std::views::indices(parameter.lanes), [&](std::uint32_t lane) {
                        one.lanes[lane] =
                            with_scalar(parameter.scalar, [&]<typename Number> { return static_cast<double>(got<Number>(own.subspan((std::size_t{index} * parameter.lanes + lane) * word))); });
                    });
                    const auto number = [&] { return static_cast<std::uint32_t>(one.lanes[0]); };
                    const bool entry = parameter.kind == material_parameter_kind_entry;
                    const auto listed = [&](const material_entry& held) {
                        const auto name = text(held.name);
                        return (entry ? number() == 0U : !name.empty() && number() == word_number(name)) ? name : std::string{};
                    };
                    const auto told = [&] { return entry_at(is_list(parameter) ? indexed(at, index) : at).transform(listed).value_or(std::string{}); };
                    one.name = entry || parameter.kind == material_parameter_kind_word                         ? told()
                               : parameter.kind == material_parameter_kind_surface && number() > 0U && surface ? surface(number())
                                                                                                               : std::string{};
                    one.lanes[0] = one.name.empty() ? one.lanes[0] : 0.0;
                    return one;
                }) | std::ranges::to<std::vector>());
                return accepted();
            };
            const auto rows = [&] {
                const auto count = std::size_t{got<std::uint32_t>(own.subspan(sizeof(void*)))};
                return records(borrowed(static_cast<const std::byte*>(got<const void*>(own)), count * part->size), count);
            };
            const auto guide = [&] {
                const auto slot = got<material_guide>(own);
                return source(slot.field, joined(joined(place, at), "field")).transform([&](Source from) {
                    keep(Guide{.source = std::move(from), .response = response(slot.response), .lane = slot.lane, .extent = {double{slot.extent.x}, double{slot.extent.y}}});
                });
            };
            return std::visit(Overloaded{
                                  [&](std::vector<Control>) { return controls(); },
                                  [&](std::vector<Record>) { return parameter.kind == material_parameter_kind_rows ? rows() : records(own, std::max(1U, parameter.count)); },
                                  [&](Picture) {
                                      const auto slot = got<field_picture_slot>(own);
                                      return accepted().transform([&] { keep(Picture{.path = text(slot.path), .content = slot.content, .texture = slot.texture}); });
                                  },
                                  [&](Guide) { return guide(); },
                                  [&](Response) { return accepted().transform([&] { keep(response(got<field_response>(own))); }); },
                                  [&](Source) { return source(got<std::uint32_t>(own), joined(place, at)).transform([&](Source from) { keep(std::move(from)); }); }
                              },
                shape_of(parameter.kind));
        };
        return each(members(of), read).transform([&] { return std::move(made); });
    };
    const auto attach = [&](Record& held, const field_control& control, std::size_t index, bool follows) -> std::expected<void, Refusal> {
        const auto at = std::format("{}.{}[{}]", place, follows ? "controls" : "held", index);
        const auto lane = control_at(held, control);
        const auto drive = [&](Source from) -> std::expected<void, Refusal> {
            auto& followers = lane->control.get().followers;
            const bool taken = std::ranges::any_of(followers, [&](const Follower& follower) { return overlaps(follower, lane->index, control.lanes); });
            followers.push_back({
                .source = std::move(from),
                .response = response(control.response),
                .lane = control.lane,
                .reach = control.reach,
                .first = lane->index,
                .lanes = control.lanes,
                .follows = follows,
            });
            return taken ? refused(material_refusal_repeated, at, "follows a field on a lane that follows one already") : accepted();
        };
        return !lane || control.lanes == 0U || lane->index + control.lanes > Control{}.lanes.size()
                   ? refused(material_refusal_absent, at, std::format("addresses no lanes of one control of {}", node.stage))
               : control.field == 0U ? refused(material_refusal_unfit, at, "names no field to follow")
                                     : source(control.field, joined(at, "field")).and_then(drive);
    };
    const auto controls = borrowed(node.controls, node.control_count);
    const auto rested = borrowed(node.held, node.held_count);
    const auto finish = [&](Record held) {
        const auto attached = [&](std::span<const field_control> given, bool follows) {
            return each(std::views::indices(given.size()), [&, follows](std::size_t index) { return attach(held, given[index], index, follows); });
        };
        return attached(controls, true).and_then([&] { return attached(rested, false); }).transform([&] {
            trim(held);
            name_entries(held, nullptr);
            const auto usual = node.stated == nullptr ? standard_of(catalog, held, nullptr) : std::nullopt;
            const auto places = borrowed(node.stated, node.stated_count) | std::views::transform(text) | std::ranges::to<std::vector>();
            std::ranges::for_each(borrowed(node.stated != nullptr ? &places : nullptr), [&](const std::vector<std::string>& stated) { state_only(held, stated); });
            std::ranges::for_each(borrowed(usual ? &*usual : nullptr), [&](const Record& standing) { state_differences(held, standing); });
            return Step{.record = std::move(held)};
        });
    };
    return !definition                                               ? refused(material_refusal_unknown, place, std::format("is {}, which no opened listing describes", node.stage))
           : node.size != definition->size || node.record == nullptr ? refused(material_refusal_malformed, place, std::format("holds {} bytes, and {} has {}", node.size, node.stage, definition->size))
           : definition->role == material_role_field && (node.before != 0U || node.second != 0U)
               ? refused(material_refusal_unfit, place, "names the fields it takes in its record, not in before or second")
           : controls.size() != node.control_count || rested.size() != node.held_count ? refused(material_refusal_malformed, place, "counts controls it does not hold")
                                                                                       : tree(*definition, borrowed(static_cast<const std::byte*>(node.record), node.size), {}).and_then(finish);
}

// --- [PRESETS]

auto preset_graph(const Catalog& catalog, const Definition& definition, const glz::generic& row) -> std::expected<Listed_preset, Refusal> {
    Preset_fields fields{.catalog = catalog};
    const auto place = std::format("{}.{}", definition.name, text_in(row, "name"));
    auto held = blank(definition);
    return Record_decoder{Decoder{.catalog = catalog, .listed = true}}.record(held, glz::generic(look_json(catalog, definition, row, {})), place, nullptr).and_then([&] {
        state_only(held, {});
        trim(held);
        name_entries(held, nullptr);
        return node_of(catalog, held, place, fields.numbering()).transform([&](Node made) { return Listed_preset{.record = std::move(made), .fields = std::move(fields.nodes)}; });
    });
}

auto preset_record(const Catalog& catalog, const Definition& definition, std::string_view name) -> std::optional<Record> {
    return definition.preset(name).and_then([&](const material_preset& preset) {
        const Importer reader{.catalog = catalog, .fields = borrowed(preset.fields, preset.field_count)};
        return reader.step(*preset.node, std::string{name})
            .transform([&](Step made) {
                made.record.name.clear();
                made.record.base = name;
                made.record.source.clear();
                return std::optional{std::move(made.record)};
            })
            .value_or(std::nullopt);
    });
}

auto updated(const Catalog& catalog, const Record& record) -> Record { return refreshed(catalog, record, nullptr); }

auto state_changes(Record& record, const Record& usual) -> void {
    const auto before = stated_in(record);
    state_differences(record, usual);
    std::ranges::for_each(values_in(record), [&](const auto& held) { held.value.get().stated = held.value.get().stated || std::ranges::contains(before, held.seat.place); });
}

// --- [CONVERSIONS]

auto blank(const Definition& definition) -> Record {
    return {
        .definition = &definition,
        .values = members(definition) | std::views::transform([](const auto& row) static {
            const auto& [parameter, part] = row;
            auto held = shape_of(parameter.kind);
            std::visit(Overloaded{
                           [&](std::vector<Control>& controls) { controls.resize(std::max(1U, parameter.count)); },
                           [&](std::vector<Record>& parts) { parts.resize(is_list(parameter) ? 0U : 1U, is_list(parameter) ? Record{} : blank(*part)); },
                           passed
                       },
                held);
            return Value{.held = std::move(held)};
        }) | std::ranges::to<std::vector>(),
    };
}

auto node_of(const Catalog& catalog, const Record& record, const std::string& place, const Numbering& numbering) -> std::expected<Node, Refusal> {
    const auto written = [&](const Record& held, bool limited) {
        Writer writer{.numbering = numbering, .limited = limited};
        writer.made.record.resize(held.definition->size);
        return writer.record(held, place, {}, {}, nullptr).transform([&] { return std::move(writer); });
    };
    auto entries = records_in(record) | std::views::filter([](const auto& held) static {
        const Record& own = held.record;
        return !own.name.empty() || !own.base.empty() || !own.source.empty();
    }) | std::views::transform([](const auto& held) static {
        const Record& own = held.record;
        return Entry{.place = held.seat.place, .name = own.name, .base = own.base, .source = own.source};
    }) | std::ranges::to<std::vector>();
    return written(record, true).and_then([&](Writer laid) {
        const auto usual = standard_of(catalog, record, nullptr);
        const auto apart = [&](const Placed_value<const Record>& own) {
            const auto* const controls = std::get_if<std::vector<Control>>(&own.value.get().held);
            return std::views::indices(controls != nullptr ? controls->size() : 0UZ)
                   | std::views::filter([&, controls](std::size_t index) { return std::ranges::contains(laid.unlisted, &(*controls)[index]); })
                   | std::views::transform(
                       [&, controls](std::size_t index) { return Entry{.place = is_list(own.parameter) ? indexed(own.seat.place, index) : own.seat.place, .name = (*controls)[index].name}; })
                   | std::ranges::to<std::vector>();
        };
        entries.append_range((laid.unlisted.empty() ? std::vector<Placed_value<const Record>>{} : values_in(record)) | std::views::transform(apart) | std::views::join);
        auto standard =
            usual ? written(*usual, false).transform([](Writer held) static { return std::optional{std::move(held.made)}; }) : std::expected<std::optional<Record_bytes>, Refusal>{std::nullopt};
        return std::move(standard).transform([&](std::optional<Record_bytes> held) {
            return Node{
                .stage = record.definition->name,
                .place = place,
                .made = std::move(laid.made),
                .standard = std::move(held),
                .entries = std::move(entries),
                .stated = stated_in(record),
            };
        });
    });
}

auto json_of(const Step& step) -> glz::generic {
    glz::generic::object_t made{};
    const auto& record = step.record;
    set(made, "chain", text_json(step.chain));
    set(made, "stage", record.definition != nullptr ? text_json(record.definition->name) : std::nullopt);
    set(made, "name", text_json(record.name));
    set(made, "on", step.on.transform(input_json));
    set(made, "with", step.with.transform(input_json));
    std::ranges::for_each(borrowed(record.definition != nullptr ? &record : nullptr), [&](const Record& held) {
        const auto places = stated_in(held) | std::views::transform([](const std::string& at) static { return glz::generic(std::string_view{at}); }) | std::ranges::to<glz::generic::array_t>();
        set(made, "base", text_json(held.base));
        set(made, "source", text_json(held.source));
        const bool stands = std::ranges::any_of(records_in(held), [](const auto& part) static { return !part.record.get().base.empty(); });
        set(made, "stated", stands ? std::optional{glz::generic(places)} : std::nullopt);
        record_rows(held, made);
    });
    std::ranges::for_each(borrowed(record.definition == nullptr ? &step : nullptr), [&](const Step& laid) {
        glz::generic::object_t handed{};
        glz::generic::object_t repeat{};
        std::ranges::for_each(laid.handed, [&](const auto& row) { handed[row.first] = source_json(row.second); });
        repeat["times"] = glz::generic(double{laid.repeat.times});
        set(repeat, "field", text_json(laid.repeat.field));
        set(made, "fields", handed.empty() ? std::nullopt : std::optional{glz::generic(handed)});
        set(made, "repeat", laid.repeat.times == 1U && laid.repeat.field.empty() ? std::nullopt : std::optional{glz::generic(repeat)});
    });
    return made;
}

auto json_of(const field_control& control, const Source& source) -> glz::generic {
    return glz::generic(follower_json({}, {.source = source, .response = response(control.response), .lane = control.lane, .reach = control.reach, .lanes = control.lanes}));
}

auto text_of(const glz::generic& value) -> std::string { return printed(value, 0U); }

// --- [REFERENCES]

auto each_step(Step& step, const std::function<void(Step&)>& visit) -> void {
    visit(step);
    each_source(step, [&](Source& held) { std::ranges::for_each(held.own, [&](Step& own) { each_step(own, visit); }); });
    std::ranges::for_each(std::array{&step.on, &step.with} | std::views::filter([](const std::optional<Input>* input) static { return input->has_value(); }),
        [&](std::optional<Input>* input) { std::ranges::for_each((*input)->steps, [&](Step& own) { each_step(own, visit); }); });
}

auto each_source(Step& step, const std::function<void(Source&)>& visit) -> void {
    std::ranges::for_each(values_in(step.record), [&](const auto& held) {
        std::visit(Overloaded{
                       [&](std::vector<Control>& controls) {
                           std::ranges::for_each(controls | std::views::transform(&Control::followers) | std::views::join, [&](Follower& follower) { visit(follower.source); });
                       },
                       [](std::vector<Record>&) static {},
                       [&](Guide& guide) { visit(guide.source); },
                       [&](Source& source) { visit(source); },
                       [](Picture&) static {},
                       [](Response&) static {}
                   },
            held.value.get().held);
    });
    std::ranges::for_each(step.handed | std::views::values, visit);
}

auto each_value(Record& record, const std::function<void(const std::string&, const material_parameter&, Value&)>& visit) -> void {
    std::ranges::for_each(values_in(record), [&](const auto& held) { visit(held.seat.place, held.parameter, held.value); });
}

auto each_pair(
    Record& held, const Record& other, const std::string& place, const std::function<std::expected<void, Refusal>(const std::string&, const material_parameter&, Value&, const Value&)>& visit)
    -> std::expected<void, Refusal> {
    return each(std::views::zip(held.definition->parameters, held.values, other.values), [&](const auto& row) {
        const auto& [parameter, mine, theirs] = row;
        const auto at = joined(place, parameter.name);
        return visit(at, parameter, mine, theirs).and_then([&] {
            auto* const rows = std::get_if<std::vector<Record>>(&mine.held);
            const auto* const others = std::get_if<std::vector<Record>>(&theirs.held);
            return each(std::views::indices(rows != nullptr ? std::min(rows->size(), others->size()) : 0UZ),
                [&](std::size_t index) { return each_pair((*rows)[index], (*others)[index], is_list(parameter) ? indexed(at, index) : at, visit); });
        });
    });
}

auto each_control(Record& record, const std::function<void(const std::string&, const material_parameter&, Control&)>& visit) -> void {
    each_value(record, [&](const std::string& place, const material_parameter& parameter, Value& value) {
        std::ranges::for_each(borrowed(std::get_if<std::vector<Control>>(&value.held)),
            [&](std::vector<Control>& controls) { std::ranges::for_each(controls, [&](Control& control) { visit(place, parameter, control); }); });
    });
}

// --- [BOUNDARY]

auto answered(std::optional<const material_error* _Nullable&> error, std::expected<void, Refusal> outcome) noexcept -> material_status {
    constexpr std::array statuses{
        material_status_done,
        material_status_failed,
        material_status_invalid,
        material_status_missing,
        material_status_unsupported,
        material_status_out_of_memory,
        material_status_stalled,
        material_status_failed,
        material_status_cancelled,
        material_status_interrupted
    };
    const auto status = outcome ? material_status_done : statuses[std::to_underlying(outcome.error().cause)];
    const auto told = [&]->const material_error* _Nullable {
        auto* const made = new(std::nothrow) Told_error{};
        std::ranges::for_each(borrowed(made), [&](Told_error& held) {
            auto& refusal = outcome.error();
            held.text = std::move(refusal.message);
            held.spot = std::move(refusal.place);
            static_cast<material_error&>(
                held) = {.status = status, .refusal = refusal.kind, .message = held.text.c_str(), .place = held.spot.c_str(), .least = refusal.fits[0], .most = refusal.fits[1]};
        });
        return made;
    };
    std::ranges::for_each(error, [&](const material_error* _Nullable& into) { into = outcome ? nullptr : told(); });
    return status;
}

// --- [INTERFACE]

extern "C" auto material_error_destroy(const material_error* _Nullable error) noexcept -> void { std::default_delete<const Told_error>{}(static_cast<const Told_error*>(error)); }

}
