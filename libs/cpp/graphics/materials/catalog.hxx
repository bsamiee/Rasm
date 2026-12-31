#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <charconv>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

#include <glaze/core/tuple.hpp>
#include <glaze/json/generic_fwd.hpp>
#include <glaze/util/for_each.hpp>
#include <magic_enum/magic_enum.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/parameters/parameter.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/shading/fields/control.h"

#include "design.h"
#include "library.h"
#include "loss.h"
#include "stage.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RECORDS]

struct Address {
    std::size_t list{};
    std::size_t offset{};

    auto operator==(const Address&) const -> bool = default;
};

struct Picture_slot {
    std::string place{};
    std::string path{};
    std::uint32_t page{};
    std::string layer{};
    Address at{};
};

struct List_link {
    Address at;
    std::size_t target;
};

struct Record_bytes {
    Record_bytes() = default;

    Record_bytes(const Record_bytes& other);

    Record_bytes(Record_bytes&&) = default;

    auto operator=(const Record_bytes& other) -> Record_bytes& { return *this = Record_bytes{other}; }

    auto operator=(Record_bytes&&) -> Record_bytes& = default;
    ~Record_bytes() = default;

    std::vector<std::byte> record{};
    std::deque<std::vector<std::byte>> lists{};
    std::vector<List_link> links{};
    std::vector<Picture_slot> pictures{};
    std::vector<field_control> controls{};
    std::vector<std::size_t> control_lists{};
    std::vector<std::size_t> fixed MEANING("Places in controls of the choices with one value a field can answer, which the record holds already"){};
    std::vector<field_control> varying MEANING("The other controls where fixed names any, with knots of the same lists"){};
    std::vector<field_control> held{};
    std::vector<std::size_t> held_lists{};

    MEANING("Controls a field answers. The rest stand in the graph alone") auto executing() const [[clang::lifetimebound]] -> std::span<const field_control> {
        return fixed.empty() ? controls : varying;
    }

    auto linked() -> void;

    auto list(const Address& place, std::vector<std::byte> bytes = {}) -> std::size_t;

    auto list_at(const Address& place) const -> std::size_t;

    auto at(this auto& self [[clang::lifetimebound]], Address place) { return std::span{place.list == 0U ? self.record : self.lists[place.list - 1U]}.subspan(place.offset); }
};

struct Entry {
    std::string place{};
    std::string name{};
    std::string base{};
    std::string source{};
};

struct Control;

struct Definition;

struct Node {
    std::reference_wrapper<const Definition> definition;
    std::string place{};
    Record_bytes made{};
    std::optional<Record_bytes> standard{};
    std::vector<Entry> entries{};
    std::vector<std::string> stated{};
    std::shared_ptr<const std::map<std::string, Control>> nested MEANING("Controls of lists inside a list by their place, which hold the answer and lose its field in the record"){};
    std::uint32_t before{};
    std::uint32_t second{};

    auto stage() const [[clang::lifetimebound]] -> const Definition& { return definition.get(); }

    auto repeats(const Node& earlier) const -> bool;

    auto operator==(const Node& other) const -> bool;
};

struct Graph {
    Graph(std::vector<Node> stages, std::vector<Node> drivers, std::size_t relieved, std::uint32_t seed = 0U);

    Graph(Graph&&) = delete;

    std::vector<Node> nodes;
    std::vector<Node> fields;
    std::vector<std::vector<material_entry>> entries;
    std::vector<std::vector<const char*>> stated;
    std::vector<material_node> described;
    std::vector<material_image> images;
    material_graph graph;
};

// --- [LISTING]

struct Record;

struct Preset {
    Preset(Node record, std::vector<Node> fields)
        : graph{std::vector<Node>(std::from_range, std::views::single(std::move(record)) | std::views::as_rvalue), std::move(fields), 0U} {}

    Graph graph;
    mutable std::once_flag decoded{};
    mutable std::shared_ptr<const Record> basis{};
};

struct Span_in_record {
    std::size_t offset;
    std::size_t size;
};

struct Definition {
    std::string name;
    std::size_t size;
    std::vector<Span_in_record> omitted;
    std::uint32_t surfaces;
    std::uint32_t lanes;
    material_role role;
    float width;
    glz::generic stated{};
    std::deque<std::string> texts{};
    std::deque<std::vector<material_case>> cases{};
    std::vector<material_parameter> parameters{};
    std::vector<const Definition* _Nullable> parts{};
    std::deque<Preset> looks{};
    std::vector<material_preset> presets{};
    material_loss loss{material_loss_none};
    std::string span_kernel{};

    auto preset(std::string_view wanted) const [[clang::lifetimebound]] -> std::optional<const material_preset&>;

    auto index(std::string_view wanted) const -> std::optional<std::size_t>;
};

struct Part {
    const Definition* definition;
    Address at;
    std::string place;
};

struct Listed {
    std::string digest;
    std::vector<const Definition*> stages;
};

