#include "records.hpp"

#include <glaze/json/generic.hpp>
#include <glaze/json/write.hpp>

#include <algorithm>
#include <charconv>
#include <cmath>
#include <format>
#include <limits>
#include <ranges>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::Overloaded;
using graphics::scheduling::Cause;
using graphics::scheduling::viewed;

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
constexpr std::array<std::string_view, 9U> step_words{"stage", "chain", "on", "with", "fields", "repeat", "name", "base", "source"};

// --- [TYPES] ---------------------------------------------------------------------------

struct Row {
    std::uint32_t list{};
    std::uint32_t index{};
};

struct Lane {
    std::reference_wrapper<Control> control;
    std::uint32_t index;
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
    return listed_names(viewed(parameter.cases, parameter.case_count), [](const material_case& held) static { return held.name; });
}

auto shown(const glz::generic& value) -> std::string {
    const auto whole = value.dump().value_or(std::string{});
    return whole.size() > 64U ? whole.substr(0U, 61U) + "..." : whole;
}

auto quoted(std::string_view text) -> std::string { return glz::write_json(text).value_or(std::string{}); }

auto is_name(std::string_view text) -> bool { return !text.empty() && !text.contains('.') && !text.contains('[') && !text.contains(']'); }

// --- [DEFINITIONS]

auto is_title(const material_parameter& parameter) -> bool { return parameter.kind == material_parameter_kind_word && std::string_view{parameter.name} == "name"; }

auto is_supplied(const material_parameter& parameter) -> bool { return (parameter.flags & material_parameter_flags_supplied) != 0U; }

auto word_number(std::string_view word) -> std::uint32_t {
    const auto held = std::ranges::fold_left(word, 0U, [](std::uint32_t sum, char byte) static { return sum * 31U + std::bit_cast<std::uint8_t>(byte); });
    return held != 0U ? held : 1U;
}

auto is_list(const material_parameter& parameter) -> bool { return parameter.count > 0U || parameter.kind == material_parameter_kind_rows; }

auto entry_size(const material_parameter& parameter, const Definition* _Nullable part) -> std::size_t {
    return part != nullptr ? part->size : std::size_t{parameter.lanes} * parameter_scalar_size(parameter.scalar);
}

auto members(const Definition& definition) { return std::views::zip(definition.parameters, definition.parts); }

auto blank_value(const material_parameter& parameter, const Definition* _Nullable part) -> Value {
    switch (parameter.kind) {
    case material_parameter_kind_number:
    case material_parameter_kind_color:
    case material_parameter_kind_choice:
    case material_parameter_kind_entry:
    case material_parameter_kind_surface:
    case material_parameter_kind_word:
        return {.held = std::vector<Control>(std::max(1U, parameter.count))};
    case material_parameter_kind_part:
    case material_parameter_kind_rows:
        return {.held = is_list(parameter) ? std::vector<Record>{} : std::vector{blank(*part)}};
    case material_parameter_kind_picture:
        return {.held = Picture{}};
    case material_parameter_kind_guide:
        return {.held = Guide{}};
    case material_parameter_kind_response:
        return {.held = Response{}};
    case material_parameter_kind_field:
        return {.held = Source{}};
    }
    __builtin_verbose_trap("material_parameter_kind", "the kind is no enumerator");
}

auto is_blank(const Record& record) -> bool {
    const auto empty = Overloaded{
        [](const std::vector<Control>& held) static {
            return std::ranges::all_of(held, [](const Control& control) static {
                return control.name.empty() && control.followers.empty() && std::ranges::all_of(control.lanes, [](double lane) static { return std::is_eq(lane <=> 0.0); });
            });
        },
        [](const std::vector<Record>& held) static { return std::ranges::all_of(held, is_blank); },
        [](const Picture& held) static { return held.path.empty() && held.texture == nullptr; },
        [](const Guide& held) static { return held.source.name.empty() && held.source.own.empty() && held.response.knots.empty(); },
        [](const Response& held) static { return held.knots.empty(); },
        [](const Source& held) static { return held.name.empty() && held.own.empty(); }
    };
    return record.name.empty() && record.base.empty() && std::ranges::all_of(record.values, [&](const Value& value) { return std::visit(empty, value.held); });
}

auto fits(const material_parameter& parameter, double value) -> bool {
    return with_scalar(parameter.scalar, [&]<typename Number> {
        const bool held = value >= static_cast<double>(std::numeric_limits<Number>::lowest()) && value <= static_cast<double>(std::numeric_limits<Number>::max());
        const bool whole = std::floating_point<Number> || std::is_eq(std::trunc(value) <=> value);
        return held && whole && value >= parameter.least && value <= parameter.most;
    });
}

auto is_combined(const material_parameter& parameter) -> bool { return (parameter.flags & material_parameter_flags_combined) != 0U; }

auto is_case(const material_parameter& parameter, double value) -> bool {
    const auto cases = viewed(parameter.cases, parameter.case_count);
    const auto every = std::ranges::fold_left(cases | std::views::transform(&material_case::value), std::int64_t{}, std::bit_or{});
    const bool sums = is_combined(parameter) && value >= 0.0 && value <= static_cast<double>(every) && std::is_eq(std::trunc(value) <=> value) && (static_cast<std::int64_t>(value) & ~every) == 0;
    return cases.empty() || sums || std::ranges::any_of(cases, [&](const material_case& held) { return std::is_eq(static_cast<double>(held.value) <=> value); });
}

auto nearest(const material_parameter& parameter, double value) -> double {
    const auto cases = viewed(parameter.cases, parameter.case_count);
    return cases.empty() ? std::clamp(value, parameter.least, parameter.most) : is_case(parameter, value) ? value : static_cast<double>(cases.front().value);
}

auto entry_of(auto& rows, const Record& wanted, std::size_t index) -> decltype(rows.data()) {
    const auto named = std::ranges::find_if(rows, [&](const Record& held) { return !wanted.name.empty() && held.name == wanted.name; });
    return named != rows.end() ? &*named : index < rows.size() && (wanted.name.empty() || rows[index].name.empty()) ? &rows[index] : nullptr;
}

// --- [ENCODING]

