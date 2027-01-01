#pragma once

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <limits>
#include <map>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include <glaze/json/generic_fwd.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/vector/scrolls.h"

#include "catalog.hxx"
#include "design.h"
#include "library.h"
#include "slots.h"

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

struct Placed_value {
    Seat seat;
    std::reference_wrapper<const material_parameter> parameter;
    std::reference_wrapper<Value> value;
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

// --- [CODECS]

struct Numbering {
    std::function<std::expected<std::uint32_t, Refusal>(const Source&, const std::string&)> field;
    std::function<std::expected<std::uint32_t, Refusal>(const std::string&, const std::string&)> surface = [](const std::string&, const std::string&) static {
        return std::expected<std::uint32_t, Refusal>{0U};
    };
    std::reference_wrapper<const std::vector<Node>> fields;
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
    std::reference_wrapper<const Catalog> catalog;
    std::span<const material_node> surfaces{};
    std::span<const material_node> fields{};
    std::span<const Node> originals MEANING("Nodes the fields were described from, where the library holds them"){};
    std::span<const std::string> added{};
    std::uint32_t seed{};

    auto step(const material_node& node, const std::string& place, std::optional<const Node&> original = {}) const -> std::expected<Step, Refusal>;

    auto source(std::uint32_t number, const std::string& at) const -> std::expected<Source, Refusal>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALUES]

inline auto control_size(const material_parameter& parameter) -> std::size_t { return std::size_t{parameter.lanes} * parameter_scalar_size(parameter.scalar); }

constexpr auto with_slot(material_parameter_kind kind, auto slot, auto member) {
    switch (kind) {
    case material_parameter_kind_number:
    case material_parameter_kind_color:
    case material_parameter_kind_choice:
    case material_parameter_kind_entry:
    case material_parameter_kind_surface:
    case material_parameter_kind_word:
    case material_parameter_kind_part:
    case material_parameter_kind_rows:
        return member();
    case material_parameter_kind_picture:
        return slot.template operator()<Picture, field_picture_slot>();
    case material_parameter_kind_guide:
        return slot.template operator()<Guide, material_guide>();
    case material_parameter_kind_response:
        return slot.template operator()<Response, field_response>();
    case material_parameter_kind_field:
        return slot.template operator()<Source, std::uint32_t>();
    }
    __builtin_verbose_trap("material_parameter_kind", "the kind is no enumerator");
}

// --- [PLACES]

auto index_of(std::string_view token) -> std::optional<std::size_t>;

// --- [REFUSING]

auto refused(material_refusal kind, const std::string& place, std::string_view reason, std::array<double, 2U> limits = {}, double value = 0.0, std::uint32_t row = 0U) -> std::unexpected<Refusal>;

auto unfit(const glz::generic& value, const std::string& place, std::string_view reason) -> std::unexpected<Refusal>;

auto excess_rows(const std::string& place, std::size_t count, std::size_t most = field_rows_limit) -> std::unexpected<Refusal>;

auto offered(std::string_view wanted, std::vector<std::string> names) -> std::string;

inline auto accepted() -> std::expected<void, Refusal> { return {}; }

// --- [OBJECTS]

auto shown(const glz::generic& value) -> std::string;

auto is_name(std::string_view text) -> bool;

auto word_number(std::string_view word) -> std::uint32_t;

auto write_count(std::uint32_t& held, const glz::generic& value, const std::string& place, std::uint32_t least, std::uint32_t most) -> std::expected<void, Refusal>;

auto write_text(std::string& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal>;

auto parsed(std::string_view text) -> std::expected<glz::generic, Refusal>;

auto read_object(const glz::generic::object_t& stated, const std::string& place, std::string_view whole, std::initializer_list<Object_member> members, std::initializer_list<Object_member> extra = {})
    -> std::expected<void, Refusal>;

auto keys_of(const auto& rows) -> std::vector<std::string> { return rows | std::views::keys | std::ranges::to<std::vector<std::string>>(); }

// --- [NODES]

auto name_in(std::span<const material_node> nodes, std::uint32_t number) -> std::string;

// --- [PRESETS]

auto preset_graph(const Catalog& catalog, Definition& definition, const glz::generic& row) -> std::expected<void, scheduling::Failure>;

auto preset_record(const Catalog& catalog, const Definition& definition [[clang::lifetimebound]], std::string_view name) -> std::optional<const Record&>;

auto updated(const Catalog& catalog, const Record& record) -> Record;

auto state_changes(Record& record, const Record& usual) -> void;

// --- [CONVERSIONS]

auto node_of(const Catalog& catalog, const Record& record, const std::string& place, const Numbering& numbering) -> std::expected<Node, Refusal>;

auto step_json(const Step& step) -> glz::generic;

auto control_json(const field_control& control, const Source& source, const std::string& place) -> std::expected<glz::generic, Refusal>;

auto text_of(const glz::generic& value) -> std::string;

// --- [WALKING]

constexpr auto nested_list = std::numeric_limits<std::uint32_t>::max();

inline auto is_list(const material_parameter& parameter) -> bool { return parameter.count > 0U || parameter.kind == material_parameter_kind_rows; }

auto numbered(auto& rows [[clang::lifetimebound]]) { return std::views::zip(std::views::indices(rows.size()), rows); }

auto each_value(auto& record, const auto& visit, const auto& wanted, const auto&... enter) -> void {
    const auto walk = [&](this const auto& self, auto& held, const Seat& seat) -> void {
        (enter(held, seat), ...);
        const auto rows = numbered(held.values);
        const auto listed = [&](const auto& row) {
            const auto& [index, value] = row;
            const auto& parameter = held.definition->parameters[index];
            return (value.records.empty() || is_list(parameter)) && wanted(parameter, value);
        };
        std::ranges::for_each(rows | std::views::filter(listed), [&](const auto& row) -> void {
            const auto& [index, value] = row;
            const auto& parameter = held.definition->parameters[index];
            visit(Seat{.place = joined(seat.place, parameter.name), .list = seat.list, .row = seat.row, .offset = seat.offset + parameter.offset}, parameter, value);
        });
        const auto nested = [](const auto& row) static { return !std::get<1>(row).records.empty(); };
        std::ranges::for_each(rows | std::views::filter(nested), [&](const auto& row) -> void {
            const auto& [position, value] = row;
            const auto& parameter = held.definition->parameters[position];
            const auto at = joined(seat.place, parameter.name);
            const auto own = seat.offset + parameter.offset;
            const auto list = seat.list == 0U ? static_cast<std::uint32_t>(own) + 1U : nested_list;
            std::ranges::for_each(numbered(value.records), [&](const auto& entry) -> void {
                const auto& [index, inner] = entry;
                const auto place = is_list(parameter) ? indexed(at, index) : at;
                self(inner,
                    parameter.kind == material_parameter_kind_rows ? Seat{.place = place, .list = list, .row = static_cast<std::uint32_t>(index)}
                                                                   : Seat{.place = place, .list = seat.list, .row = seat.row, .offset = own + index * inner.definition->size});
            });
        });
    };
    walk(record, {});
}

auto values_in(Record& record [[clang::lifetimebound]], const auto& wanted) -> std::vector<Placed_value> {
    std::vector<Placed_value> made;
    each_value(record, [&](Seat seat, const material_parameter& parameter, Value& value) { made.push_back({.seat = std::move(seat), .parameter = parameter, .value = value}); }, wanted);
    return made;
}

auto entry_of(const std::vector<Record>& rows [[clang::lifetimebound]], const Record& wanted, std::size_t index) -> std::optional<const Record&>;

template <typename Visit, typename Result = std::invoke_result_t<const Visit&, const material_parameter&, Value&, std::optional<const Value&>, const std::string&>>
auto each_pair(Record& record, std::optional<const Record&> other, const Visit& visit, const std::string& place = {}) -> Result {
    constexpr data::outcomes::Overloaded walk{[](auto rows, auto step) static
            requires(std::is_void_v<Result>)
        { std::ranges::for_each(rows, step); },
        [](auto rows, auto step) static
            requires(!std::is_void_v<Result>)
        { return data::outcomes::each(std::move(rows), std::move(step)); }};
    constexpr data::outcomes::Overloaded followed{[](auto current, auto nested) static
            requires(std::is_void_v<Result>)
        {
            current();
            nested();
        },
        [](auto current, auto nested) static
            requires(!std::is_void_v<Result>)
        { return current().and_then(nested); }};
    return walk(numbered(record.values), [&](const auto& row) -> Result {
        const auto& [index, value] = row;
        const auto& parameter = record.definition->parameters[index];
        const auto theirs = other.transform([&](const Record& held [[clang::lifetimebound]]) -> const Value& { return held.values[index]; });
        const auto at = std::is_void_v<Result> ? std::string{} : joined(place, parameter.name);
        const auto descend = [&] {
            return walk(numbered(value.records), [&](const auto& entry) -> Result {
                const auto& [number, inner] = entry;
                const auto partner = theirs.and_then([&](const Value& held [[clang::lifetimebound]]) { return entry_of(held.records, inner, number); });
                return each_pair(inner, partner, visit, !at.empty() && is_list(parameter) ? indexed(at, number) : at);
            });
        };
        return followed([&] { return visit(parameter, value, theirs, at); }, descend);
    });
}

// --- [COMPARISON]

auto alike(const material_parameter& parameter, const Control& one, const Control& other) -> bool;

auto alike(const material_parameter& parameter, const Value& one, const Value& other) -> bool;

// --- [BOUNDARY]

auto answered(std::optional<void* _Nullable&> error, const std::expected<void, scheduling::Failure>& outcome) noexcept -> scheduling_status;

auto answer(void* _Nullable* _Nullable error, auto operation) noexcept -> scheduling_status { return answered(data::outcomes::borrowed(error), scheduling::contain(std::move(operation))); }

}

#pragma clang assume_nonnull end
