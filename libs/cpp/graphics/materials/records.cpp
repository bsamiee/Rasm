#include "records.hxx"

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

#include <algorithm>
#include <array>
#include <bit>
#include <charconv>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <variant>
#include <vector>

#include "catalog.hxx"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "design.h"
#include "following.hxx"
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
#include "library.h"
#include "slots.h"
#include "stage.h"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::One_of;
using data::outcomes::Overloaded;
using graphics::scheduling::Cause;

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

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto widest_line = 160UZ;
constexpr auto indentation = 4UZ;
constexpr auto longest_offer = 12UZ;
constexpr auto nearest_offers = 5UZ;
constexpr std::array<std::string_view, 4U> step_words{"stage", "chain", "on", "with"};
constexpr std::array name_kinds{material_parameter_kind_entry, material_parameter_kind_surface, material_parameter_kind_word};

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
    const auto every = std::ranges::fold_left(cases, std::uint32_t{}, [](std::uint32_t held, const material_case& item) static { return held | static_cast<std::uint32_t>(item.value); });
    const bool sums = value >= 0.0 && value <= static_cast<double>(every) && std::is_eq(std::trunc(value) <=> value) && (static_cast<std::uint32_t>(value) & ~every) == 0U;
    return is_combined(parameter) ? sums : cases.empty() || std::ranges::any_of(cases, [&](const material_case& held) { return std::is_eq(static_cast<double>(held.value) <=> value); });
}

auto nearest(const material_parameter& parameter, double value) -> double {
    const auto cases = borrowed(parameter.cases, parameter.case_count);
    return fits(parameter, value) && is_case(parameter, value) ? value : cases.empty() ? std::clamp(value, parameter.usual_least, parameter.usual_most) : static_cast<double>(cases.front().value);
}

auto settle(Record& record) -> void {
    std::ranges::for_each(std::views::zip(record.definition->parameters, record.values), [](const auto& row) static -> void {
        const auto& [parameter, value] = row;
        std::ranges::for_each(value.controls | std::views::take(parameter.count == 0U && !value.stated ? 1 : 0),
            [&](Control& control) { std::ranges::for_each(control.lanes | std::views::take(parameter.lanes), [&](double& lane) { lane = nearest(parameter, lane); }); });
    });
}

auto entry_of(auto& rows [[clang::lifetimebound]], const Record& wanted, std::size_t index) {
    const auto named = std::ranges::find_if(rows, [&](const Record& held) { return !wanted.name.empty() && held.name == wanted.name; });
    const bool same = index < rows.size() && (wanted.name.empty() || rows[index].name.empty());
    return borrowed(named != rows.end() ? &*named : same ? &rows[index] : nullptr);
}

// --- [ENCODING]

auto number_json(const material_parameter& parameter, double value) -> glz::generic {
    const auto cases = borrowed(parameter.cases, parameter.case_count);
    const auto choice = std::ranges::find_if(cases, [&](const material_case& held) { return std::is_eq(static_cast<double>(held.value) <=> value); });
    const auto sum = [&] {
        const auto held = static_cast<std::uint64_t>(value);
        return cases | std::views::filter([&](const material_case& one) {
            const auto bits = static_cast<std::uint64_t>(one.value);
            return bits != 0U && (bits & held) == bits;
        }) | std::views::transform([](const material_case& one) static {
            return glz::generic(std::string_view{one.name});
        }) | std::ranges::to<glz::generic::array_t>();
    };
    return choice != cases.end() ? glz::generic(std::string_view{choice->name}) : is_combined(parameter) && is_case(parameter, value) ? glz::generic(sum()) : glz::generic(value);
}

auto lanes_json(const material_parameter& parameter, std::span<const double> value, std::uint32_t lanes) -> glz::generic {
    const auto held = value | std::views::take(lanes);
    const auto number = [&](double lane) { return number_json(parameter, lane); };
    const bool even = parameter.kind != material_parameter_kind_color && std::ranges::all_of(held, [&](double lane) { return std::is_eq(lane <=> value.front()); });
    return even ? number(value.front()) : json_array(held, number);
}

auto source_json(const Source& source) -> glz::generic { return source.own.empty() ? glz::generic(std::string_view{source.name}) : json_of(source.own.front()); }

