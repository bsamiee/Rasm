#pragma once

#include <glaze/json/generic_fwd.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <iterator>
#include <limits>
#include <map>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "catalog.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"
#include "design.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/vector/scrolls.h"
#include "library.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [REFUSALS]

struct Refusal : scheduling::Failure {
    static constexpr auto key = "MaterialRefusal";

    explicit(false) Refusal(scheduling::Failure held) noexcept
        : Failure{std::move(held)} {}

    Refusal(scheduling::Failure held, material_refusal reason)
        : Refusal{std::move(held)} {
        details.push_back({.key = key, .value = static_cast<double>(reason)});
    }
};

// --- [VALUES]

struct Step;

struct Value;

struct Scroll_drawing {
    vector_scroll scroll{};
    std::string region{};
    std::string leaf{};
    float unit{1.0F};
};

struct Record {
    const Definition* _Nullable definition{};
    std::string name{};
    std::string base{};
    std::string source{};
    std::vector<Value> values;
};

struct Source {
    std::string name{};
    std::vector<Step> own;
};

struct Knot {
    float at{};
    std::array<double, 4U> value{};
};

struct Response {
    std::vector<Knot> knots{};
    field_blend blend{};
    field_measure measure{};
};

struct Follower {
    Source source;
    Response response{};
    field_lane lane{};
    field_reach reach{};
    std::uint32_t first{};
    std::uint32_t lanes{};
    bool follows{true};
};

struct Control {
    std::array<double, 4U> lanes{};
    std::string name{};
    std::vector<Follower> followers{};
};

struct Guide {
    Source source;
    Response response{};
    field_lane lane{};
    std::array<double, 2U> extent{};
};

struct Picture {
    std::string path{};
    std::string layer{};
    std::uint32_t page{};
    field_picture_content content{};
    void* _Nullable texture{};
};

struct Value {
    std::vector<Control> controls{};
    std::vector<Record> records{};
    std::optional<std::variant<Picture, Guide, Response, Source>> slot;
    bool stated{};
};

// --- [WALKS]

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

    Placed_value(Seat position, const material_parameter& definition, auto& item)
        : seat{std::move(position)}, parameter{definition}, value{item} {}
};

struct Paired_value {
    std::string place;
    std::reference_wrapper<const material_parameter> parameter;
    std::reference_wrapper<Value> mine;
    std::optional<const Value&> theirs;
};

// --- [STEPS]

struct Input {
    std::string surface{};
    std::vector<Step> steps;
};

struct Repeat {
    std::uint32_t times{1U};
    std::string field{};
};

struct Step {
    Record record{};
    std::string chain{};
    std::map<std::string, Source> handed{};
    Repeat repeat{};
    std::optional<Input> on{};
    std::optional<Input> with{};
};

template <typename Held>
struct Placed_source {
    std::string place;
    std::reference_wrapper<std::conditional_t<std::is_const_v<Held>, const Source, Source>> source;
};

template <typename Held>
struct Placed_step {
    std::string place;
    std::reference_wrapper<Held> step;
};

struct Listed_preset {
    Node record;
    std::vector<Node> fields;
};

// --- [CODECS]

struct Numbering {
    std::function<std::expected<std::uint32_t, Refusal>(const Source&, const std::string&)> field;
    std::function<std::expected<std::uint32_t, Refusal>(const std::string&, const std::string&)> surface;
    std::function<std::span<const Node>()> fields;
    std::uint32_t seed{};
};

struct Object_member {
    std::string_view name;
    std::function<std::expected<void, Refusal>(const glz::generic&, const std::string&)> read;
};

struct Decoder {
    std::reference_wrapper<const Catalog> catalog;
    std::string inserted{};
    bool fields_only{};