auto number_json(const material_parameter& parameter, double value) -> glz::generic {
    const auto cases = viewed(parameter.cases, parameter.case_count);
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

auto control_json(const material_parameter& parameter, const Control& held) -> glz::generic {
    const auto followed = [&](const Follower& follower) {
        std::array<double, 4U> numbers{};
        std::ranges::copy(held.lanes | std::views::drop(follower.first) | std::views::take(follower.lanes), numbers.begin());
        glz::generic::object_t made{};
        made["field"] = source_json(follower.source);
        made["knots"] = knots_json(parameter, follower.response, follower.lanes);
        made["blend"] = glz::generic(name_of(follower.response.blend));
        made["measure"] = glz::generic(name_of(follower.response.measure));
        made["lane"] = glz::generic(name_of(follower.lane));
        made["reach"] = glz::generic(name_of(follower.reach));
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
                              glz::generic::object_t made{};
                              made["field"] = source_json(held.source);
                              made["knots"] = knots_json(parameter, held.response, std::max(1U, parameter.lanes));
                              made["blend"] = glz::generic(name_of(held.response.blend));
                              made["measure"] = glz::generic(name_of(held.response.measure));
                              made["lane"] = glz::generic(name_of(held.lane));
                              made["extent"] = glz::generic(glz::generic::array_t{glz::generic(held.extent[0]), glz::generic(held.extent[1])});
                              return glz::generic(std::move(made));
                          },
                          [&](const Response& held) {
                              glz::generic::object_t made{};
                              made["knots"] = knots_json(parameter, held, std::max(1U, parameter.lanes));
                              made["blend"] = glz::generic(name_of(held.blend));
                              made["measure"] = glz::generic(name_of(held.measure));
                              return glz::generic(std::move(made));
                          },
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

auto each_leaf(Record& record, const std::string& path, const std::function<void(const std::string&, Value&)>& visit) -> void {
    std::ranges::for_each(std::views::zip(record.definition->parameters, record.values), [&](const auto& row) {
        const auto& [parameter, value] = row;
        const auto at = joined(path, parameter.name);
        auto* const parts = std::get_if<std::vector<Record>>(&value.held);
        const auto entries = parts != nullptr ? std::span{*parts} : std::span<Record>{};
        std::ranges::for_each(borrowed(parts == nullptr || is_list(parameter) ? &value : nullptr), [&](Value& leaf) { visit(at, leaf); });
        std::ranges::for_each(std::views::indices(entries.size()), [&](std::size_t index) {
            auto& entry = entries[index];
            each_leaf(entry, is_list(parameter) ? indexed(at, index) : at, visit);
        });
    });
}

auto stands(const Record& record) -> bool {
    return !record.base.empty() || std::ranges::any_of(record.values, [](const Value& value) static {
        const auto* const parts = std::get_if<std::vector<Record>>(&value.held);
        return parts != nullptr && std::ranges::any_of(*parts, stands);
    });
}

auto stated_in(const Record& record) -> std::vector<std::string> {
    std::vector<std::string> made{};
    auto held = record;
    each_leaf(held, {}, [&](const std::string& at, const Value& value) { made.insert(made.end(), value.stated ? 1U : 0U, at); });
    return made;
}

auto state_only(Record& record, std::span<const std::string> places) -> void {
    each_leaf(record, {}, [&](const std::string& at, Value& value) { value.stated = std::ranges::contains(places, at); });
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
            std::ranges::for_each(
                borrowed(known == nullptr ? &entries[index] : nullptr), [](Record& own) static { each_leaf(own, {}, [](const std::string&, Value& leaf) static { leaf.stated = true; }); });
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
    std::ranges::for_each(std::views::zip(record.definition->parameters, record.values), [](const auto& row) static {
        const auto& [parameter, value] = row;
        const auto cut = [&](std::vector<Record>& held) {
            const auto last = std::ranges::find_last_if(held, [](const Record& entry) static { return !is_blank(entry); });
            held.erase(parameter.count > 0U ? (last.empty() ? held.begin() : std::next(last.begin())) : held.end(), held.end());
            std::ranges::for_each(held, trim);
        };
        std::visit(Overloaded{cut, [](std::vector<Control>&) static {}, passed}, value.held);
    });
}

// --- [ADDRESSES]

auto control_at(Record& record, std::size_t offset) -> std::optional<Lane> {
    const auto holds = [&](const auto& row) {
        const auto& [parameter, part] = row;
        return parameter.kind != material_parameter_kind_rows && offset >= parameter.offset && offset < parameter.offset + entry_size(parameter, part) * std::max(1U, parameter.count);
    };
    const auto rows = members(*record.definition);
    const auto found = std::ranges::find_if(rows, holds);
    const auto here = [&] -> std::optional<Lane> {
        const auto& [parameter, part] = *found;
        const auto size = entry_size(parameter, part);
        const auto index = (offset - parameter.offset) / size;
        const auto inside = (offset - parameter.offset) % size;
        const auto word = parameter_scalar_size(parameter.scalar);
        auto& held = record.values[static_cast<std::size_t>(found - rows.begin())].held;
        auto* const controls = std::get_if<std::vector<Control>>(&held);
        auto* const parts = std::get_if<std::vector<Record>>(&held);
        return controls != nullptr && inside % word == 0U  ? std::optional{Lane{.control = (*controls)[index], .index = static_cast<std::uint32_t>(inside / word)}}
               : parts != nullptr && index < parts->size() ? control_at((*parts)[index], inside)
                                                           : std::nullopt;
    };
    return found != rows.end() ? here() : std::nullopt;
}

auto rows_at(Record& record, std::size_t offset) -> std::vector<Record>* _Nullable {
    const auto rows = members(*record.definition);
    const auto found = std::ranges::find_if(rows, [&](const auto& row) {
        const auto& [parameter, part] = row;
        const bool list = parameter.kind == material_parameter_kind_rows;
        return (list || part != nullptr) && offset >= parameter.offset && offset < parameter.offset + (list ? 1UZ : part->size * std::max(1U, parameter.count));
    });
    const auto here = [&] {
        const auto& [parameter, part] = *found;
        auto& held = std::get<std::vector<Record>>(record.values[static_cast<std::size_t>(found - rows.begin())].held);
        const auto index = (offset - parameter.offset) / part->size;
        return parameter.kind == material_parameter_kind_rows ? &held : index < held.size() ? rows_at(held[index], (offset - parameter.offset) % part->size) : nullptr;
    };
    return found != rows.end() ? here() : nullptr;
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
    const auto kept = [&] { return scalar == parameter_scalar_float32 ? double{static_cast<float>(*held)} : *held; };
    return held == nullptr ? refused(material_refusal_unfit, place, std::format("is {}, no number", shown(value)))
           : !std::isfinite(kept())
               ? refused(material_refusal_outside, place, std::format("is {}, more than a float holds", shown(value)), {std::numeric_limits<float>::lowest(), std::numeric_limits<float>::max()})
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
    const auto cases = viewed(parameter.cases, parameter.case_count);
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
    const auto* const text = value.get_if<std::string>();
    const auto found = text != nullptr ? case_of<Enum>(*text) : std::nullopt;
    held = found.value_or(held);
    return found ? std::expected<void, Refusal>{}
                 : refused(material_refusal_unknown, place, std::format("is {}. {}", shown(value), offered(text != nullptr ? *text : std::string{}, case_names<Enum>())));
}

auto write_text(std::string& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
    const auto* const text = value.get_if<std::string>();
    held = text != nullptr ? *text : std::string{};
    return text != nullptr || value.is_null() ? std::expected<void, Refusal>{} : refused(material_refusal_unfit, place, std::format("is {}, no text", shown(value)));
}

auto write_name(std::string& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
    return write_text(held, value, place).and_then([&] {
        return value.is_null() || is_name(held) ? std::expected<void, Refusal>{}
                                                : refused(material_refusal_unfit, place, std::format("is {}. A name has no dot or bracket and is not empty", shown(value)));
    });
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
    const auto change = [&](const auto& row) -> std::expected<void, Refusal> {
        const auto& [token, item] = row;
        const auto index = index_of(token);
        const auto at = joined(place, token);
        const auto erase = [&] {
            held.knots.erase(held.knots.begin() + static_cast<std::ptrdiff_t>(*index));
            return std::expected<void, Refusal>{};
        };
        const auto write = [&] {
            return knot(item, at).transform([&](const Knot& made) {
                held.knots.resize(std::max(held.knots.size(), *index + 1U));
                held.knots[*index] = made;
            });
        };
        return !index || *index > held.knots.size() || (item.is_null() && *index == held.knots.size()) ? refused(material_refusal_absent, at, std::format("is no knot of {}", held.knots.size()))
               : item.is_null()                                                                        ? erase()
                                                                                                       : write();
    };
    const auto cleared = [&] {
        held.knots.clear();
        return std::expected<void, Refusal>{};
    };
    const auto outcome = value.is_null()      ? cleared()
                         : rows != nullptr    ? replaced()
                         : changes != nullptr ? each(*changes, change)
                                              : refused(material_refusal_unfit, place, std::format("is {}, no list of knots", shown(value)));
    return outcome.and_then([&] {
        return std::ranges::is_sorted(held.knots, {}, &Knot::at) ? std::expected<void, Refusal>{} : refused(material_refusal_unfit, place, "is out of order. Knots rise by the value of their field");
    });
}

auto spelled(const Definition& part, const glz::generic& value) -> std::optional<glz::generic> {
    const auto* const rows = value.get_if<glz::generic::array_t>();
    const bool drawn =
        rows != nullptr && !rows->empty() && part.parameters.size() == 1U && part.parameters.front().kind == material_parameter_kind_entry && std::ranges::all_of(*rows, &glz::generic::is_string);
    const auto letters = [&](const glz::generic& row) {
        return row.get_string() | std::views::chunk_by([](char, char after) static { return (std::bit_cast<std::uint8_t>(after) & 0xC0U) == 0x80U; }) | std::views::transform([&](const auto& letter) {
            glz::generic::object_t made{};
            made[part.parameters.front().name] = glz::generic(letter | std::ranges::to<std::string>());
            return glz::generic(std::move(made));
        }) | std::ranges::to<glz::generic::array_t>();
    };
    return drawn ? std::optional{glz::generic(*rows | std::views::transform(letters) | std::views::join | std::ranges::to<glz::generic::array_t>())} : std::nullopt;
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
            return name->empty() || is_name(*name) ? std::expected<void, Refusal>{} : refused(material_refusal_unfit, place, std::format("is {}, no name of a field", shown(value)));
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
        const auto key = [&](const auto& row) -> std::expected<void, Refusal> {
            const std::string& word = row.first;
            const glz::generic& value = row.second;
            const auto at = joined(place, word);
            const auto drive = [&] {
                next.follows = !stated.contains("follows");
                return source(next.source, value, at);
            };
            const auto end = [&] {
                ended = true;
                return std::expected<void, Refusal>{};
            };
            const auto hold = [&] {
                return lanes_of(parameter, value, lanes, at).transform([&](const std::array<double, 4U>& kept) { std::ranges::copy(kept | std::views::take(lanes), numbers.begin() + first); });
            };
            const auto turn = [&] -> std::expected<void, Refusal> {
                const auto* const on = value.get_if<bool>();
                next.follows = on != nullptr ? *on : next.follows;
                return on != nullptr ? std::expected<void, Refusal>{} : refused(material_refusal_unfit, at, std::format("is {}, neither true nor false", shown(value)));
            };
            return word == "field"     ? value.is_null() ? end() : drive()
                   : word == "knots"   ? write_knots(next.response, parameter, lanes, value, at)
                   : word == "blend"   ? choose(next.response.blend, value, at)
                   : word == "measure" ? choose(next.response.measure, value, at)
                   : word == "lane"    ? choose(next.lane, value, at)
                   : word == "reach"   ? choose(next.reach, value, at)
                   : word == "value"   ? hold()
                   : word == "follows" ? turn()
                                       : refused(material_refusal_unknown, at, "is no part of a control. Fits: field, knots, blend, measure, lane, reach, value, follows");
        };
        return each(stated, key).and_then([&] -> std::expected<void, Refusal> {
            const bool sourced = !next.source.name.empty() || !next.source.own.empty();
            const bool only_number = std::ranges::all_of(stated, [](const auto& row) static { return row.first == "value" || row.first == "follows"; });
            const auto keep = [&] {
                std::erase_if(held.followers, [&](const Follower& follower) { return overlaps(follower, first, lanes); });
                held.followers.insert(held.followers.end(), sourced && !ended ? 1U : 0U, next);
                std::ranges::sort(held.followers, {}, &Follower::first);
                held.lanes = numbers;
                std::ranges::for_each(held.lanes | std::views::drop(first) | std::views::take(sourced && !stated.contains("value") ? lanes : 0U),
                    [&](double& lane) { lane = fits(parameter, lane) && is_case(parameter, lane) ? lane : nearest(parameter, lane); });
                return std::expected<void, Refusal>{};
            };
            return sourced || ended || only_number ? keep() : refused(material_refusal_unfit, place, "names no field to follow");
        });
    }

    auto control(Control& held, const material_parameter& parameter, const glz::generic& value, const std::string& place, const Control* _Nullable standing) const -> std::expected<void, Refusal> {
        const auto* const text = value.get_if<std::string>();
        const auto* const row = is_combined(parameter) ? nullptr : value.get_if<glz::generic::array_t>();
        const auto* const object = value.get_if<glz::generic::object_t>();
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
                glz::generic::object_t named{};
                named["field"] = item;
                return item.is_object()                                 ? follow(held, parameter, item.get_object(), at, place_in, 1U)
                       : item.is_string() && parameter.case_count == 0U ? follow(held, parameter, named, at, place_in, 1U)
                       : item.is_null() && standing != nullptr          ? fixed(place_in, glz::generic(standing->lanes[place_in]), at)
                                                                        : fixed(place_in, item, at);
            };
            return index && *index < parameter.lanes ? inside() : refused(material_refusal_absent, at, std::format("is no lane of {}", parameter.lanes));
        };
        const auto restore = [&] {
            held = standing != nullptr ? *standing : held;
            return standing != nullptr ? std::expected<void, Refusal>{} : refused(material_refusal_absent, place, "stands on no preset to return to");
        };
        const auto name = [&] {
            held = {.name = *text};
            return std::expected<void, Refusal>{};
        };
        const auto pass = [&] {
            glz::generic::object_t named{};
            named["field"] = value;
            return follow(held, parameter, named, place, 0U, parameter.lanes);
        };
        const bool names = parameter.kind == material_parameter_kind_entry || parameter.kind == material_parameter_kind_surface || parameter.kind == material_parameter_kind_word;
        const bool lanes_changed = object != nullptr && !object->empty() && object->begin()->first.starts_with('[');
        const bool complete = row != nullptr && (row->size() == parameter.lanes || (parameter.kind == material_parameter_kind_color && row->size() + 1U == parameter.lanes));
        return value.is_null()                                                                   ? restore()
               : names && text != nullptr                                                        ? name()
               : names && object != nullptr && member(value, "value") && !member(value, "field") ? control(held, parameter, *member(value, "value"), place, standing)
               : names && object != nullptr                                                      ? refused(material_refusal_unfit, place, "names something and follows no field")
               : lanes_changed                                 ? each(*object, [&](const auto& item) { return lane(index_of(item.first), item.second, joined(place, item.first)); })
               : object != nullptr                             ? follow(held, parameter, *object, place, 0U, parameter.lanes)
               : text != nullptr && parameter.case_count == 0U ? pass()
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
        const auto restore = [&] {
            held = usual != nullptr ? *usual : held;
            return usual != nullptr ? std::expected<void, Refusal>{} : refused(material_refusal_absent, place, "stands on no preset to return to");
        };
        return parameter.count == 0U ? control(held.front(), parameter, value, place, usual != nullptr ? &usual->front() : nullptr)
               : value.is_null()     ? restore()
               : row != nullptr      ? replaced()
               : object != nullptr   ? each(*object, [&](const auto& item) { return element(index_of(item.first), item.second, joined(place, item.first)); })
                                     : refused(material_refusal_unfit, place, std::format("is {}, no list of {}", shown(value), held.size()));
    }

    // --- [SLOTS]

    auto picture(Picture& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto key = [&](const auto& row) {
            const auto at = joined(place, row.first);
            return row.first == "path"      ? write_text(held.path, row.second, at)
                   : row.first == "content" ? choose(held.content, row.second, at)
                                            : refused(material_refusal_unknown, at, "is no part of a picture. Fits: path, content");
        };
        return object != nullptr ? each(*object, key) : write_text(held.path, value, place);
    }

    auto answer(Response& held, const material_parameter& parameter, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto key = [&](const auto& row) {
            const auto at = joined(place, row.first);
            return row.first == "knots"     ? write_knots(held, parameter, std::max(1U, parameter.lanes), row.second, at)
                   : row.first == "blend"   ? choose(held.blend, row.second, at)
                   : row.first == "measure" ? choose(held.measure, row.second, at)
                                            : refused(material_refusal_unknown, at, "is no part of a response. Fits: knots, blend, measure");
        };
        return object != nullptr ? each(*object, key) : write_knots(held, parameter, std::max(1U, parameter.lanes), value, place);
    }

    auto guide(Guide& held, const material_parameter& parameter, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
        const auto* const object = value.get_if<glz::generic::object_t>();
        const material_parameter sized{.name = "extent", .least = 0.0, .most = std::numeric_limits<double>::infinity(), .lanes = 2U};
        const auto extent = [&](const glz::generic& item, const std::string& at) {
            return lanes_of(sized, item, 2U, at).transform([&](const std::array<double, 4U>& sides) { held.extent = {sides[0], sides[1]}; });
        };
        const auto drive = [&](const glz::generic& item, const std::string& at) {
            held.source = item.is_null() ? Source{} : held.source;
            return item.is_null() ? std::expected<void, Refusal>{} : source(held.source, item, at);
        };
        const auto key = [&](const auto& row) {
            const auto at = joined(place, row.first);
            return row.first == "field"     ? drive(row.second, at)
                   : row.first == "lane"    ? choose(held.lane, row.second, at)
                   : row.first == "extent"  ? extent(row.second, at)
                   : row.first == "knots"   ? write_knots(held.response, parameter, std::max(1U, parameter.lanes), row.second, at)
                   : row.first == "blend"   ? choose(held.response.blend, row.second, at)
                   : row.first == "measure" ? choose(held.response.measure, row.second, at)
                                            : refused(material_refusal_unknown, at, "is no part of a guide. Fits: field, knots, blend, measure, lane, extent");
        };
        const auto constant = [&] {
            return lanes_of(parameter, value, std::max(1U, parameter.lanes), place).transform([&](const std::array<double, 4U>& kept) { held = {.response = {.knots = {{.value = kept}}}}; });
        };
        return object != nullptr ? each(*object, key) : value.is_string() ? drive(value, place) : constant();
    }

    // --- [LISTS]

    auto entries(Value& owner, const material_parameter& parameter, const Definition& part, const glz::generic& stated, const std::string& place, const Value* _Nullable standing) const
        -> std::expected<void, Refusal> {
        const auto drawing = spelled(part, stated);
        const glz::generic& value = drawing ? *drawing : stated;
        auto& held = std::get<std::vector<Record>>(owner.held);
        const auto* const usual = standing != nullptr ? std::get_if<std::vector<Record>>(&standing->held) : nullptr;
        const auto most = parameter.count > 0U ? std::size_t{parameter.count} : std::size_t{field_rows_limit};
        const auto* const row = value.get_if<glz::generic::array_t>();
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto stands = [&](const Record& entry, std::size_t index)->const Record* _Nullable { return usual != nullptr ? entry_of(*usual, entry, index) : nullptr; };
        const auto free = [&](const std::string& name, std::size_t index, const std::string& at) {
            const bool taken = !name.empty() && std::ranges::any_of(std::views::indices(held.size()), [&](std::size_t other) { return other != index && held[other].name == name; });
            return taken ? refused(material_refusal_repeated, at, std::format("is named {} twice", quoted(name))) : std::expected<void, Refusal>{};
        };
        const auto replaced = [&] {
            const auto before = std::exchange(held, {});
            return each(std::views::indices(row->size()), [&](std::size_t index) {
                const auto& item = (*row)[index];
                const std::string name{text_in(item, "name")};
                const auto same = std::ranges::find_if(before, [&](const Record& entry) { return !name.empty() && entry.name == name; });
                const auto at = name.empty() ? indexed(place, index) : joined(place, name);
                auto entry = same != before.end() ? *same : blank(part);
                return record(entry, item, at, stands(entry, index)).and_then([&] {
                    held.push_back(std::move(entry));
                    return free(held.back().name, index, at);
                });
            });
        };
        const auto change = [&](const auto& item) -> std::expected<void, Refusal> {
            const auto at = joined(place, item.first);
            const auto named = std::ranges::find(held, item.first, &Record::name);
            const auto index = named != held.end() ? std::optional{static_cast<std::size_t>(named - held.begin())} : index_of(item.first);
            const bool inside = index && *index < held.size();
            const bool inserts = decoder.inserted == at && index && *index <= held.size();
            const bool grows = inserts || (index && *index == held.size());
            const auto erase = [&] {
                held.erase(held.begin() + static_cast<std::ptrdiff_t>(*index));
                owner.stated = true;
                return std::expected<void, Refusal>{};
            };
            const auto add = [&] {
                auto entry = blank(part);
                return record(entry, item.second, at, nullptr).and_then([&] {
                    held.insert(held.begin() + static_cast<std::ptrdiff_t>(*index), std::move(entry));
                    owner.stated = true;
                    return free(held[*index].name, *index, at);
                });
            };
            return item.second.is_null() && inside ? erase()
                   : grows && held.size() == most  ? refused(material_refusal_outside, at, std::format("is one more than the {} that fit", most), {0.0, static_cast<double>(most)})
                   : grows                         ? add()
                   : inside                        ? record(held[*index], item.second, at, stands(held[*index], *index)).and_then([&] { return free(held[*index].name, *index, at); })
                                                   : refused(material_refusal_absent, at, std::format("is no entry of {}. {}", held.size(), offered(item.first, listed_names(held, &Record::name))));
        };
        const auto restore = [&] {
            held = usual != nullptr ? *usual : held;
            return usual != nullptr ? std::expected<void, Refusal>{} : refused(material_refusal_absent, place, "stands on no preset to return to");
        };
        return value.is_null()                        ? restore()
               : row != nullptr && row->size() > most ? refused(material_refusal_outside, place, std::format("has {} entries and {} fit", row->size(), most), {0.0, static_cast<double>(most)})
               : row != nullptr                       ? replaced()
               : object != nullptr                    ? each(*object, change)
                                                      : refused(material_refusal_unfit, place, std::format("is {}, no list of {}", shown(value), part.name));
    }

    // --- [RECORDS]

    auto value(Value& held, const material_parameter& parameter, const Definition* _Nullable part, const glz::generic& stated, const std::string& place, const Value* _Nullable standing) const
        -> std::expected<void, Refusal> {
        const auto* const object = stated.get_if<glz::generic::object_t>();
        const bool inner = part != nullptr && object != nullptr;
        const auto slot = [&]<typename Slot>(Slot& own, auto write) {
            const auto* const usual = standing != nullptr ? std::get_if<Slot>(&standing->held) : nullptr;
            const auto restore = [&] {
                own = usual != nullptr ? *usual : Slot{};
                return std::expected<void, Refusal>{};
            };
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
        glz::generic::object_t based{};
        based["base"] = stated;
        const auto* const object = stated.is_string() ? &based : stated.get_if<glz::generic::object_t>();
        const auto preset = member(object != nullptr ? glz::generic(*object) : glz::generic{}, "base").transform([](const glz::generic& base) static { return base; });
        const auto stand = [&] -> std::expected<void, Refusal> {
            const auto* const name = preset ? preset->get_if<std::string>() : nullptr;
            const auto found = name != nullptr ? preset_record(decoder.catalog, definition, *name) : std::nullopt;
            const auto lay = [&] {
                auto kept = std::exchange(held.name, {});
                held = *found;
                held.name = std::move(kept);
                std::ranges::for_each(borrowed(standing != nullptr && standing->base == held.base ? standing : nullptr), [&](const Record& usual) { state_changes(held, usual); });
                return std::expected<void, Refusal>{};
            };
            const auto leave = [&] {
                held.base.clear();
                return std::expected<void, Refusal>{};
            };
            return !preset                                                   ? std::expected<void, Refusal>{}
                   : preset->is_null() || (name != nullptr && name->empty()) ? leave()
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
                    return text_in(glz::generic(*object), "stage") == definition.name
                               ? std::expected<void, Refusal>{}
                               : refused(material_refusal_unfit, place, std::format("holds a {}, and {} was written", definition.name, shown(row.second)));
                };
                return row.first == "base" || row.first == "stated"                  ? std::expected<void, Refusal>{}
                       : row.first == "stage"                                        ? kind()
                       : row.first == "name"                                         ? write_name(held.name, row.second, at)
                       : row.first == "source"                                       ? write_text(held.source, row.second, at)
                       : found != definition.parameters.end() && is_supplied(*found) ? refused(material_refusal_unfit, at, "is filled by the operation and takes no value")
                       : found != definition.parameters.end()
                           ? write()
                           : refused(material_refusal_unknown,
                                 at,
                                 std::format("is no control of {}. {}", definition.name, offered(row.first, listed_names(definition.parameters, &material_parameter::name))));
            };
            const auto settle = [&] {
                std::ranges::for_each(std::views::indices(untouched && held.base.empty() && !object->empty() ? held.values.size() : 0UZ), [&](std::size_t index) {
                    auto* const controls_held = std::get_if<std::vector<Control>>(&held.values[index].held);
                    const auto& parameter = definition.parameters[index];
                    const bool open = controls_held != nullptr && parameter.count == 0U && !std::ranges::contains(touched, index);
                    std::ranges::for_each(open ? std::span{*controls_held} : std::span<Control>{}, [&](Control& own_control) {
                        std::ranges::for_each(
                            own_control.lanes | std::views::take(parameter.lanes), [&](double& lane) { lane = fits(parameter, lane) && is_case(parameter, lane) ? lane : nearest(parameter, lane); });
                    });
                });
                const auto places = rows_in(glz::generic(*object), "stated") | std::views::transform([](const glz::generic& item) static {
                    const auto* const text = item.get_if<std::string>();
                    return text != nullptr ? *text : std::string{};
                }) | std::ranges::to<std::vector>();
                std::ranges::for_each(borrowed(object->contains("stated") ? &held : nullptr), [&](Record& own_record) { state_only(own_record, places); });
            };
            return each(*object, key).transform(settle);
        };
        const auto restore = [&] {
            auto name = held.name;
            held = standing != nullptr ? *standing : held;
            held.name = std::move(name);
            return standing != nullptr ? std::expected<void, Refusal>{} : refused(material_refusal_absent, place, "stands on no preset to return to");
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
        const auto [least, most] =
            parameter.case_count > 0U ? std::ranges::minmax(viewed(parameter.cases, parameter.case_count) | std::views::transform(&material_case::value)) : std::ranges::min_max_result<std::int64_t>{};
        return !is_case(parameter, value) ? refused(material_refusal_outside,
                                                place,
                                                std::format("is {}, no choice of it. {}", printed_number(value), offered({}, cases_of(parameter))),
                                                {static_cast<double>(least), static_cast<double>(most)})
               : !fits(parameter, value)  ? refused(material_refusal_outside,
                                                place,
                                                std::format("is {}{}, outside {} to {}", printed_number(value), unit, printed_number(parameter.least), printed_number(parameter.most)),
                                                {parameter.least, parameter.most})
                                          : std::expected<void, Refusal>{};
    }

    auto control(const Control& held, const material_parameter& parameter, const std::string& place, const Address& at, const Row& row, const Scope& scope) -> std::expected<void, Refusal> {
        const auto word = parameter_scalar_size(parameter.scalar);
        const auto write = [&](std::uint32_t lane, double value) {
            with_scalar(parameter.scalar, [&]<typename Number> { put(made.at({.list = at.list, .offset = at.offset + lane * word}), static_cast<Number>(value)); });
        };
        const auto named = [&] -> std::expected<void, Refusal> {
            const auto entry = [&] -> std::expected<std::uint32_t, Refusal> {
                const auto names = entry_names(parameter, scope).value_or(std::vector<std::string>{});
                const auto found = std::ranges::find(names, held.name);
                return found != names.end() ? std::expected<std::uint32_t, Refusal>{static_cast<std::uint32_t>(found - names.begin() + 1)}
                                            : refused(material_refusal_unknown, place, std::format("is {}, no entry of {}. {}", quoted(held.name), parameter.part, offered(held.name, names)));
            };
            const auto number = [&] {
                return parameter.kind == material_parameter_kind_surface ? numbering.get().surface(held.name, place)
                       : parameter.kind == material_parameter_kind_word  ? std::expected<std::uint32_t, Refusal>{word_number(held.name)}
                                                                         : entry();
            };
            return limited ? number().transform([&](std::uint32_t found) { write(0U, found); }) : std::expected<void, Refusal>{};
        };
        const auto lane = [&](std::uint32_t index) {
            write(index, held.lanes[index]);
            return limited ? allowed(parameter, held.lanes[index], parameter.lanes > 1U ? indexed(place, index) : place) : std::expected<void, Refusal>{};
        };
        const auto followed = [&](const Follower& follower) -> std::expected<void, Refusal> {
            const auto spot = parameter.lanes == follower.lanes ? place : indexed(place, follower.first);
            const auto field = joined(spot, "field");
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
                            .reach = (parameter.flags & material_parameter_flags_piece) != 0U ? field_reach_piece : follower.reach,
                            .offset = static_cast<std::uint32_t>(at.offset - (at.list == 0U ? 0UZ : row.index * entry_stride) + follower.first * word),
                            .lanes = follower.lanes,
                            .scalar = parameter.scalar,
                            .rows = row.list,
                            .row = row.index,
                        });
                });
            };
            return at.list != 0U && row.list == 0U ? refused(material_refusal_unfit, spot, "lies in a list inside a list, where no control follows a field")
                   : at.list != 0U && !numbering.get().even(follower.source)
                       ? refused(material_refusal_unfit, field, "varies over the surface. One list serves the whole surface, so its controls follow a field_value")
                       : numbering.get().field(follower.source, field).and_then(keep);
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
                const auto titled = is_title(parameter) && !held.name.empty() ? std::vector{Control{.name = held.name}} : stated;
                return each(std::views::enumerate(titled), [&](const auto& item) -> std::expected<void, Refusal> {
                    const auto& [entry, one] = item;
                    const auto number = static_cast<std::size_t>(entry);
                    const bool empty =
                        parameter.count > 0U && one.name.empty() && one.followers.empty() && std::ranges::all_of(one.lanes, [](double value) static { return std::is_eq(value <=> 0.0); });
                    return empty
                               ? std::expected<void, Refusal>{}
                               : control(
                                     one, parameter, is_list(parameter) ? indexed(spot, number) : spot, {.list = own.list, .offset = own.offset + number * entry_size(parameter, nullptr)}, row, scope);
                });
            };
            const auto parts = [&](const std::vector<Record>& held_records) {
                const bool list = parameter.kind == material_parameter_kind_rows;
                const auto target = list ? listed(std::vector<std::byte>(held_records.size() * part->size), own) : own.list;
                std::ranges::for_each(borrowed(list ? &held_records : nullptr),
                    [&](const std::vector<Record>& entries) { put(made.at({.list = own.list, .offset = own.offset + sizeof(void*)}), static_cast<std::uint32_t>(entries.size())); });
                const auto stride = std::exchange(entry_stride, list ? part->size : entry_stride);
                const auto outcome = each(std::views::enumerate(held_records), [&](const auto& item) {
                    const auto& [entry, one] = item;
                    const auto number = static_cast<std::size_t>(entry);
                    const auto named = !is_list(parameter) ? spot : one.name.empty() ? indexed(spot, number) : joined(spot, one.name);
                    const Row next = !list ? row : at.list == 0U ? Row{.list = static_cast<std::uint32_t>(own.offset) + 1U, .index = static_cast<std::uint32_t>(number)} : Row{};
                    return record(one, named, {.list = target, .offset = (list ? 0UZ : own.offset) + number * part->size}, next, &scope);
                });
                entry_stride = stride;
                return outcome;
            };
            const auto picture = [&](const Picture& slot) {
                const auto& text = made.texts.emplace_back(slot.path);
                put(made.at(own), field_picture_slot{.texture = slot.texture, .path = text.c_str(), .content = slot.content, .slot = 0U});
                made.pictures.push_back({.place = spot, .at = own});
                return std::expected<void, Refusal>{};
            };
            const auto guide = [&](const Guide& slot) {
                const bool driven = limited && (!slot.source.name.empty() || !slot.source.own.empty());
                return (driven ? numbering.get().field(slot.source, joined(spot, "field")) : std::expected<std::uint32_t, Refusal>{0U}).and_then([&](std::uint32_t number) {
                    const auto side = [&](std::size_t axis) { return static_cast<float>(slot.extent[axis]); };
                    put(made.at(own), material_guide{.field = number, .lane = slot.lane, .extent = {.x = side(0U), .y = side(1U)}});
                    return answer(slot.response, parameter, joined(spot, "knots"), {.list = own.list, .offset = own.offset + __builtin_offsetof(material_guide, response)});
                });
            };
            const auto response = [&](const Response& slot) { return answer(slot, parameter, joined(spot, "knots"), own); };
            const auto source = [&](const Source& from) {
                const bool named = limited && (!from.name.empty() || !from.own.empty());
                return (named ? numbering.get().field(from, spot) : std::expected<std::uint32_t, Refusal>{0U}).transform([&](std::uint32_t number) { put(made.at(own), number); });
            };
            return std::visit(Overloaded{controls, parts, picture, guide, response, source}, held.values[index].held);
        });
    }

    std::size_t entry_stride{};
};