struct Catalog {
    std::deque<Definition> records{};
    std::vector<material_stage> stages{};
    std::vector<material_channel> channels{};
    std::vector<material_chain> histories{};
    std::map<std::string, glz::generic, std::less<>> chains{};
    std::map<std::string, std::array<double, 3U>, std::less<>> colors{};
    std::map<std::string, std::array<double, 3U>, std::less<>> spreads{};
    std::set<std::string, std::less<>> lists{};
    std::deque<std::string> texts{};
    std::deque<std::vector<const char*>> synonyms{};
    std::map<std::string_view, std::size_t> index{};
    std::optional<std::string> channel_rows{};
    mutable std::mutex guard{};
    mutable std::set<std::string, std::less<>> places{};

    auto read(const material_source& source) -> std::expected<Listed, scheduling::Failure>;

    auto read(std::string_view listing) -> std::expected<Listed, scheduling::Failure>;

    auto describe() -> std::expected<void, scheduling::Failure>;

    auto record(std::string_view name) const [[clang::lifetimebound]] -> std::optional<const Definition&>;

    auto channel(std::uint32_t property) const [[clang::lifetimebound]] -> std::optional<const material_channel&>;

    auto lanes(std::uint32_t property) const -> std::uint32_t;

    auto name(std::uint32_t property) const -> std::string;

    auto kept(std::string text) const [[clang::lifetimebound]] -> const std::string&;
};

struct Library;

}

struct material_library {
    std::shared_ptr<const graphics::materials::Catalog> catalog;
    std::shared_ptr<const graphics::materials::Library> state;
};

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NAMES]

template <typename Enum>
constexpr auto name_of(Enum held) -> std::string_view {
    const auto whole = magic_enum::enum_name(held);
    return whole.substr(std::min(whole.size(), magic_enum::enum_type_name<Enum>().size() + 1U));
}

using data::outcomes::text_of;

template <typename Enum>
constexpr auto case_of(std::string_view name) -> std::optional<Enum> {
    constexpr auto cases = magic_enum::enum_values<Enum>();
    return data::outcomes::find(cases, name, [](Enum held) static { return name_of(held); });
}

// --- [JSON]

template <std::integral Integer>
auto decimal(std::string_view digits) -> std::optional<Integer> {
    Integer value{};
    const auto last = std::to_address(digits.end());
    const auto read = std::from_chars(std::to_address(digits.begin()), last, value);
    return read.ec == std::errc{} && read.ptr == last ? std::optional{value} : std::nullopt;
}

inline auto member(const glz::generic& of [[clang::lifetimebound]], std::string_view key) -> std::optional<const glz::generic&> {
    return data::outcomes::borrowed(of.get_if<glz::generic::object_t>()).and_then([key](const glz::generic::object_t& object [[clang::lifetimebound]]) { return data::outcomes::find(object, key); });
}

template <typename Held>
auto as(std::optional<const glz::generic&> value) -> std::optional<const Held&> {
    return value.and_then([](const glz::generic& held [[clang::lifetimebound]]) static { return data::outcomes::borrowed(held.get_if<Held>()); });
}

inline auto text_in(const glz::generic& of [[clang::lifetimebound]], std::string_view key) -> std::string_view {
    return as<std::string>(member(of, key)).transform([](const std::string& held [[clang::lifetimebound]]) static { return std::string_view{held}; }).value_or(std::string_view{});
}

inline auto number_in(const glz::generic& of, std::string_view key, double absent = 0.0) -> double {
    const auto held = as<double>(member(of, key));
    return held ? *held : absent;
}

inline auto rows_in(const glz::generic& of [[clang::lifetimebound]], std::string_view key) -> std::span<const glz::generic> {
    return as<glz::generic::array_t>(member(of, key))
        .transform([](const glz::generic::array_t& held [[clang::lifetimebound]]) static { return std::span<const glz::generic>{held}; })
        .value_or(std::span<const glz::generic>{});
}

inline auto text_json(std::string_view held) -> std::optional<glz::generic> { return held.empty() ? std::nullopt : std::optional{glz::generic(held)}; }

template <typename... Members>
    requires(sizeof...(Members) % 2UZ == 0UZ)
auto json_object(glz::generic made, Members&&... members) -> glz::generic {
    auto fields = glz::forward_as_tuple(std::forward<Members>(members)...);
    glz::for_each<sizeof...(Members) / 2UZ>([&]<std::size_t Index> {
        const auto& key = glz::get<2UZ * Index>(fields);
        std::optional<glz::generic> value = glz::get<2UZ * Index + 1UZ>(std::move(fields));
        std::ranges::for_each(value, [&](glz::generic& held) { made[key] = std::move(held); });
    });
    return made;
}

auto json_array(auto&& rows, auto made) -> glz::generic { return std::forward<decltype(rows)>(rows) | std::views::transform(made) | std::ranges::to<glz::generic::array_t>(); }

inline auto laid_parts(const glz::generic& listed) -> glz::generic {
    const auto part = [&](std::string_view key) { return member(listed, key).transform([](const glz::generic& held) static { return held; }); };
    return json_object(glz::generic::object_t{}, "fields", part("fields"), "stages", part("stages"));
}

