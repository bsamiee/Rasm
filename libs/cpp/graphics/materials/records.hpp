#pragma once

#include <glaze/json/generic_fwd.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <map>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

#include "catalog.hpp"
#include "data/outcomes/traversal.hpp"
#include "design.h"
#include "graphics/scheduling/outcome.hpp"
#include "library.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [REFUSALS]

struct Refusal : scheduling::Failure {
    explicit(false) Refusal(scheduling::Failure held, material_refusal reason = material_refusal_none, std::array<double, 2U> limits = {})
        : Failure{std::move(held)}, kind{reason}, fits{limits} {}

    material_refusal kind;
    std::array<double, 2U> fits;
};

// --- [VALUES]

struct Step;

struct Record;

struct Source {
    std::string name{};
    std::vector<Step> own{};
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
    Source source{};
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
    Source source{};
    Response response{};
    field_lane lane{};
    std::array<double, 2U> extent{};
};

struct Picture {
    std::string path{};
    field_picture_content content{};
    void* _Nullable texture{};
};

struct Value {
    std::variant<std::vector<Control>, std::vector<Record>, Picture, Guide, Response, Source> held{};
    bool stated{};
};

struct Record {
    const Definition* _Nullable definition{};
    std::string name{};
    std::string base{};
    std::string source{};
    std::vector<Value> values{};
};

// --- [STEPS]

struct Input {
    std::string surface{};
    std::vector<Step> steps{};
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

struct Listed_preset {
    Node record;
    std::vector<Node> fields;
};

// --- [CODECS]

inline constexpr std::string_view constant_field{"field_value"};

struct Numbering {
    std::function<std::expected<std::uint32_t, Refusal>(const Source&, const std::string&)> field;
    std::function<std::expected<std::uint32_t, Refusal>(const std::string&, const std::string&)> surface;
    std::function<std::span<const Node>()> fields;
};

struct Object_member {
    std::string_view name;
    std::function<std::expected<void, Refusal>(const glz::generic&, const std::string&)> read;
};

struct Decoder {
    std::reference_wrapper<const Catalog> catalog;
    std::string inserted{};
    bool fields_only{};
    bool listed{};

    auto step(Step& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal>;

    auto steps(std::vector<Step>& held, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal>;

    auto rows(std::vector<Step>& held, const std::string& record, const glz::generic& value, const std::string& place) const -> std::expected<void, Refusal>;
};

struct Importer {
    std::reference_wrapper<const Catalog> catalog;
    std::span<const material_node> fields{};
    std::function<std::string(std::uint32_t)> surface{};
    std::span<const std::string> added{};

    auto step(const material_node& node, const std::string& place) const -> std::expected<Step, Refusal>;

    auto source(std::uint32_t number, const std::string& place) const -> std::expected<Source, Refusal>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

auto index_of(std::string_view token) -> std::optional<std::size_t>;

// --- [REFUSING]

auto refused(material_refusal kind, const std::string& place, std::string_view reason, std::array<double, 2U> fits = {}) -> std::unexpected<Refusal>;

auto offered(std::string_view wanted, std::vector<std::string> names) -> std::string;

inline auto accepted() -> std::expected<void, Refusal> { return {}; }

// --- [OBJECTS]

auto shown(const glz::generic& value) -> std::string;

auto is_name(std::string_view text) -> bool;

auto write_text(std::string& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal>;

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
    return rows != nullptr ? data::outcomes::each(*rows, change) : refused(material_refusal_unfit, place, std::format("is {}, no object of names", shown(value)));
}

// --- [NODES]

auto name_in(const material_node& node) -> std::string;

// --- [PRESETS]

auto preset_graph(const Catalog& catalog, const Definition& definition, const glz::generic& row) -> std::expected<Listed_preset, Refusal>;

auto preset_record(const Catalog& catalog, const Definition& definition, std::string_view name) -> std::optional<Record>;

auto updated(const Catalog& catalog, const Record& record) -> Record;

auto state_changes(Record& record, const Record& usual) -> void;

// --- [CONVERSIONS]

auto blank(const Definition& definition) -> Record;

auto node_of(const Catalog& catalog, const Record& record, const std::string& place, const Numbering& numbering) -> std::expected<Node, Refusal>;

auto json_of(const Step& step) -> glz::generic;

auto json_of(const field_control& control, const Source& source) -> glz::generic;

auto text_of(const glz::generic& value) -> std::string;

// --- [REFERENCES]

auto each_step(Step& step, const std::function<void(Step&)>& visit) -> void;

auto each_source(Step& step, const std::function<void(Source&)>& visit) -> void;

auto each_value(Record& record, const std::function<void(const std::string&, const material_parameter&, Value&)>& visit) -> void;

auto each_pair(
    Record& held, const Record& other, const std::string& place, const std::function<std::expected<void, Refusal>(const std::string&, const material_parameter&, Value&, const Value&)>& visit)
    -> std::expected<void, Refusal>;

auto each_control(Record& record, const std::function<void(const std::string&, const material_parameter&, Control&)>& visit) -> void;

// --- [BOUNDARY]

auto answered(std::optional<const material_error* _Nullable&> error, std::expected<void, Refusal> outcome) noexcept -> material_status;

}

#pragma clang assume_nonnull end