    auto step(Step& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal>;

    auto steps(std::vector<Step>& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal>;

    auto rows(std::vector<Step>& held, const std::string& record, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal>;
};

struct Importer {
    std::function<std::string(std::uint32_t)> surface{};
    std::reference_wrapper<const Catalog> catalog;
    std::span<const material_node> fields{};
    std::span<const std::string> added{};
    std::uint32_t seed{};

    auto step(const material_node& node, const std::string& place) const -> std::expected<Step, Refusal>;

    auto source(std::uint32_t number, const std::string& at) const -> std::expected<Source, Refusal>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

auto index_of(std::string_view token) -> std::optional<std::size_t>;

// --- [REFUSING]

auto refused(material_refusal kind, const std::string& place, std::string_view reason, std::array<double, 2U> limits = {}, double value = 0.0, std::uint32_t row = 0U) -> std::unexpected<Refusal>;

auto unfit(const glz::generic& value, const std::string& place, std::string_view reason) -> std::unexpected<Refusal>;

auto offered(std::string_view wanted, std::vector<std::string> names) -> std::string;

inline auto accepted() -> std::expected<void, Refusal> { return {}; }

// --- [OBJECTS]

auto shown(const glz::generic& value) -> std::string;

auto is_name(std::string_view text) -> bool;

auto word_number(std::string_view word) -> std::uint32_t;

auto write_count(std::uint32_t& held, const glz::generic& value, const std::string& place, std::uint32_t least, std::uint32_t most) -> std::expected<void, Refusal>;

auto write_text(std::string& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal>;

auto parsed(std::string_view text) -> std::expected<glz::generic, Refusal>;

auto read_object(const glz::generic::object_t& stated, const std::string& place, std::string_view whole, const std::vector<Object_member>& known) -> std::expected<void, Refusal>;

auto keys_of(const auto& rows) -> std::vector<std::string> { return rows | std::views::keys | std::ranges::to<std::vector<std::string>>(); }

template <typename Row>
auto change_named(std::map<std::string, Row>& held, const glz::generic& value, const std::string& place, auto read) -> std::expected<void, Refusal> {
    const auto* const rows = value.get_if<glz::generic::object_t>();
    const auto change = [&](const auto& row) -> std::expected<void, Refusal> {
        const auto at = joined(place, row.first);
        const auto known = held.find(row.first);
        const auto write = [&] {
            auto next = known != held.end() ? known->second : Row{};
            return read(next, row.second, at).transform([&] { held.insert_or_assign(row.first, std::move(next)); });
        };
        return !is_name(row.first)     ? refused(material_refusal_unfit, at, "is no name. A name has no dot or bracket and is not empty")
               : !row.second.is_null() ? write()
               : known == held.end()   ? refused(material_refusal_absent, at, std::format("does not stand there. {}", offered(row.first, keys_of(held))))
                                       : accepted().transform([&] { held.erase(known); });
    };
    return rows != nullptr ? data::outcomes::each(*rows, change) : unfit(value, place, ", no object of names");
}

// --- [NODES]

auto name_in(const material_node& node) -> std::string;

// --- [PRESETS]

auto preset_graph(const Catalog& catalog, const Definition& definition, const glz::generic& row) -> std::expected<Listed_preset, scheduling::Failure>;

auto preset_record(const Catalog& catalog, const Definition& definition [[clang::lifetimebound]], std::string_view name) -> std::optional<const Record&>;

auto updated(const Catalog& catalog, const Record& record) -> Record;

auto state_changes(Record& record, const Record& usual) -> void;

// --- [CONVERSIONS]

auto blank(const Definition& definition) -> Record;

auto node_of(const Catalog& catalog, const Record& record, const std::string& place, const Numbering& numbering) -> std::expected<Node, Refusal>;

auto json_of(const Step& step) -> glz::generic;

auto json_of(const field_control& control, const Source& source) -> glz::generic;

auto text_of(const glz::generic& value) -> std::string;

// --- [WALKING]

constexpr auto nested_list = std::numeric_limits<std::uint32_t>::max();

inline auto is_list(const material_parameter& parameter) -> bool { return parameter.count > 0U || parameter.kind == material_parameter_kind_rows; }

auto numbered(auto& rows [[clang::lifetimebound]]) { return std::views::zip(std::views::indices(rows.size()), rows); }

template <typename Held>
auto records_in(Held& record, const Seat& seat = {}) -> std::vector<Placed_record<Held>> {
    std::vector<Placed_record<Held>> made{{.seat = seat, .record = record}};
    std::ranges::for_each(numbered(record.values), [&](const auto& row) -> void {
        const auto& [position, value] = row;
        const auto& parameter = record.definition->parameters[position];
        const auto* const part = record.definition->parts[position];
        const auto at = joined(seat.place, parameter.name);
        const auto own = seat.offset + parameter.offset;
        const auto list = seat.list == 0U ? static_cast<std::uint32_t>(own) + 1U : nested_list;
        std::ranges::for_each(numbered(value.records), [&](const auto& entry) -> void {
            const auto& [index, inner] = entry;
            const auto place = is_list(parameter) ? indexed(at, index) : at;
            made.append_range(records_in(inner,
                parameter.kind == material_parameter_kind_rows ? Seat{.place = place, .list = list, .row = static_cast<std::uint32_t>(index)}
                                                               : Seat{.place = place, .list = seat.list, .row = seat.row, .offset = own + index * part->size}));
        });
    });
    return made;
}

template <typename Held>
auto values_in(Held& record) -> std::vector<Placed_value<Held>> {
    std::vector<Placed_value<Held>> made{};
    std::ranges::for_each(records_in(record), [&](const Placed_record<Held>& held) {
        std::ranges::for_each(numbered(held.record.get().values), [&](const auto& row) -> void {
            const auto& [index, value] = row;
            const auto& parameter = held.record.get().definition->parameters[index];
            const Placed_value<Held> own{
                {.place = joined(held.seat.place, parameter.name), .list = held.seat.list, .row = held.seat.row, .offset = held.seat.offset + parameter.offset},
                parameter,
                value,
            };
            made.insert(made.end(), is_list(parameter) || value.records.empty() ? 1U : 0U, own);
        });
    });
    return made;
}

auto pairs_in(Record& record, std::optional<const Record&> other, const std::string& place) -> std::vector<Paired_value>;

template <typename Held>
auto sources_in(Held& step, const std::string& place) -> std::vector<Placed_source<Held>> {
    std::vector<Placed_source<Held>> made{};
    std::ranges::for_each(values_in(step.record), [&](const auto& held) {
        const material_parameter& parameter = held.parameter;
        const auto at = joined(place, held.seat.place);
        const auto slot = data::outcomes::Overloaded{
            [&](data::outcomes::One_of<Guide> auto& guide) { made.push_back({.place = joined(at, "field"), .source = guide.source}); },
            [&](data::outcomes::One_of<Source> auto& source) { made.push_back({.place = at, .source = source}); },
            [](data::outcomes::One_of<Picture, Response> auto&) static {}
        };
        std::ranges::for_each(numbered(held.value.get().controls), [&](const auto& row) -> void {
            const auto& [index, control] = row;
            const auto whole = is_list(parameter) ? indexed(at, index) : at;
            std::ranges::for_each(control.followers,
                [&](auto& follower) { made.push_back({.place = joined(follower.lanes == parameter.lanes ? whole : indexed(whole, follower.first), "field"), .source = follower.source}); });
        });
        std::ranges::for_each(held.value.get().slot, [&](auto& own) { own.visit(slot); });
    });
    std::ranges::for_each(step.handed, [&](auto& row) { made.push_back({.place = joined(joined(place, "fields"), row.first), .source = row.second}); });
    return made;
}

template <typename Held>
auto append_steps(std::back_insert_iterator<std::vector<Placed_step<Held>>> made, std::type_identity_t<Held>& step, const std::string& place) -> void {
    *made = Placed_step<Held>{.place = place, .step = step};
    const auto branch = [&](auto& input, std::string_view word) {
        std::ranges::for_each(input, [&](auto& held) {
            std::ranges::for_each(numbered(held.steps), [&](const auto& row) -> void {
                const auto& [index, inner] = row;
                append_steps(made, inner, indexed(joined(place, word), index));
            });
        });
    };
    std::ranges::for_each(sources_in(step, place), [&](const auto& held) { std::ranges::for_each(held.source.get().own, [&](auto& own) { append_steps(made, own, held.place); }); });
    branch(step.on, "on");
    branch(step.with, "with");
}

// --- [COMPARISON]

auto alike(const material_parameter& parameter, const Value& one, const Value& other) -> bool;

// --- [BOUNDARY]

auto answered(std::optional<void* _Nullable&> error, std::expected<void, scheduling::Failure> outcome) noexcept -> scheduling_status;

}

#pragma clang assume_nonnull end