// --- [SCALARS]

template <typename Visit>
constexpr auto with_scalar(parameter_scalar scalar, Visit visit) {
    switch (scalar) {
#define PARAMETER_VISIT(name, type) \
    case parameter_scalar_##name: \
        return visit.template operator()<type>();
        PARAMETER_SCALARS(PARAMETER_VISIT)
#undef PARAMETER_VISIT
    }
    __builtin_verbose_trap("parameter_scalar", "the scalar is no enumerator");
}

inline auto stored(parameter_scalar scalar, double value) -> double {
    return with_scalar(scalar, [&]<typename Number> { return std::integral<Number> ? value : static_cast<double>(static_cast<Number>(value)); });
}

// --- [COMBINED_CHOICES]

inline auto is_combined(const material_parameter& parameter) -> bool { return (parameter.flags & material_parameter_flags_combined) != 0U; }

inline auto finite_range(parameter_scalar scalar) -> std::array<double, 2U> {
    return with_scalar(scalar,
        data::outcomes::Overloaded{
            []<typename Number> static { return std::array{static_cast<double>(std::numeric_limits<Number>::lowest()), static_cast<double>(std::numeric_limits<Number>::max())}; },
            []<std::same_as<PARAMETER_HALF> Number> static { return std::array{-static_cast<double>(__FLT16_MAX__), static_cast<double>(__FLT16_MAX__)}; }
        });
}

inline auto combined_mask(std::ranges::input_range auto&& choices) -> std::uint32_t {
    return std::ranges::fold_left(choices, 0U, [](std::uint32_t held, const material_case& choice) static { return held | static_cast<std::uint32_t>(choice.value); });
}

inline auto combined_mask(const material_parameter& parameter) -> std::uint32_t { return combined_mask(data::outcomes::borrowed(parameter.cases, parameter.case_count)); }

MEANING("First and last combination within the limits that its scalar, and a number of so many bits, holds exactly") inline auto combined_limits(
    const material_parameter& parameter, std::uint32_t precision = std::numeric_limits<std::uint32_t>::digits) -> std::optional<std::array<std::uint32_t, 2U>> {
    const auto mask = combined_mask(parameter);
    const auto least = std::ceil(std::max(parameter.least, 0.0));
    const auto most = std::floor(std::min(parameter.most, static_cast<double>(mask)));
    const auto held = with_scalar(parameter.scalar, [precision]<typename Number> {
        return std::integral<Number> ? precision : std::min(precision, sizeof(Number) == sizeof(PARAMETER_HALF) ? std::uint32_t{__FLT16_MANT_DIG__} : std::uint32_t{__FLT_MANT_DIG__});
    });
    const auto ends = [&] {
        const auto low = static_cast<std::uint32_t>(least);
        const auto first = submask_above(mask, low, held);
        const auto last = submask_below(mask, static_cast<std::uint32_t>(most), held);
        return first >= low && first <= last ? std::optional{std::array{first, last}} : std::nullopt;
    };
    return least <= most ? ends() : std::nullopt;
}

// --- [BYTES]

template <typename Value>
auto put(std::span<std::byte> into, const Value& value) -> void {
    std::ranges::copy(std::as_bytes(std::span{&value, 1UZ}), into.begin());
}

template <typename Value>
auto got(std::span<const std::byte> from) -> Value {
    std::array<std::byte, sizeof(Value)> held{};
    std::ranges::copy(from.first(sizeof(Value)), held.begin());
    return std::bit_cast<Value>(held);
}

inline auto number_at(std::span<const std::byte> from, parameter_scalar scalar) -> double {
    return with_scalar(scalar, [from]<typename Number> { return static_cast<double>(got<Number>(from)); });
}

inline auto records_in(const material_parameter& parameter, const Definition& part, std::span<const std::byte> member) {
    const bool listed = parameter.kind == material_parameter_kind_rows;
    const auto count = listed ? got<std::uint32_t>(member.subspan(sizeof(void*))) : std::max(1U, parameter.count);
    const auto* const first = listed ? static_cast<const std::byte*>(got<const void*>(member)) : member.data();
    const auto rows = data::outcomes::borrowed(first, count * part.size);
    return std::views::indices(count) | std::views::transform([rows, stride = part.size](std::uint32_t index) { return rows.subspan(index * stride, stride); });
}

// --- [PLACES]

auto joined(const std::string& path, std::string_view key) -> std::string;

auto indexed(const std::string& path, std::size_t index) -> std::string;

auto parts_of(const Definition& definition, const Record_bytes& record, const Address& at = {}, std::optional<const std::string&> place = {}) -> std::vector<Part>;

// --- [DEFINITIONS]

auto holds(const Definition& definition, const auto& wanted) -> bool {
    return std::ranges::any_of(definition.parameters, wanted) || std::ranges::any_of(definition.parts, [&](const Definition* _Nullable part) { return part != nullptr && holds(*part, wanted); });
}

}

#pragma clang assume_nonnull end