auto response(const field_response& held) -> Response {
    return {
        .knots = borrowed(held.knots.first, held.knots.count) | std::views::transform([](const field_knot& knot) static {
            return Knot{.at = knot.at, .value = {double{knot.value.x}, double{knot.value.y}, double{knot.value.z}, double{knot.value.w}}};
        }) | std::ranges::to<std::vector>(),
        .blend = held.blend,
        .measure = held.measure,
    };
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

auto input_json(const Input& input) -> glz::generic {
    return input.surface.empty() ? json_array(input.steps, [](const Step& step) static { return json_of(step); }) : glz::generic(std::string_view{input.surface});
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

auto stated_in(const Record& record) -> std::vector<std::string> {
    return values_in(record) | std::views::filter([](const auto& held) static { return held.value.get().stated; }) | std::views::transform([](const auto& held) static {
        return held.seat.place;
    }) | std::ranges::to<std::vector>();
}

auto state_only(Record& record, std::vector<std::string> places) -> void {
    std::ranges::sort(places);
    std::ranges::for_each(values_in(record), [&](const auto& held) { held.value.get().stated = std::ranges::binary_search(places, held.seat.place); });
}

auto state_differences(Record& record, const Record& standard) -> void {
    std::ranges::for_each(pairs_in(record, standard, {}),
        [](const Paired_value& held) static { held.mine.get().stated = !held.theirs.transform([&](const Value& usual) { return alike(held.parameter, held.mine, usual); }).value_or(false); });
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

auto entry_rows(const material_parameter& parameter, std::span<const std::reference_wrapper<const Record>> scope) -> std::optional<const std::vector<Record>&> {
    return std::ranges::fold_left(scope, std::optional<const std::vector<Record>&>{}, [&](std::optional<const std::vector<Record>&> outer, const Record& held) {
        return list_at(held, text_of(parameter.part)).or_else([&] { return outer; });
    });
}

auto name_entries(Record& record, std::vector<std::reference_wrapper<const Record>> scope) -> void {
    scope.emplace_back(record);
    std::ranges::for_each(std::views::zip(record.definition->parameters, record.values), [&](const auto& row) -> void {
        const auto& [parameter, value] = row;
        const auto counts = [&](const Control& control) { return parameter.kind == material_parameter_kind_entry && control.lanes[0] >= 1.0; };
        std::ranges::for_each(value.records, [&](Record& entry) { name_entries(entry, scope); });
        std::ranges::for_each(value.controls | std::views::filter(counts), [&](Control& control) {
            const auto rows = entry_rows(parameter, scope);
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

auto control_at(Record& record, const field_control& wanted) -> std::optional<Lane> {
    const auto values = values_in(record);
    const auto found = std::ranges::find_if(values, [&](const auto& held) {
        const auto end = held.seat.offset + control_size(held.parameter) * held.value.get().controls.size();
        return held.seat.list == wanted.rows && held.seat.row == (wanted.rows != 0U ? wanted.row : 0U) && wanted.offset >= held.seat.offset && wanted.offset < end;
    });
    const auto here = [&] -> std::optional<Lane> {
        const auto inside = wanted.offset - found->seat.offset;
        const auto word = parameter_scalar_size(found->parameter.get().scalar);
        const auto size = control_size(found->parameter);
        return word != 0U && size != 0UZ && inside % word == 0U ? std::optional{Lane{.control = found->value.get().controls[inside / size], .index = static_cast<std::uint32_t>(inside % size / word)}}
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
    return held == nullptr ? unfit(value, place, ", no number")
           : !std::isfinite(kept())
               ? refused(material_refusal_outside, place, std::format("is {}, more than its {} bits hold", shown(value), 8U * parameter_scalar_size(scalar)), {-widest, widest}, *held)
               : std::expected<double, Refusal>{kept()};
}

auto allowed(const material_parameter& parameter, double value, const std::string& place, std::uint32_t row = 0U) -> std::expected<void, Refusal> {
    const auto unit = std::string_view{parameter.code} == "1" || std::string_view{parameter.code}.empty() ? std::string{} : std::format(" {}", parameter.code);
    const auto [least, most] =
        parameter.case_count > 0U ? std::ranges::minmax(borrowed(parameter.cases, parameter.case_count) | std::views::transform(&material_case::value)) : std::ranges::min_max_result<std::int64_t>{};
    return !is_case(parameter, value) ? refused(material_refusal_outside,
                                            place,
                                            std::format("is {}, no choice of it. {}", printed_number(value), offered({}, cases_of(parameter))),
                                            {static_cast<double>(least), static_cast<double>(most)},
                                            value,
                                            row)
           : !fits(parameter, value)  ? refused(material_refusal_outside,
                                            place,
                                            std::format("is {}{}, outside {} to {}", printed_number(value), unit, printed_number(parameter.least), printed_number(parameter.most)),
                                            {parameter.least, parameter.most},
                                            value,
                                            row)
                                      : accepted();
}

auto lane_of(const material_parameter& parameter, const glz::generic& value, const std::string& place) -> std::expected<double, Refusal> {
    const auto* const names = is_combined(parameter) ? value.get_if<glz::generic::array_t>() : nullptr;
    const auto sum = [&] {
        return data::outcomes::fold(std::views::indices(names->size()), std::uint32_t{}, [&](std::uint32_t held, std::size_t index) {
            const auto at = indexed(place, index);
            return lane_of(parameter, (*names)[index], at).and_then([&](double one) { return allowed(parameter, one, at).transform([&] { return held | static_cast<std::uint32_t>(one); }); });
        }).transform([](std::uint32_t held) static { return static_cast<double>(held); });
    };
    const auto* const text = value.get_if<std::string>();
    const auto cases = borrowed(parameter.cases, parameter.case_count);
    const auto choice = std::ranges::find_if(cases, [&](const material_case& held) { return text != nullptr && *text == held.name; });
    return names != nullptr        ? sum()
           : text == nullptr       ? number(value, place, parameter.scalar)
           : cases.empty()         ? unfit(value, place, ", no number")
           : choice == cases.end() ? refused(material_refusal_unknown, place, std::format("is {}, no choice of it. {}", shown(value), offered(*text, cases_of(parameter))))
                                   : std::expected<double, Refusal>{static_cast<double>(choice->value)};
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
    return write_text(held, value, place).and_then([&] { return value.is_null() || is_name(held) ? accepted() : unfit(value, place, ". A name has no dot or bracket and is not empty"); });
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
               : grows && held.size() == most
                   ? refused(material_refusal_outside, at, std::format("is one more than the {} that fit", most), {0.0, static_cast<double>(most)}, static_cast<double>(held.size() + 1U))
               : grows  ? add()
               : inside ? read(*spot, row.second, at, *index)
                        : refused(material_refusal_absent, at, std::format("is no entry of {}. {}", held.size(), offered(row.first, listed_names(held, name))));
    });
}

auto distinct(const std::vector<Record>& rows, const std::string& place) -> std::expected<void, Refusal> {
    const auto named = listed_names(rows, &Record::name);
    const auto twice = std::ranges::find_if(named, [&](const std::string& name) { return !name.empty() && std::ranges::count(named, name) > 1; });
    return twice == named.end()
               ? accepted()
               : refused(material_refusal_repeated, indexed(place, static_cast<std::size_t>(twice - named.begin())), std::format("is named {}, as another entry is", json_string(*twice)));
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
    const auto outcome = value.is_null()      ? accepted().transform([&] { held.knots.clear(); })
                         : rows != nullptr    ? replaced()
                         : changes != nullptr ? change_list(held.knots, *changes, place, {}, std::size_t{field_rows_limit}, unnamed, Knot{}, change)
                                              : unfit(value, place, ", no list of knots");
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

auto traced(const std::string& path, const std::string& place) -> std::expected<std::vector<field_waypoint>, Refusal> {
    const std::vector<std::uint8_t> text(std::from_range, std::views::concat(path, std::views::single('\0')));
    std::vector<field_waypoint> rows(field_path_read(text.data(), path.size(), nullptr, 0U).count);
    const auto reading = field_path_read(text.data(), path.size(), rows.data(), static_cast<std::uint32_t>(rows.size()));
    return reading.stopped == 0U
               ? std::expected<std::vector<field_waypoint>, Refusal>{std::move(rows)}
               : refused(material_refusal_unfit, place, std::format("is no SVG path data from letter {} on, {}", reading.stopped, json_string(path.substr(reading.stopped - 1U, longest_offer))));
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

auto fitted(const glz::generic& value, const std::string& place) -> std::expected<glz::generic, Refusal> {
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
        const auto drawn = [&] {
            const auto* const paths = static_cast<const vector_paths*>(__builtin_assume_aligned(storage.data(), alignof(vector_paths)));
            std::vector<field_waypoint> rows(paths->sample_count);
            std::ranges::for_each(borrowed(rows.begin(), rows.end()), [&](field_waypoint& first) { vector_scroll_waypoints(paths, design.unit, &first); });
            return waypoints(rows);
        };
        return !storage.empty() && write(storage) == storage.size() ? std::expected<glz::generic, Refusal>{drawn()} : refused(material_refusal_unfit, place, "cannot draw this scroll");
    };
    return fault ? refused(material_refusal_unfit, place, glz::format_error(fault, description)) : contour(design.region, place + ".region", [&](const vector_paths& panel) {
        return contour(design.leaf, place + ".leaf", [&](const vector_paths& leaf) { return made(panel, leaf); });
    });
}

auto spelled(const Definition& part, const glz::generic& value, const std::string& place) -> std::optional<std::expected<glz::generic, Refusal>> {
    const auto* const path = part.name == glz::name_v<field_waypoint> ? value.get_if<std::string>() : nullptr;
    const auto* const rows = value.get_if<glz::generic::array_t>();
    const bool alone = rows != nullptr && !rows->empty() && part.parameters.size() == 1U;
    const bool drawn = alone && part.parameters.front().kind == material_parameter_kind_entry && std::ranges::all_of(*rows, &glz::generic::is_string);
    const auto entry = [&](glz::generic only) { return json_object(glz::generic::object_t{}, part.parameters.front().name, std::move(only)); };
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
    return part.name == glz::name_v<field_waypoint> && member(value, "scroll") ? std::optional{fitted(value, place)}
           : path != nullptr                                                   ? std::optional{traced(*path, place).transform(waypoints)}
           : drawn ? std::optional{std::expected<glz::generic, Refusal>{glz::generic(*rows | std::views::transform(letters) | std::views::join | std::ranges::to<glz::generic::array_t>())}}
           : alone && std::ranges::all_of(*rows, &glz::generic::is_number) ? std::optional{std::expected<glz::generic, Refusal>{glz::generic(numbers())}}
                                                                           : std::nullopt;
}

auto standing_on(const Catalog& catalog, const Record& record, const std::optional<const Record&>& inherited [[clang::lifetimebound]]) -> std::optional<const Record&> {
    const bool own = !record.base.empty() && !(inherited && inherited->base == record.base);
    return own ? preset_record(catalog, *record.definition, record.base).or_else([&] { return inherited; }) : inherited;
}

struct Record_decoder {
    Decoder decoder;
    bool listed{};

    // --- [SOURCES]

    auto source(Source& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
        const auto* const name = value.get_if<std::string>();
        const auto named = [&] {
            held = {.name = *name};
            return name->empty() || is_name(*name) ? accepted() : unfit(value, place, ", no name of a field");
        };
        const auto placed = [&] {
            const bool fresh = member(value, "stage").has_value();
            auto own = fresh || held.own.empty() ? Step{} : held.own.front();
            auto inner = decoder;
            inner.fields_only = true;
            return inner.step(own, value, place).transform([&] { held = {.own = {std::move(own)}}; });
        };
        const auto listed_field = [&] {
            auto inner = decoder;
            inner.fields_only = true;
            Step own{};
            return inner.step(own, json_object(glz::generic::object_t{}, "stage", text_in(value, "stage")), place).and_then([&] { return look(own.record, value, {}, place); }).transform([&] {
                held = {.own = {std::move(own)}};
            });
        };
        return name != nullptr                                                      ? named()
               : listed                                                             ? listed_field()
               : value.is_object() && (member(value, "stage") || !held.own.empty()) ? placed()
               : value.is_object() && !held.name.empty() ? refused(material_refusal_unfit, place, std::format("follows {}, which is changed at fields.{}", json_string(held.name), held.name))
                                                         : unfit(value, place, ". A field is its name or an object with a stage");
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
        const auto lane = [&](std::optional<std::size_t> index, const glz::generic& item, const std::string& at) -> std::expected<void, Refusal> {
            const auto place_in = static_cast<std::uint32_t>(index.value_or(0U));
            const auto inside = [&] {
                split(held);
                return item.is_object()                                 ? follow(held, parameter, item.get_object(), at, place_in, 1U)
                       : item.is_string() && parameter.case_count == 0U ? follow(held, parameter, driven(item), at, place_in, 1U)
                       : item.is_null() && standing                     ? fixed(place_in, glz::generic(standing->lanes[place_in]), at)
                                                                        : fixed(place_in, item, at);
            };
            return index && *index < parameter.lanes ? inside() : refused(material_refusal_absent, at, std::format("is no lane of {}", parameter.lanes));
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
               : object != nullptr                                                 ? follow(held, parameter, *object, place, 0U, parameter.lanes)
               : text != nullptr && parameter.case_count == 0U                     ? follow(held, parameter, driven(value), place, 0U, parameter.lanes)
               : complete && parameter.lanes > 1U ? each(std::views::indices(row->size()), [&](std::size_t index) { return lane(index, (*row)[index], indexed(place, index)); })
               : row != nullptr                   ? unfit(value, place, std::format(" and needs {} numbers", parameter.lanes))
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

    // --- [SLOTS]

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
        return object != nullptr ? read_object(*object, place, "a response", response_members(held, parameter, lanes)) : write_knots(held, parameter, lanes, value, place);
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
        auto parts = response_members(held.response, parameter, lanes);
        parts.append_range(std::vector<Object_member>{{.name = "field", .read = drive}, {.name = "lane", .read = choosing(held.lane)}, {.name = "extent", .read = extent}});
        return object != nullptr ? read_object(*object, place, "a guide", parts) : value.is_string() ? drive(value, place) : constant();
    }

    auto slot(std::variant<Picture, Guide, Response, Source>& held, const material_parameter& parameter, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
        return held.visit(Overloaded{
            [&](Picture& own) { return picture(own, value, place); },
            [&](Guide& own) { return guide(own, parameter, value, place); },
            [&](Response& own) { return answer(own, parameter, value, place); },
            [&](Source& own) { return source(own, value, place); }
        });
    }

    // --- [LISTS]

    auto entries(Value& owner, const material_parameter& parameter, const Definition& part, const glz::generic& stated, const std::string& place, std::optional<const Value&> standing) const
        -> std::expected<void, Refusal> {
        const auto drawing = spelled(part, stated, place);
        const glz::generic& value = drawing && *drawing ? **drawing : stated;
        auto& held = owner.records;
        const auto most = parameter.count > 0U ? std::size_t{parameter.count} : std::size_t{field_rows_limit};
        const auto* const row = value.get_if<glz::generic::array_t>();
        const auto* const object = value.get_if<glz::generic::object_t>();
        const auto stands = [&](const Record& entry, std::size_t index) {
            return standing.and_then([&](const Value& usual [[clang::lifetimebound]]) { return entry_of(usual.records, entry, index); });
        };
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
            return record(entry, item, at, index < held.size() ? stands(entry, index) : std::nullopt);
        };
        const auto change = [&] {
            const auto before = listed_names(held, &Record::name);
            return change_list(held, *object, place, decoder.inserted, most, &Record::name, blank(part), read).transform([&] {
                owner.stated = owner.stated || before != listed_names(held, &Record::name);
            });
        };
        const auto borrowed_title = [](const material_parameter& title) static { return is_title(title) && (title.flags & material_parameter_flags_own) == 0U; };
        const bool named = decoder.catalog.get().lists.contains(parameter.name) || std::ranges::any_of(part.parameters, borrowed_title);
        const auto name = [&] {
            const auto unnamed = [&](const Record& entry) { return entry.name.empty() && !std::ranges::contains(held, entry.base, &Record::name); };
            std::ranges::for_each(held | std::views::take(named ? held.size() : 0UZ) | std::views::filter(unnamed), [](Record& entry) static { entry.name = entry.base; });
        };
        const auto outcome =
            drawing && !*drawing ? std::expected<void, Refusal>{std::unexpected{drawing->error()}}
            : value.is_null()    ? restored(held, standing.transform(&Value::records), place)
            : row != nullptr && row->size() > most
                ? refused(material_refusal_outside, place, std::format("has {} entries and {} fit", row->size(), most), {0.0, static_cast<double>(most)}, static_cast<double>(row->size()))
            : row != nullptr    ? replaced()
            : object != nullptr ? change()
                                : unfit(value, place, std::format(", no list of {}", part.name));
        return outcome.and_then([&] { return distinct(held, place); }).transform(name);
    }

    // --- [RECORDS]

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

    auto record(Record& into, const glz::generic& stated, const std::string& place, std::optional<const Record&> standing) const -> std::expected<void, Refusal> {
        const auto read = [&](const Definition& definition) {
            auto held = text_in(stated, "stage") == definition.name ? blank(definition) : std::exchange(into, {});
            const bool untouched = is_blank(held);
            const glz::generic::object_t none{};
            const auto* const object = stated.is_string() ? &none : stated.get_if<glz::generic::object_t>();
            const auto preset = stated.is_string() ? std::optional{stated} : member(stated, "base").transform([](const glz::generic& base) static { return base; });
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
                const auto today = standing_on(decoder.catalog, held, standing);
                const auto stands = borrowed(today ? &*today : nullptr);
                const bool entry = definition.role == material_role_part;
                const auto key = [&](const auto& row) -> std::expected<void, Refusal> {
                    const auto at = joined(place, row.first);
                    const auto index = definition.index(row.first);
                    const auto kind = [&] {
                        return text_in(stated, "stage") == definition.name ? accepted()
                                                                           : refused(material_refusal_unfit, place, std::format("holds a {}, and {} was written", definition.name, shown(row.second)));
                    };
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
                    const bool fresh = untouched && held.base.empty() && !object->empty();
                    return fresh ? accepted().transform([&] { settle(held); }) : accepted();
                };
                const auto state = [&] {
                    const auto place_of = [](const glz::generic& item) static {
                        const auto* const text = item.get_if<std::string>();
                        return text != nullptr ? *text : std::string{};
                    };
                    std::ranges::for_each(as<glz::generic::array_t>(member(stated, "stated")), [&](const glz::generic::array_t& rows) { state_only(held, listed_names(rows, place_of)); });
                };
                return each(*object, key).and_then(finish).transform(state);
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

    // --- [LOOKS]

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
            const auto records = [&] {
                const bool lists = parameter.kind == material_parameter_kind_rows;
                const auto rows = rows_at("rows", at);
                held.records.resize(lists ? rows.size() : std::size_t{std::max(1U, parameter.count)}, blank(*part));
                return each(numbered(held.records), [&](const auto& line) {
                    const auto& [number, inner] = line;
                    const auto inside = lists ? std::string{} : entry(at, number);
                    inner.name = lists ? std::string{text_in(rows[number], "name")} : told("names", inside);
                    return look(inner, lists ? rows[number] : row, inside, entry(spot, number));
                }).and_then([&] { return distinct(held.records, spot); });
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

struct Laid_response {
    field_response response;
    std::size_t list;
};

struct Writer {
    std::reference_wrapper<const Numbering> numbering;
    std::string root{};
    bool limited{true};
    Record_bytes made{};
    std::vector<Entry> words{};

    auto listed(std::vector<std::byte> bytes) -> std::size_t {
        made.lists.push_back(std::move(bytes));
        return made.lists.size();
    }

    auto tell(const std::string& place, const std::string& word) -> void { words.push_back({.place = place.substr(root.empty() ? 0U : root.size() + 1U), .name = word}); }

    auto laid(const Response& response, const material_parameter& parameter, std::uint32_t lanes, const std::string& place) -> std::expected<Laid_response, Refusal> {
        const auto within = [&](std::size_t index) {
            return each(std::views::indices(limited ? lanes : 0U),
                [&](std::uint32_t lane) { return allowed(parameter, response.knots[index].value[lane], indexed(indexed(place, index), 1U), static_cast<std::uint32_t>(index + 1U)); });
        };
        const auto lay = [&] {
            const auto rows = response.knots | std::views::transform([](const Knot& knot) static {
                const auto lane = [&](std::size_t index) { return static_cast<float>(knot.value[index]); };
                return field_knot{.at = knot.at, .value = {lane(0U), lane(1U), lane(2U), lane(3U)}};
            }) | std::ranges::to<std::vector>();
            return Laid_response{
                .response = {.knots = {.first = nullptr, .count = static_cast<std::uint32_t>(rows.size()), .offset = 0U}, .blend = response.blend, .measure = response.measure},
                .list = rows.empty() ? 0UZ : listed(std::as_bytes(std::span{rows}) | std::ranges::to<std::vector>()),
            };
        };
        return each(std::views::indices(response.knots.size()), within).transform(lay);
    }

    auto answer(const Response& response, const material_parameter& parameter, const std::string& place, const Address& at) -> std::expected<void, Refusal> {
        return laid(response, parameter, std::max(1U, parameter.lanes), place).transform([&](const Laid_response& held) {
            put(made.at(at), held.response);
            made.links.insert(made.links.end(), held.list != 0U ? 1U : 0U, List_link{.block = at.list, .offset = at.offset, .target = held.list});
        });
    }

    auto control(const Control& held, const material_parameter& parameter, const std::string& place, const Address& at, const Row& row, std::span<const std::reference_wrapper<const Record>> scope)
        -> std::expected<void, Refusal> {
        const auto word = parameter_scalar_size(parameter.scalar);
        const auto write = [&](std::uint32_t lane, double value) {
            with_scalar(parameter.scalar, [&]<typename Number> { put(made.at({.list = at.list, .offset = at.offset + std::size_t{lane} * word}), static_cast<Number>(value)); });
        };
        const auto named = [&] -> std::expected<void, Refusal> {
            const auto entry = [&] -> std::expected<std::uint32_t, Refusal> {
                const auto counted = [&](const std::vector<Record>& rows) -> std::expected<std::uint32_t, Refusal> {
                    const auto found = std::ranges::find(rows, held.name, &Record::name);
                    return found != rows.end() ? std::expected<std::uint32_t, Refusal>{static_cast<std::uint32_t>(found - rows.begin() + 1)}
                                               : refused(material_refusal_unknown,
                                                     place,
                                                     std::format("is {}, no entry of {}. {}", json_string(held.name), parameter.part, offered(held.name, listed_names(rows, &Record::name))));
                };
                const auto around = entry_rows(parameter, scope);
                const auto apart = [&] {
                    tell(place, held.name);
                    return 0U;
                };
                return around ? counted(*around) : std::expected<std::uint32_t, Refusal>{apart()};
            };
            const auto spoken = [&] -> std::expected<std::uint32_t, Refusal> {
                const auto told = [&] {
                    tell(place, held.name);
                    return word_number(held.name);
                };
                return is_title(parameter) ? word_number(held.name) : told();
            };
            const auto number = [&] {
                const bool speaks = parameter.kind == material_parameter_kind_word;
                return parameter.kind == material_parameter_kind_surface ? numbering.get().surface(held.name, place) : speaks ? spoken() : entry();
            };
            return (limited ? number() : std::expected<std::uint32_t, Refusal>{number().value_or(0U)}).transform([&](std::uint32_t found) { write(0U, found); });
        };
        const auto lane = [&](std::uint32_t index) {
            return (limited ? allowed(parameter, held.lanes[index], parameter.lanes > 1U ? indexed(place, index) : place, row.list != 0U ? row.index + 1U : 0U) : accepted()).transform([&] {
                write(index, drawn(parameter, held.lanes[index], numbering.get().seed));
            });
        };
        const auto followed = [&](const Follower& follower) -> std::expected<void, Refusal> {
            const auto spot = parameter.lanes == follower.lanes ? place : indexed(place, follower.first);
            const auto field = joined(spot, "field");
            const auto offset = at.offset - row.start + std::size_t{follower.first} * word;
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
                return laid(follower.response, parameter, follower.lanes, joined(spot, "knots")).and_then([&](const Laid_response& answer) {
                    const auto cases = borrowed(parameter.cases, parameter.case_count);
                    const auto [least, most] = cases.empty() ? std::ranges::min_max_result<double>{.min = parameter.least, .max = parameter.most}
                                                             : std::ranges::minmax(cases | std::views::transform([](const material_case& choice) static { return static_cast<double>(choice.value); }));
                    const auto high = static_cast<float>(most);
                    field_control control{
                        .response = answer.response,
                        .field = number,
                        .lane = follower.lane,
                        .reach = reach,
                        .offset = static_cast<std::uint32_t>(offset),
                        .lanes = follower.lanes,
                        .scalar = parameter.scalar,
                        .rows = row.list,
                        .row = row.index,
                        .least = static_cast<float>(least),
                        .most = double{high} > most ? std::nextafter(high, 0.0F) : high,
                    };
                    const auto nested = [&] {
                        const void* const knots = answer.list == 0U ? nullptr : made.lists[answer.list - 1U].data();
                        control.response.knots.first = static_cast<const field_knot*>(knots);
                        return settled(numbering.get().fields(), control, made.lists[at.list - 1U]).transform_error([](scheduling::Failure error) static { return Refusal{std::move(error)}; });
                    };
                    const auto attach = [&] {
                        (follower.follows ? made.control_lists : made.held_lists).push_back(answer.list);
                        (follower.follows ? made.controls : made.held).push_back(control);
                        return accepted();
                    };
                    return at.list != 0U && row.list == 0U ? follower.follows ? nested() : accepted() : attach();
                });
            };
            return numbering.get().field(follower.source, field).and_then(fitting).and_then(keep);
        };
        return !held.name.empty() ? named()
                                  : each(std::views::indices(parameter.lanes), lane).and_then([&] { return each(limited ? std::span{held.followers} : std::span<const Follower>{}, followed); });
    }

    auto record(const Record& held, const std::string& place, const Address& at, const Row& row, std::vector<std::reference_wrapper<const Record>> scope) -> std::expected<void, Refusal> {
        const auto& definition = *held.definition;
        const bool absent = !scope.empty() && is_blank(held);
        scope.emplace_back(held);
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
                    const auto target = listed(std::vector<std::byte>(value.records.size() * part->size));
                    put(made.at({.list = own.list, .offset = own.offset + sizeof(void*)}), static_cast<std::uint32_t>(value.records.size()));
                    made.links.push_back({.block = own.list, .offset = own.offset, .target = target});
                    return target;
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
                    made.texts.push_back(slot.path);
                    put(made.at(own), field_picture_slot{.texture = slot.texture, .path = nullptr, .content = slot.content, .slot = 0U});
                    made.pictures.push_back({.place = spot, .page = slot.page, .layer = slot.layer, .at = own});
                    return accepted();
                };
                return !slot.path.empty() || slot.texture != nullptr || reads_picture(definition.name, made.at(at)) ? bind() : accepted();
            };
            const auto guide = [&](const Guide& slot) {
                const auto bare = [&](std::uint32_t number) -> std::expected<std::uint32_t, Refusal> {
                    const auto laid = numbering.get().fields();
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

// --- [LISTED_PRESETS]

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

auto stands_on_presets(const Record& record) -> bool {
    return std::ranges::any_of(records_in(record), [](const auto& held) static { return !held.record.get().base.empty(); });
}

auto laid_on(const Catalog& catalog, const Record& record, std::optional<const Record&> inherited, bool keeps) -> Record {
    const auto today = standing_on(catalog, record, inherited);
    auto made = record;
    std::ranges::for_each(numbered(made.values), [&](const auto& row) -> void {
        const auto& [index, value] = row;
        const auto& own = record.values[index];
        const auto theirs = today.transform([&](const Record& held [[clang::lifetimebound]]) -> const Value& { return held.values[index]; });
        const bool stays = !theirs || (keeps && own.stated);
        const auto entries = [&] {
            auto rows = !stays && is_list(record.definition->parameters[index]) ? theirs->records : own.records;
            std::ranges::for_each(numbered(rows), [&](const auto& entry) -> void {
                const auto& [number, inner] = entry;
                std::ranges::for_each(entry_of(own.records, inner, number), [&](const Record& mine) {
                    inner = laid_on(catalog, mine, theirs.and_then([&](const Value& held [[clang::lifetimebound]]) { return entry_of(held.records, mine, number); }), keeps);
                });
            });
            return Value{.records = std::move(rows), .stated = own.stated};
        };
        value = record.definition->parts[index] != nullptr ? entries() : stays ? own : *theirs;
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
    return whole != rows.end() ? std::string{text_of(whole->name)} : std::string{};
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
            glz::generic::object_t kept{};
            std::ranges::for_each(*object | std::views::filter([this](const auto& row) { return !std::ranges::contains(std::span{step_words}.first(fields_only ? 2U : 4U), row.first); }),
                [&](const auto& row) { kept[row.first] = row.second; });
            return kept.empty() ? accepted() : Record_decoder{.decoder = *this}.record(held.record, glz::generic(std::move(kept)), place, std::nullopt);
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
    const auto name = [](const Step& one) static { return one.record.name; };
    const auto read = [&](Step& into, const glz::generic& item, const std::string& at, std::size_t) { return step(into, item, at); };
    return value.is_null()     ? accepted().transform([&] { held.clear(); })
           : rows != nullptr   ? replaced()
           : object != nullptr ? change_list(held, *object, place, inserted, std::numeric_limits<std::size_t>::max(), name, Step{}, read)
                               : unfit(value, place, ", no list of stages");
}

auto Decoder::rows(std::vector<Step>& held, const std::string& record, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal> {
    const auto part = catalog.get().record(record);
    const auto usable = [](const Definition& one) static { return one.role == material_role_part; };
    const auto read = [&] {
        Value owner{.records = held | std::views::transform(&Step::record) | std::ranges::to<std::vector>()};
        return Record_decoder{.decoder = *this}.entries(owner, {.name = record.c_str(), .kind = material_parameter_kind_rows}, *part, value, place, std::nullopt).transform([&] {
            held = owner.records | std::views::transform([](const Record& row) static { return Step{.record = row}; }) | std::ranges::to<std::vector>();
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
        const Importer before{.surface = surface, .catalog = catalog, .fields = fields.first(number - 1U)};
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
    const auto entry_at = [&](const std::string& path) { return borrowed(std::ranges::find_if(entries, [&](const material_entry& held) { return path == held.place; }), entries.end()); };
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
            const auto own = bytes.subspan(parameter.offset);
            const auto spot = [&](std::size_t number) { return is_list(parameter) ? indexed(at, number) : at; };
            const auto records = [&] {
                const bool rows = parameter.kind == material_parameter_kind_rows;
                const auto count = rows ? std::size_t{got<std::uint32_t>(own.subspan(sizeof(void*)))} : std::max(std::size_t{parameter.count}, 1UZ);
                const auto held = rows ? borrowed(static_cast<const std::byte*>(got<const void*>(own)), count * part->size) : own;
                const auto one = [&](std::size_t number) { return self(*part, held.subspan(number * part->size, part->size), spot(number)); };
                return data::outcomes::traverse(std::views::indices(count), one).transform([&](std::vector<Record> all) { value.records = std::move(all); });
            };
            const auto named = [&](const Control& one, const std::string& there) {
                const auto number = static_cast<std::uint32_t>(one.lanes[0]);
                const auto told = entry_at(there).transform([&](const material_entry& held) { return std::string{text_of(held.name)}; }).value_or(std::string{});
                const bool same = parameter.kind == material_parameter_kind_entry ? number == 0U : !told.empty() && number == word_number(told);
                const auto shown_name = [&] { return number > 0U && surface ? surface(number) : std::string{}; };
                return parameter.kind == material_parameter_kind_surface ? shown_name() : same ? told : std::string{};
            };
            const auto controls = [&] {
                const auto word = parameter_scalar_size(parameter.scalar);
                std::ranges::for_each(numbered(value.controls), [&](const auto& row) -> void {
                    const auto& [number, one] = row;
                    std::ranges::for_each(std::views::indices(std::size_t{parameter.lanes}), [&](std::size_t lane) {
                        const auto there = own.subspan((number * parameter.lanes + lane) * word);
                        one.lanes[lane] = drawn(parameter, with_scalar(parameter.scalar, [&]<typename Number> { return static_cast<double>(got<Number>(there)); }), seed);
                    });
                    one.name = std::ranges::contains(name_kinds, parameter.kind) ? named(one, spot(number)) : std::string{};
                    one.lanes[0] = one.name.empty() ? one.lanes[0] : 0.0;
                });
                return accepted();
            };
            const auto slot = Overloaded{
                [&](Picture& held) {
                    const auto stated = got<field_picture_slot>(own);
                    held = {.path = std::string{text_of(stated.path)}, .content = stated.content, .texture = stated.texture};
                    return accepted();
                },
                [&](Guide& held) {
                    const auto stated = got<material_guide>(own);
                    return source(stated.field, joined(joined(place, at), "field")).transform([&](Source from) {
                        held = {.source = std::move(from), .response = response(stated.response), .lane = stated.lane, .extent = {double{stated.extent.x}, double{stated.extent.y}}};
                    });
                },
                [&](Response& held) {
                    held = response(got<field_response>(own));
                    return accepted();
                },
                [&](Source& held) { return source(got<std::uint32_t>(own), joined(place, at)).transform([&](Source from) { held = std::move(from); }); }
            };
            return value.slot ? value.slot->visit(slot) : part != nullptr ? records() : controls();
        };
        return each(numbered(made.values), read).transform([&] { return std::move(made); });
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
    const auto state = [&](Record& held) {
        node.stated != nullptr    ? state_only(held, listed_names(borrowed(node.stated, node.stated_count), [](const char* name [[clang::lifetimebound]]) static { return text_of(name); }))
        : stands_on_presets(held) ? state_differences(held, laid_on(catalog, held, std::nullopt, false))
                                  : state_only(held, {});
    };
    const auto finish = [&](Record held) {
        const auto attached = [&](std::span<const field_control> given, bool follows) {
            return each(std::views::indices(given.size()), [&, follows](std::size_t index) { return attach(held, given[index], index, follows); });
        };
        return attached(controls, true).and_then([&] { return attached(rested, false); }).transform([&] {
            trim(held);
            name_entries(held, {});
            state(held);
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

auto preset_graph(const Catalog& catalog, const Definition& definition, const glz::generic& row) -> std::expected<Listed_preset, scheduling::Failure> {
    Preset_fields fields{.catalog = catalog};
    const auto place = std::format("{}.{}", definition.name, text_in(row, "name"));
    auto held = blank(definition);
    return Record_decoder{.decoder = {.catalog = catalog}, .listed = true}.look(held, row, {}, place).and_then([&] {
        state_only(held, {});
        trim(held);
        name_entries(held, {});
        return node_of(catalog, held, place, fields.numbering()).transform([&](Node made) { return Listed_preset{.record = std::move(made), .fields = std::move(fields.nodes)}; });
    });
}

auto preset_record(const Catalog& catalog, const Definition& definition [[clang::lifetimebound]], std::string_view name) -> std::optional<const Record&> {
    return definition.preset(name).and_then([&](const material_preset& preset) {
        const auto& look = definition.looks[static_cast<std::size_t>(&preset - definition.presets.data())];
        std::call_once(look.decoded, [&] {
            const Importer reader{.catalog = catalog, .fields = borrowed(preset.fields, preset.field_count)};
            look.basis = reader.step(*preset.node, look.name)
                             .transform([&](Step step) {
                                 step.record.name.clear();
                                 step.record.base = look.name;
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
    auto before = stated_in(record);
    std::ranges::sort(before);
    state_differences(record, usual);
    std::ranges::for_each(values_in(record), [&](const auto& held) { held.value.get().stated = held.value.get().stated || std::ranges::binary_search(before, held.seat.place); });
}

// --- [CONVERSIONS]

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

auto node_of(const Catalog& catalog, const Record& record, const std::string& place, const Numbering& numbering) -> std::expected<Node, Refusal> {
    const auto written = [&](const Record& held, bool limited) {
        Writer writer{.numbering = numbering, .root = place, .limited = limited};
        const auto write = [&](const Definition& definition) {
            writer.made.record.resize(definition.size);
            return writer.record(held, place, {}, {}, {}).transform([&] {
                writer.made.linked();
                return std::move(writer);
            });
        };
        return held.definition != nullptr ? write(*held.definition) : refused(material_refusal_absent, place, "has no stage definition");
    };
    auto entries = records_in(record) | std::views::filter([](const auto& held) static {
        const Record& own = held.record;
        return !own.name.empty() || !own.base.empty() || !own.source.empty();
    }) | std::views::transform([](const auto& held) static {
        const Record& own = held.record;
        return Entry{.place = held.seat.place, .name = own.name, .base = own.base, .source = own.source};
    }) | std::ranges::to<std::vector>();
    return written(record, true).and_then([&](Writer laid) {
        entries.append_range(laid.words);
        const auto usual = [&] { return written(laid_on(catalog, record, std::nullopt, false), false).transform([](Writer held) static { return std::optional{std::move(held.made)}; }); };
        auto standard = stands_on_presets(record) ? usual() : std::expected<std::optional<Record_bytes>, Refusal>{std::nullopt};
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

auto json_of(const field_control& control, const Source& source) -> glz::generic {
    return follower_json({}, {.source = source, .response = response(control.response), .lane = control.lane, .reach = control.reach, .lanes = control.lanes});
}

auto text_of(const glz::generic& value) -> std::string { return printed(value, 0U); }

// --- [WALKING]

auto pairs_in(Record& record, std::optional<const Record&> other, const std::string& place) -> std::vector<Paired_value> {
    std::vector<Paired_value> made{};
    std::ranges::for_each(numbered(record.values), [&](const auto& row) -> void {
        const auto& [index, value] = row;
        const auto& parameter = record.definition->parameters[index];
        const auto theirs = other.transform([&](const Record& held [[clang::lifetimebound]]) -> const Value& { return held.values[index]; });
        const auto at = joined(place, parameter.name);
        made.push_back({.place = at, .parameter = parameter, .mine = value, .theirs = theirs});
        std::ranges::for_each(numbered(value.records), [&](const auto& entry) -> void {
            const auto& [number, inner] = entry;
            const auto partner = theirs.and_then([&](const Value& held [[clang::lifetimebound]]) { return entry_of(held.records, inner, number); });
            made.append_range(pairs_in(inner, partner, is_list(parameter) ? indexed(at, number) : at));
        });
    });
    return made;
}

// --- [COMPARISON]

auto alike(const material_parameter& parameter, const Value& one, const Value& other) -> bool {
    return one.records.empty() && other.records.empty() ? text_of(value_json(parameter, one)) == text_of(value_json(parameter, other))
                                                        : listed_names(one.records, &Record::name) == listed_names(other.records, &Record::name);
}

}