// --- [LISTED_PRESETS]

auto numbers_in(const glz::generic& values, const std::string& path) -> std::array<double, 4U> {
    std::array<double, 4U> made{};
    std::ranges::transform(rows_in(values, path) | std::views::take(made.size()), made.begin(), [](const glz::generic& lane) static {
        const auto* const held = lane.get_if<double>();
        return held != nullptr ? double{static_cast<float>(*held)} : 0.0;
    });
    return made;
}

struct Listed_reader {
    std::reference_wrapper<const Catalog> catalog;

    auto step(const glz::generic& row) const -> std::expected<Step, Refusal> {
        const auto name = text_in(row, "stage");
        const auto definition = catalog.get().record(name);
        return !definition ? refused(material_refusal_unknown, std::string{name}, "is a field no listing describes")
                           : record(*definition, row, {}).transform([](Record held) static { return Step{.record = std::move(held)}; });
    }

    auto source(const glz::generic& row) const -> std::expected<Source, Refusal> {
        const auto field = member(row, "field");
        return field ? step(*field).transform([](Step made) static { return Source{.own = {std::move(made)}}; }) : std::expected<Source, Refusal>{Source{}};
    }

    static auto response(const glz::generic& row) -> Response {
        const auto knots = rows_in(row, "knots") | std::views::transform([](const glz::generic& item) static {
            glz::generic::object_t lanes{};
            const auto* const pair = item.get_if<glz::generic::array_t>();
            lanes["value"] = pair != nullptr && pair->size() == 2U ? pair->back() : glz::generic{};
            lanes["at"] = glz::generic(glz::generic::array_t{pair != nullptr && !pair->empty() ? pair->front() : glz::generic{}});
            return Knot{.at = static_cast<float>(numbers_in(glz::generic(lanes), "at").front()), .value = numbers_in(glz::generic(lanes), "value")};
        }) | std::ranges::to<std::vector>();
        return {
            .knots = knots,
            .blend = case_of<field_blend>(text_in(row, "blend")).value_or(field_blend{}),
            .measure = case_of<field_measure>(text_in(row, "measure")).value_or(field_measure{}),
        };
    }

    auto record(const Definition& definition, const glz::generic& row, const std::string& place) const -> std::expected<Record, Refusal> {
        const glz::generic none{};
        const auto section = [&](std::string_view key) -> const glz::generic& {
            const auto held = member(row, key);
            return held ? *held : none;
        };
        const auto& values = section("values");
        const auto& names = section("names");
        const auto& lists = section("rows");
        const auto& follows = section("follows");
        const auto& responses = section("responses");
        const auto& pictures = section("pictures");
        Record made{.definition = &definition, .base = std::string{text_in(section("bases"), place)}};
        const auto read = [&](const auto& item) -> std::expected<void, Refusal> {
            const auto& [parameter, part] = item;
            const auto path = joined(place, parameter.name);
            const auto spots = std::views::indices(std::max(1U, parameter.count))
                               | std::views::transform([&](std::uint32_t index) { return parameter.count > 0U ? indexed(path, index) : path; })
                               | std::ranges::to<std::vector>();
            const auto keep = [&](auto held) { made.values.push_back({.held = std::move(held)}); };
            const auto controls = [&] {
                std::vector<Control> held{};
                return each(spots, [&](const std::string& spot) {
                    const auto drive = member(follows, spot);
                    const glz::generic& driven = drive ? *drive : none;
                    auto& control = held.emplace_back(Control{.lanes = numbers_in(values, spot)});
                    return source(driven).transform([&](Source from) {
                        const auto count = from.own.size();
                        control.followers.insert(control.followers.end(),
                            count,
                            Follower{
                                .source = std::move(from),
                                .response = response(driven),
                                .lane = case_of<field_lane>(text_in(driven, "lane")).value_or(parameter.lanes > 1U ? field_lane_each : field_lane_x),
                                .reach = case_of<field_reach>(text_in(driven, "reach")).value_or(field_reach_texel),
                                .lanes = parameter.lanes,
                            });
                    });
                }).transform([&] { keep(std::move(held)); });
            };
            const auto parts = [&] {
                std::vector<Record> held{};
                return each(spots, [&](const std::string& spot) {
                    return record(*part, row, spot).transform([&](Record entry) {
                        entry.name = text_in(names, spot);
                        held.push_back(std::move(entry));
                    });
                }).transform([&] { keep(std::move(held)); });
            };
            const auto rows = [&] {
                std::vector<Record> held{};
                return each(rows_in(lists, path), [&](const glz::generic& listed) {
                    return record(*part, listed, {}).transform([&](Record entry) {
                        entry.name = text_in(listed, "name");
                        held.push_back(std::move(entry));
                    });
                }).transform([&] { keep(std::move(held)); });
            };
            const auto drive = member(follows, path);
            const glz::generic& driven = drive ? *drive : none;
            const auto guide = [&] {
                const auto stated = member(values, path);
                auto answer = response(driven);
                answer.knots.insert(answer.knots.end(), stated && answer.knots.empty() ? 1U : 0U, Knot{.value = numbers_in(values, path)});
                return source(driven).transform(
                    [&](Source from) { keep(Guide{.source = std::move(from), .response = std::move(answer), .lane = case_of<field_lane>(text_in(driven, "lane")).value_or(field_lane_x)}); });
            };
            const auto plain = [&](auto held) {
                keep(std::move(held));
                return std::expected<void, Refusal>{};
            };
            switch (parameter.kind) {
            case material_parameter_kind_number:
            case material_parameter_kind_color:
            case material_parameter_kind_choice:
            case material_parameter_kind_entry:
            case material_parameter_kind_surface:
            case material_parameter_kind_word:
                return controls();
            case material_parameter_kind_part:
                return parts();
            case material_parameter_kind_rows:
                return rows();
            case material_parameter_kind_picture:
                return plain(Picture{.path = std::string{text_in(pictures, path)}, .content = case_of<field_picture_content>(text_in(driven, "content")).value_or(field_picture_content{})});
            case material_parameter_kind_guide:
                return guide();
            case material_parameter_kind_response:
                return plain(response(member(responses, path).value_or(none)));
            case material_parameter_kind_field:
                return source(driven).transform([&](Source from) { keep(std::move(from)); });
            }
        };
        return each(members(definition), read).transform([&] { return std::move(made); });
    }
};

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
            .even = [](const Source& held) static { return !held.own.empty() && held.own.front().record.definition->name == "field_value"; },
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

auto joined(const std::string& path, std::string_view key) -> std::string { return path.empty() || key.starts_with('[') ? path + std::string{key} : std::format("{}.{}", path, key); }

auto indexed(const std::string& path, std::size_t index) -> std::string { return std::format("{}[{}]", path, index); }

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

// --- [DECODER]

auto Decoder::record(Record& held, const glz::generic& value, const std::string& place, const Record* _Nullable standing) const -> std::expected<void, Refusal> {
    return Record_decoder{*this}.record(held, value, place, standing);
}

auto Decoder::step(Step& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
    const auto* const object = value.get_if<glz::generic::object_t>();
    const auto stage = member(value, "stage");
    const auto chain = member(value, "chain");
    const auto wanted = std::string{text_in(value, "stage")};
    const auto definition = catalog.get().record(wanted);
    const auto usable = [&](const Definition& found) { return found.role != material_role_part && (found.role == material_role_field) == fields_only; };
    const auto names = [&] { return listed_names(catalog.get().records | std::views::filter(usable), &Definition::name); };
    const auto begin = [&] -> std::expected<void, Refusal> {
        const auto lay = [&] {
            const bool alone = std::ranges::all_of(*object, [](const auto& row) static { return row.first == "stage" || row.first == "name" || row.first == "on" || row.first == "with"; });
            const auto usual = alone && !definition->presets.empty() ? preset_record(catalog, *definition, definition->presets.front().name) : std::nullopt;
            held = {.record = usual.value_or(blank(*definition))};
            return std::expected<void, Refusal>{};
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
        const auto reset = [&] {
            into.reset();
            return std::expected<void, Refusal>{};
        };
        const auto named = [&] {
            into = Input{.surface = *name};
            return is_name(*name) ? std::expected<void, Refusal>{} : refused(material_refusal_unfit, at, std::format("is {}, no name of a surface", shown(stated)));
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
            const auto drop = [&] {
                held.handed.erase(row.first);
                return std::expected<void, Refusal>{};
            };
            return row.second.is_null() ? drop() : Record_decoder{*this}.source(held.handed[row.first], row.second, joined(at, row.first));
        };
        return rows != nullptr ? each(*rows, one) : refused(material_refusal_unfit, at, std::format("is {}, no fields for the chain", shown(stated)));
    };
    const auto repeated = [&](const glz::generic& stated, const std::string& at) -> std::expected<void, Refusal> {
        const material_parameter times{.name = "times", .code = "1", .least = 1.0, .most = 1024.0, .scalar = parameter_scalar_uint32, .lanes = 1U};
        const auto count = [&](const glz::generic& item, const std::string& spot) {
            return lane_of(times, item, spot).and_then([&](double number) { return Writer::allowed(times, number, spot).transform([&] { held.repeat.times = static_cast<std::uint32_t>(number); }); });
        };
        const auto key = [&](const auto& row) {
            const auto spot = joined(at, row.first);
            return row.first == "times"   ? count(row.second, spot)
                   : row.first == "field" ? write_text(held.repeat.field, row.second, spot)
                                          : refused(material_refusal_unknown, spot, "is no part of a repeat. Fits: times, field");
        };
        const auto once = [&] {
            held.repeat = {};
            return std::expected<void, Refusal>{};
        };
        const auto* const object_held = stated.get_if<glz::generic::object_t>();
        return stated.is_null() ? once() : object_held != nullptr ? each(*object_held, key) : count(stated, at);
    };
    const auto change = [&] {
        const bool laid = !held.chain.empty();
        const auto own = [&](const auto& row) -> std::expected<void, Refusal> {
            const auto at = joined(place, row.first);
            return row.first == "on" && !fields_only     ? input(held.on, row.second, at)
                   : row.first == "with" && !fields_only ? input(held.with, row.second, at)
                   : row.first == "fields" && laid       ? handed(row.second, at)
                   : row.first == "repeat" && laid       ? repeated(row.second, at)
                   : row.first == "name" && laid         ? write_name(held.record.name, row.second, at)
                   : laid && row.first != "chain"        ? refused(material_refusal_unknown, at, "is no part of a laid chain. Fits: chain, on, fields, repeat, name")
                                                         : std::expected<void, Refusal>{};
        };
        const auto rest = [&] {
            glz::generic::object_t kept{};
            std::ranges::for_each(*object | std::views::filter([this](const auto& row) { return !std::ranges::contains(std::span{step_words}.first(fields_only ? 2U : 4U), row.first); }),
                [&](const auto& row) { kept[row.first] = row.second; });
            return laid || kept.empty() ? std::expected<void, Refusal>{} : record(held.record, glz::generic(std::move(kept)), place, nullptr);
        };
        return each(*object, own).and_then(rest);
    };
    return object == nullptr ? refused(material_refusal_unfit, place, std::format("is {}, no {}", shown(value), fields_only ? "field" : "stage or chain"))
           : !stage && !chain && held.record.definition == nullptr && held.chain.empty()
               ? refused(material_refusal_unfit, place, std::format("names no {}", fields_only ? "field type in stage" : "stage or chain"))
               : (stage      ? begin()
                     : chain ? begin_chain()
                             : std::expected<void, Refusal>{})
                     .and_then(change);
}

auto Decoder::steps(std::vector<Step>& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
    const auto* const rows = value.get_if<glz::generic::array_t>();
    const auto* const object = value.get_if<glz::generic::object_t>();
    const auto replaced = [&] {
        std::vector<Step> made{};
        return each(std::views::indices(rows->size()), [&](std::size_t index) { return step(made.emplace_back(), (*rows)[index], indexed(place, index)); }).transform([&] { held = std::move(made); });
    };
    const auto change = [&](const auto& row) -> std::expected<void, Refusal> {
        const auto at = joined(place, row.first);
        const auto named = std::ranges::find_if(held, [&](const Step& one) { return one.record.name == row.first; });
        const auto index = named != held.end() ? std::optional{static_cast<std::size_t>(named - held.begin())} : index_of(row.first);
        const bool inside = index && *index < held.size();
        const bool grows = index && *index <= held.size() && (*index == held.size() || inserted == at);
        const auto erase = [&] {
            held.erase(held.begin() + static_cast<std::ptrdiff_t>(*index));
            return std::expected<void, Refusal>{};
        };
        const auto add = [&] {
            Step made{};
            return step(made, row.second, at).transform([&] { held.insert(held.begin() + static_cast<std::ptrdiff_t>(*index), std::move(made)); });
        };
        return row.second.is_null() && inside ? erase()
               : grows                        ? add()
               : inside                       ? step(held[*index], row.second, at)
                                              : refused(material_refusal_absent,
                                                    at,
                                                    std::format("is no stage of {}. {}", held.size(), offered(row.first, listed_names(held, [](const Step& one) static { return one.record.name; }))));
    };
    const auto clear = [&] {
        held.clear();
        return std::expected<void, Refusal>{};
    };
    return value.is_null()     ? clear()
           : rows != nullptr   ? replaced()
           : object != nullptr ? each(*object, change)
                               : refused(material_refusal_unfit, place, std::format("is {}, no list of stages", shown(value)));
}

auto Decoder::named_steps(std::map<std::string, Step>& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
    const auto* const object = value.get_if<glz::generic::object_t>();
    const auto change = [&](const auto& row) -> std::expected<void, Refusal> {
        const auto at = joined(place, row.first);
        const auto known = held.find(row.first);
        const auto erase = [&] {
            held.erase(known);
            return std::expected<void, Refusal>{};
        };
        const auto write = [&] {
            auto next = known != held.end() ? known->second : Step{};
            return step(next, row.second, at).transform([&] {
                next.record.name.clear();
                held.insert_or_assign(row.first, std::move(next));
            });
        };
        const auto names = [&] { return listed_names(held, [](const auto& item) static { return item.first; }); };
        return !is_name(row.first)                                   ? refused(material_refusal_unfit, at, "is no name. A name has no dot or bracket and is not empty")
               : known == held.end() && !member(row.second, "stage") ? refused(material_refusal_absent, at, std::format("is no field. {}", offered(row.first, names())))
               : row.second.is_null()                                ? erase()
                                                                     : write();
    };
    return object != nullptr ? each(*object, change) : refused(material_refusal_unfit, place, std::format("is {}, no object of named fields", shown(value)));
}

// --- [IMPORTER]

auto Importer::source(std::uint32_t number, const std::string& at) const -> std::expected<Source, Refusal> {
    const auto field = [&] -> const material_node& { return fields[number - 1U]; };
    const auto named = [&] {
        const auto own = viewed(field().entries, field().entry_count);
        const auto whole = std::ranges::find_if(own, [](const material_entry& entry) static { return *entry.place == '\0' && entry.name != nullptr; });
        return whole != own.end() ? std::string{whole->name} : std::string{};
    };
    const auto placed = [&] {
        const Importer before{.catalog = catalog, .fields = fields.first(number - 1U), .surface = surface};
        return before.step(field(), at).transform([](Step made) static { return Source{.own = {std::move(made)}}; });
    };
    const auto known = fields.size() + added.size();
    return number == 0U             ? std::expected<Source, Refusal>{Source{}}
           : number > known         ? refused(material_refusal_absent, at, std::format("counts field {} of {}", number, known))
           : number > fields.size() ? std::expected<Source, Refusal>{Source{.name = added[number - fields.size() - 1U]}}
           : named().empty()        ? placed()
                                    : std::expected<Source, Refusal>{Source{.name = named()}};
}

auto Importer::step(const material_node& node, const std::string& place) const -> std::expected<Step, Refusal> {
    const auto definition = catalog.get().record(node.stage);
    const auto entries = viewed(node.entries, node.entry_count);
    const auto text = [](const char* _Nullable held) static { return std::string{held != nullptr ? held : ""}; };
    const auto response = [](const field_response& held) static {
        return Response{
            .knots = viewed(held.knots.first, held.knots.count) | std::views::transform([](const field_knot& knot) static {
                return Knot{.at = knot.at, .value = {double{knot.value.x}, double{knot.value.y}, double{knot.value.z}, double{knot.value.w}}};
            }) | std::ranges::to<std::vector>(),
            .blend = held.blend,
            .measure = held.measure,
        };
    };
    const auto tree = [&](this const auto& self, const Definition& of, std::span<const std::byte> bytes, const std::string& path) -> std::expected<Record, Refusal> {
        const auto entry = std::ranges::find_if(entries, [&](const material_entry& held) { return path == held.place; });
        Record made{.definition = &of};
        std::ranges::for_each(borrowed(entry != entries.end() ? &*entry : nullptr), [&](const material_entry& held) {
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
                    const auto number = static_cast<std::uint32_t>(one.lanes[0]);
                    one.name = parameter.kind == material_parameter_kind_surface && number > 0U && surface ? surface(number) : std::string{};
                    one.lanes[0] = one.name.empty() ? one.lanes[0] : 0.0;
                    return one;
                }) | std::ranges::to<std::vector>());
                return std::expected<void, Refusal>{};
            };
            const auto rows = [&] {
                const auto count = std::size_t{got<std::uint32_t>(own.subspan(sizeof(void*)))};
                return records(viewed(static_cast<const std::byte*>(got<const void*>(own)), count * part->size), count);
            };
            const auto picture = [&] {
                const auto slot = got<field_picture_slot>(own);
                keep(Picture{.path = text(slot.path), .content = slot.content, .texture = slot.texture});
                return std::expected<void, Refusal>{};
            };
            const auto guide = [&] {
                const auto slot = got<material_guide>(own);
                return source(slot.field, joined(joined(place, at), "field")).transform([&](Source from) {
                    keep(Guide{.source = std::move(from), .response = response(slot.response), .lane = slot.lane, .extent = {double{slot.extent.x}, double{slot.extent.y}}});
                });
            };
            const auto answer = [&] {
                keep(response(got<field_response>(own)));
                return std::expected<void, Refusal>{};
            };
            switch (parameter.kind) {
            case material_parameter_kind_number:
            case material_parameter_kind_color:
            case material_parameter_kind_choice:
            case material_parameter_kind_entry:
            case material_parameter_kind_surface:
            case material_parameter_kind_word:
                return controls();
            case material_parameter_kind_part:
                return records(own, std::max(1U, parameter.count));
            case material_parameter_kind_rows:
                return rows();
            case material_parameter_kind_picture:
                return picture();
            case material_parameter_kind_guide:
                return guide();
            case material_parameter_kind_response:
                return answer();
            case material_parameter_kind_field:
                return source(got<std::uint32_t>(own), joined(place, at)).transform([&](Source from) { keep(std::move(from)); });
            }
        };
        return each(members(of), read).transform([&] { return std::move(made); });
    };
    const auto attach = [&](Record& held, const field_control& control, std::size_t index, bool follows) -> std::expected<void, Refusal> {
        const auto at = std::format("{}.{}[{}]", place, follows ? "controls" : "held", index);
        auto* const rows = control.rows > 0U ? rows_at(held, control.rows - 1U) : nullptr;
        const auto lane = control.rows == 0U ? control_at(held, control.offset) : rows != nullptr && control.row < rows->size() ? control_at((*rows)[control.row], control.offset) : std::nullopt;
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
            return taken ? refused(material_refusal_repeated, at, "follows a field on a lane that follows one already") : std::expected<void, Refusal>{};
        };
        return !lane || control.lanes == 0U || lane->index + control.lanes > Control{}.lanes.size()
                   ? refused(material_refusal_absent, at, std::format("addresses no lanes of one control of {}", node.stage))
               : control.field == 0U ? refused(material_refusal_unfit, at, "names no field to follow")
                                     : source(control.field, joined(at, "field")).and_then(drive);
    };
    const auto controls = viewed(node.controls, node.control_count);
    const auto rested = viewed(node.held, node.held_count);
    const auto finish = [&](Record held) {
        return each(std::views::indices(controls.size()), [&](std::size_t index) {
            return attach(held, controls[index], index, true);
        }).and_then([&] {
              return each(std::views::indices(rested.size()), [&](std::size_t index) { return attach(held, rested[index], index, false); });
          }).transform([&] {
            trim(held);
            name_entries(held, nullptr);
            const auto usual = node.stated == nullptr ? standard_of(catalog, held, nullptr) : std::nullopt;
            const auto places = viewed(node.stated, node.stated_count) | std::views::transform(text) | std::ranges::to<std::vector>();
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
                                                                                       : tree(*definition, viewed(static_cast<const std::byte*>(node.record), node.size), {}).and_then(finish);
}

// --- [PRESETS]

auto preset_graph(const Catalog& catalog, const Definition& definition, const glz::generic& row) -> std::expected<Listed_preset, Refusal> {
    Preset_fields fields{.catalog = catalog};
    const auto place = std::format("{}.{}", definition.name, text_in(row, "name"));
    return Listed_reader{catalog}.record(definition, row, {}).and_then([&](Record held) {
        trim(held);
        name_entries(held, nullptr);
        return node_of(catalog, held, place, fields.numbering()).transform([&](Node made) { return Listed_preset{.record = std::move(made), .fields = std::move(fields.nodes)}; });
    });
}

auto preset_record(const Catalog& catalog, const Definition& definition, std::string_view name) -> std::optional<Record> {
    return definition.preset(name).and_then([&](const material_preset& preset) {
        const Importer reader{.catalog = catalog, .fields = viewed(preset.fields, preset.field_count)};
        return reader.step(*preset.node, std::string{name})
            .transform([&](Step made) {
                state_only(made.record, {});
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
    each_leaf(record, {}, [&](const std::string& at, Value& value) { value.stated = value.stated || std::ranges::contains(before, at); });
}

// --- [CONVERSIONS]

auto blank(const Definition& definition) -> Record {
    return {
        .definition = &definition,
        .values = members(definition) | std::views::transform([](const auto& row) static {
            const auto& [parameter, part] = row;
            return blank_value(parameter, part);
        }) | std::ranges::to<std::vector>(),
    };
}

auto node_of(const Catalog& catalog, const Record& record, const std::string& place, const Numbering& numbering) -> std::expected<Node, Refusal> {
    const auto written = [&](const Record& held, bool limited) {
        Writer writer{.numbering = numbering, .limited = limited};
        writer.made.record.resize(held.definition->size);
        return writer.record(held, place, {}, {}, nullptr).transform([&] { return std::move(writer.made); });
    };
    std::vector<Entry> entries{};
    const auto collect = [&](this const auto& self, const Record& held, const std::string& path) -> void {
        entries.insert(entries.end(), held.name.empty() && held.base.empty() && held.source.empty() ? 0U : 1U, Entry{.place = path, .name = held.name, .base = held.base, .source = held.source});
        std::ranges::for_each(std::views::zip(held.definition->parameters, held.values), [&](const auto& row) {
            const auto& [parameter, value] = row;
            const auto* const parts = std::get_if<std::vector<Record>>(&value.held);
            const auto at = joined(path, parameter.name);
            std::ranges::for_each(std::views::indices(parts != nullptr ? parts->size() : 0UZ), [&](std::size_t index) { self((*parts)[index], is_list(parameter) ? indexed(at, index) : at); });
        });
    };
    return written(record, true).and_then([&](Record_bytes made) {
        collect(record, {});
        const auto usual = standard_of(catalog, record, nullptr);
        auto standard =
            usual ? written(*usual, false).transform([](Record_bytes held) static { return std::optional{std::move(held)}; }) : std::expected<std::optional<Record_bytes>, Refusal>{std::nullopt};
        return std::move(standard).transform([&](std::optional<Record_bytes> held) {
            return Node{
                .stage = record.definition->name,
                .place = place,
                .made = std::move(made),
                .standard = std::move(held),
                .entries = std::move(entries),
                .stated = stated_in(record),
            };
        });
    });
}

auto rows_of(std::span<const Record> rows, const std::string& place, const Numbering& numbering) -> std::expected<Record_bytes, Refusal> {
    const auto stride = rows.empty() ? 0UZ : rows.front().definition->size;
    Writer writer{.numbering = numbering};
    writer.made.record.resize(rows.size() * stride);
    return each(std::views::indices(rows.size()), [&](std::size_t index) { return writer.record(rows[index], indexed(place, index), {.offset = index * stride}, {}, nullptr); }).transform([&] {
        return std::move(writer.made);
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
        set(made, "stated", stands(held) ? std::optional{glz::generic(places)} : std::nullopt);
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
    const auto knots = viewed(control.response.knots.first, control.response.knots.count) | std::views::transform([&](const field_knot& knot) {
        const std::array value{double{knot.value.x}, double{knot.value.y}, double{knot.value.z}, double{knot.value.w}};
        return glz::generic(glz::generic::array_t{glz::generic(double{knot.at}), lanes_json({}, value, control.lanes)});
    }) | std::ranges::to<glz::generic::array_t>();
    glz::generic::object_t made{};
    made["field"] = source_json(source);
    made["knots"] = glz::generic(knots);
    made["blend"] = glz::generic(name_of(control.response.blend));
    made["measure"] = glz::generic(name_of(control.response.measure));
    made["lane"] = glz::generic(name_of(control.lane));
    made["reach"] = glz::generic(name_of(control.reach));
    return made;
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
    const auto record = [&](this const auto& self, Record& held) -> void {
        std::ranges::for_each(held.values, [&](Value& value) {
            std::visit(Overloaded{
                           [&](std::vector<Control>& controls) {
                               std::ranges::for_each(controls | std::views::transform(&Control::followers) | std::views::join, [&](Follower& follower) { visit(follower.source); });
                           },
                           [&](std::vector<Record>& parts) { std::ranges::for_each(parts, self); },
                           [&](Guide& guide) { visit(guide.source); },
                           [&](Source& source) { visit(source); },
                           [](Picture&) static {},
                           [](Response&) static {}
                       },
                value.held);
        });
    };
    record(step.record);
    std::ranges::for_each(step.handed | std::views::values, visit);
}

auto each_name(Record& record, const std::function<void(const material_parameter&, Control&)>& visit) -> void {
    std::ranges::for_each(std::views::zip(std::views::indices(record.values.size()), record.values), [&](const auto& row) {
        const auto& [index, value] = row;
        const auto& parameter = record.definition->parameters[index];
        std::visit(Overloaded{
                       [&](std::vector<Control>& controls) { std::ranges::for_each(controls, [&](Control& control) { visit(parameter, control); }); },
                       [&](std::vector<Record>& parts) { std::ranges::for_each(parts, [&](Record& part) { each_name(part, visit); }); },
                       passed
                   },
            value.held);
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

}

auto material_error_destroy(const material_error* _Nullable error) noexcept -> void {
    std::default_delete<const graphics::materials::Told_error>{}(static_cast<const graphics::materials::Told_error*>(error));
}
