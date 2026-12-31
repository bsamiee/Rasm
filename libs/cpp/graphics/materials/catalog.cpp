#include "catalog.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <filesystem>
#include <format>
#include <iterator>
#include <limits>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include <glaze/core/context.hpp>
#include <glaze/core/meta.hpp>
#include <glaze/core/opts.hpp>
#include <glaze/core/read.hpp>
#include <glaze/core/reflect.hpp>
#include <glaze/file/file_ops.hpp>
#include <glaze/json/generic_fwd.hpp>
#include <glaze/json/write.hpp>
#include <magic_enum/magic_enum.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/pictures.h"

#include "composition.h"
#include "design.h"
#include "library.h"
#include "records.hxx"
#include "slots.h"
#include "stage.h"
#include "texel.h"

using data::outcomes::each;
using data::outcomes::find;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;

namespace graphics::materials {
namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARAMETERS]

template <std::integral Integer = std::uint32_t>
auto whole_in(const glz::generic& row, std::string_view key, std::optional<Integer> absent = Integer{}) -> std::expected<Integer, Failure> {
    const auto held = member(row, key);
    const auto exact = [](double number) static -> std::optional<Integer> {
        constexpr auto largest = (std::uint64_t{1} << std::min(std::numeric_limits<Integer>::digits, std::numeric_limits<double>::digits)) - 1U;
        constexpr auto least = std::max(-static_cast<double>(largest), static_cast<double>(std::numeric_limits<Integer>::lowest()));
        return number >= least && number <= static_cast<double>(largest) && std::is_eq(std::trunc(number) <=> number) ? std::optional{static_cast<Integer>(number)} : std::nullopt;
    };
    const auto value = held ? as<double>(held).and_then(exact).or_else([&] { return as<std::string>(held).and_then(decimal<Integer>); }) : absent;
    return value ? std::expected<Integer, Failure>{*value} : failure(Cause::invalid, std::format("{}.{} is not a representable integer", text_in(row, "name"), key));
}

auto unit_in(const glz::generic& row) -> std::expected<parameter_unit, Failure> {
    return whole_in(row, "unit").and_then([](std::uint32_t value) static {
        return data::outcomes::present(
            magic_enum::enum_cast<parameter_unit>(value), [value] -> std::expected<parameter_unit, Failure> { return failure(Cause::unsupported, std::format("unknown parameter unit {}", value)); });
    });
}

auto flags_of(const glz::generic& row) -> std::uint32_t {
    constexpr std::array flags{
        std::pair{"share", material_parameter_flags_share},
        std::pair{"seed", material_parameter_flags_seed},
        std::pair{"per_piece", material_parameter_flags_piece},
        std::pair{"supplied", material_parameter_flags_supplied},
        std::pair{"flags", material_parameter_flags_combined},
        std::pair{"per_surface", material_parameter_flags_surface},
        std::pair{"own_name", material_parameter_flags_own},
        std::pair{"color_spread", material_parameter_flags_spread}
    };
    return std::ranges::fold_left(flags, 0U, [&](std::uint32_t held, const auto& flag) { return held | (as<bool>(member(row, flag.first)).value_or(false) ? std::to_underlying(flag.second) : 0U); });
}

auto parameter_of(Definition& made, const glz::generic& row) -> std::expected<material_parameter, Failure> {
    constexpr auto endless = std::numeric_limits<double>::infinity();
    const auto kept = [&](std::string_view held) -> const std::string& { return made.texts.emplace_back(held); };
    const auto text = [&](std::string_view key) -> const std::string& { return kept(text_in(row, key)); };
    const auto kind = case_of<material_parameter_kind>(text_in(row, "kind"));
    const auto scalar = member(row, "scalar") ? case_of<parameter_scalar>(text_in(row, "scalar")) : std::optional{parameter_scalar_float32};
    const auto flags = flags_of(row);
    const bool combined = is_combined({.flags = flags});
    const bool writes = (made.name == glz::name_v<material_adjustment> || made.name == glz::name_v<material_contribution>) && text_in(row, "type") == glz::name_v<material_property>;
    const auto named = [&](const glz::generic& choice) {
        return whole_in<std::int64_t>(choice, "value", std::nullopt).and_then([&](std::int64_t value) -> std::expected<material_case, Failure> {
            return (combined || writes) && !std::in_range<std::uint32_t>(value) ? failure(Cause::invalid, std::format("{}.{} names a choice outside 32 bits", made.name, text_in(row, "path")))
                                                                                : std::expected<material_case, Failure>{material_case{.name = kept(text_in(choice, "name")).c_str(), .value = value}};
        });
    };
    const auto build = [&](std::uint32_t offset, std::uint32_t count, std::uint32_t lanes, parameter_unit unit, std::vector<material_case> choices) {
        const auto [lowest, highest] = finite_range(*scalar);
        const auto bound = [&](std::string_view key, double absent) { return stored(*scalar, number_in(row, key, absent)); };
        const auto least = number_in(row, "least", -endless);
        const auto most = number_in(row, "most", endless);
        std::erase_if(choices, [writes](const material_case& choice) { return writes && !material_property_is_stated(static_cast<material_property>(choice.value)); });
        const auto& held = made.cases.emplace_back(std::move(choices));
        const auto part = text_in(row, "part");
        return material_parameter{
            .name = text("path").c_str(),
            .title = text("title").c_str(),
            .meaning = text("meaning").c_str(),
            .subject = text("subject").c_str(),
            .code = text("code").c_str(),
            .part = part.empty() ? nullptr : kept(part).c_str(),
            .cases = held.empty() ? nullptr : held.data(),
            .case_count = held.size(),
            .least = combined ? std::max(least, lowest) : stored(*scalar, least),
            .most = combined ? std::min(most, highest) : stored(*scalar, most),
            .usual_least = bound("usual_least", least),
            .usual_most = bound("usual_most", most),
            .kind = *kind,
            .unit = unit,
            .scalar = *scalar,
            .offset = offset,
            .lanes = lanes,
            .count = count,
            .flags = flags,
            .reserved = 0U,
        };
    };
    const auto admitted = [&](const material_parameter& held) {
        return held.lanes > std::tuple_size_v<decltype(Control::lanes)> ? failure(Cause::unsupported, std::format("{}.{} has too many lanes", made.name, held.name))
               : combined && !combined_limits(held)
                   ? failure(Cause::invalid, std::format("{}.{} combines the bits {:#x}, and no combination lies within {} to {}", made.name, held.name, combined_mask(held), held.least, held.most))
                   : std::expected<material_parameter, Failure>{held};
    };
    return !kind || !scalar ? failure(Cause::unsupported,
                                  std::format("{}.{} is listed as {} of {}, which this library does not read", made.name, text_in(row, "path"), text_in(row, "kind"), text_in(row, "scalar")))
                            : data::outcomes::build_from<Failure>(
                                  build, whole_in(row, "offset"), whole_in(row, "count"), whole_in(row, "lanes"), unit_in(row), data::outcomes::traverse(rows_in(row, "cases"), named))
                                  .and_then(admitted);
}

auto definition_of(const glz::generic& row) -> std::expected<Definition, Failure> {
    const auto name = text_in(row, "name");
    const auto stated_role = text_in(row, "role");
    const auto role = stated_role.empty() ? std::optional{material_role_part} : case_of<material_role>(stated_role);
    const auto omitted = rows_in(row, "omitted");
    const auto read = [&](std::size_t size, std::uint32_t surfaces, std::uint32_t lanes) {
        const auto part = [&](const glz::generic& span) {
            const auto placed = [&](std::size_t offset, std::size_t length) -> std::expected<Span_in_record, Failure> {
                return offset <= size && length <= size - offset ? std::expected<Span_in_record, Failure>{Span_in_record{.offset = offset, .size = length}}
                                                                 : failure(Cause::invalid, std::format("{} omits bytes outside its record", name));
            };
            return data::outcomes::build_from<Failure>(placed, whole_in<std::size_t>(span, "offset"), whole_in<std::size_t>(span, "size"));
        };
        Definition made{.name = std::string{name}, .size = size, .omitted = {}, .surfaces = surfaces, .lanes = lanes, .role = *role, .width = static_cast<float>(number_in(row, "width"))};
        const auto listed = [](const glz::generic& parameter) static {
            return text_in(parameter, "kind") != name_of(material_parameter_kind_picture) || text_in(parameter, "type") == glz::name_v<field_picture_slot>;
        };
        return data::outcomes::traverse(omitted, part)
            .and_then([&](std::vector<Span_in_record> parts) {
                made.omitted = std::move(parts);
                return data::outcomes::traverse(rows_in(row, "parameters") | std::views::filter(listed), [&](const glz::generic& parameter) { return parameter_of(made, parameter); });
            })
            .transform([&](std::vector<material_parameter> parameters) {
                made.parameters = std::move(parameters);
                return std::move(made);
            });
    };
    return name.empty() ? failure(Cause::invalid, "a listed record needs a name")
           : !role      ? failure(Cause::unsupported, std::format("{} is listed as {}, a role this library does not know", name, stated_role))
           : omitted.size() > std::numeric_limits<std::uint32_t>::digits
               ? failure(Cause::invalid, std::format("{} omits more parts than fit in its mask", name))
               : data::outcomes::build_from<Failure>(read, whole_in<std::size_t>(row, "size"), whole_in(row, "surfaces"), whole_in(row, "lanes"));
}

template <typename Number, std::size_t Count>
auto lanes_of(const glz::generic& value) -> std::array<Number, Count> {
    std::array<Number, Count> lanes{};
    const auto rows = data::outcomes::borrowed(value.get_if<glz::generic::array_t>());
    std::ranges::transform(rows | std::views::join | std::views::take(Count), lanes.begin(), [](const glz::generic& lane) static {
        return Number{static_cast<float>(data::outcomes::borrowed(lane.get_if<double>()).value_or(0.0))};
    });
    return lanes;
}

auto channel_of(std::deque<std::string>& texts, const glz::generic& row) -> std::expected<material_channel, Failure> {
    const auto channel = [&](std::uint32_t property, parameter_unit unit) {
        const auto text = [&](std::string_view key) -> const char* { return texts.emplace_back(text_in(row, key)).c_str(); };
        const auto unformed = member(row, "unformed").transform(lanes_of<float, 4U>).value_or(std::array<float, 4U>{});
        return material_channel{
            .name = text("name"),
            .exchange = text("exchange"),
            .meaning = text("meaning"),
            .code = text("code"),
            .property = static_cast<material_property>(property),
            .unit = unit,
            .lanes = material_property_lanes(property),
            .color = as<bool>(member(row, "color")).value_or(false) ? 1U : 0U,
            .least = static_cast<float>(number_in(row, "least")),
            .most = static_cast<float>(number_in(row, "most")),
            .unformed = {unformed[0], unformed[1], unformed[2], unformed[3]},
        };
    };
    return data::outcomes::build_from<Failure>(channel, whole_in<std::uint32_t>(row, "property", std::nullopt), unit_in(row));
}

}

// --- [GRAPHS]

Record_bytes::Record_bytes(const Record_bytes& other)
    : record{other.record},
      lists{other.lists},
      links{other.links},
      pictures{other.pictures},
      controls{other.controls},
      control_lists{other.control_lists},
      fixed{other.fixed},
      held{other.held},
      held_lists{other.held_lists} {
    linked();
}

auto Record_bytes::linked() -> void {
    const auto follow = [&](std::vector<field_control>& rows, const std::vector<std::size_t>& targets) {
        std::ranges::for_each(std::views::zip(rows, targets), [&](const auto& pair) -> void {
            const auto& [control, target] = pair;
            const void* const first = target != 0U ? lists[target - 1U].data() : nullptr;
            control.response.knots.first = static_cast<const field_knot*>(first);
        });
    };
    std::ranges::for_each(links, [&](const List_link& link) {
        const void* const first = lists[link.target - 1U].data();
        put(at(link.at), first);
    });
    std::ranges::for_each(pictures, [&](const Picture_slot& slot) { put(at(slot.at).subspan(offsetof(field_picture_slot, path)), slot.path.c_str()); });
    follow(controls, control_lists);
    follow(held, held_lists);
    const auto answered = [&](const auto& row) { return !std::ranges::binary_search(fixed, static_cast<std::size_t>(std::get<0>(row))); };
    varying.assign_range(std::views::enumerate(controls) | std::views::take(fixed.empty() ? 0 : std::ssize(controls)) | std::views::filter(answered) | std::views::values);
}

auto Record_bytes::list(const Address& place, std::vector<std::byte> bytes) -> std::size_t {
    lists.push_back(std::move(bytes));
    links.push_back({.at = place, .target = lists.size()});
    return lists.size();
}

auto Record_bytes::list_at(const Address& place) const -> std::size_t { return find(links, place, &List_link::at).transform(&List_link::target).value_or(0UZ); }

Graph::Graph(std::vector<Node> stages, std::vector<Node> drivers, std::size_t relieved, std::uint32_t seed)
    : nodes{std::move(stages)}, fields{std::move(drivers)}, graph{} {
    const auto every = std::views::concat(nodes, fields);
    entries.assign_range(every | std::views::transform([](const Node& node) static {
        return node.entries | std::views::transform([](const Entry& row) static {
            return material_entry{
                .place = row.place.c_str(),
                .name = row.name.empty() ? nullptr : row.name.c_str(),
                .base = row.base.empty() ? nullptr : row.base.c_str(),
                .source = row.source.empty() ? nullptr : row.source.c_str()
            };
        }) | std::ranges::to<std::vector>();
    }));
    stated.assign_range(every | std::views::transform([](const Node& node) static { return node.stated | std::views::transform(&std::string::c_str) | std::ranges::to<std::vector>(); }));
    static constexpr const char* unstated = "";
    described.assign_range(std::views::zip(every, entries, stated) | std::views::transform([](const auto& row) static {
        const auto& [node, named, set] = row;
        return material_node{
            .stage = node.stage().name.c_str(),
            .place = node.place.empty() ? nullptr : node.place.c_str(),
            .record = node.made.record.data(),
            .standard = node.standard ? node.standard->record.data() : nullptr,
            .size = node.made.record.size(),
            .controls = node.made.controls.data(),
            .control_count = node.made.controls.size(),
            .held = node.made.held.data(),
            .held_count = node.made.held.size(),
            .entries = named.data(),
            .entry_count = named.size(),
            .stated = set.empty() ? &unstated : set.data(),
            .stated_count = set.size(),
            .before = node.before,
            .second = node.second,
        };
    }));
    images.assign_range(every | std::views::transform([](const Node& node) static {
        return node.made.pictures | std::views::transform([&node](const Picture_slot& held) {
            const auto slot = got<field_picture_slot>(node.made.at(held.at));
            return material_image{
                .place = held.place.c_str(), .path = held.path.c_str(), .color = slot.content == field_picture_content_color ? 1U : 0U, .page = held.page, .layer = held.layer.c_str()
            };
        });
    }) | std::views::join);
    const auto drawn = std::span<const material_node>{described}.subspan(nodes.size());
    graph = {
        .nodes = described.data(),
        .count = nodes.size(),
        .formed = relieved,
        .fields = drawn.data(),
        .field_count = drawn.size(),
        .images = images.data(),
        .image_count = images.size(),
        .seed = seed,
    };
}

namespace {

auto same_response(const field_response& left, const field_response& right, std::uint32_t lanes) -> bool {
    const auto knot = [lanes](const field_knot& first, const field_knot& second) {
        const auto values = [](const field_knot& row) static { return std::bit_cast<std::array<float, 4U>>(row.value); };
        return std::is_eq(first.at <=> second.at) && std::ranges::equal(values(first) | std::views::take(lanes), values(second) | std::views::take(lanes));
    };
    return left.blend == right.blend && left.measure == right.measure && std::ranges::equal(data::outcomes::borrowed(left.knots), data::outcomes::borrowed(right.knots), knot);
}

auto same_control(const field_control& left, const field_control& right) -> bool {
    const auto routing = [](const field_control& row) static { return std::tie(row.field, row.lane, row.reach, row.lanes, row.offset, row.mask, row.scalar, row.rows, row.row, row.least, row.most); };
    return routing(left) == routing(right) && same_response(left.response, right.response, left.lanes);
}

auto same_record(const Definition& definition, std::span<const std::byte> left, std::span<const std::byte> right) -> bool {
    return std::ranges::all_of(std::views::zip(definition.parameters, definition.parts), [&](const auto& member) {
        const auto& [parameter, part] = member;
        const auto left_part = left.subspan(parameter.offset);
        const auto right_part = right.subspan(parameter.offset);
        const auto count = std::max(1UZ, std::size_t{parameter.count});
        const auto nested = [&](auto one, auto other) { return same_record(*part, one, other); };
        const auto picture = [](const field_picture_slot& slot) static { return std::pair{slot.texture, slot.content}; };
        const auto guide = [](const material_guide& first, const material_guide& second) static {
            const auto reading = [](const material_guide& value) static { return std::tuple{value.field, value.lane, std::bit_cast<std::array<float, 2U>>(value.extent)}; };
            return reading(first) == reading(second) && same_response(first.response, second.response, 1U);
        };
        const auto scalar = [&](std::size_t index) {
            const auto offset = index * parameter_scalar_size(parameter.scalar);
            return std::is_eq(number_at(left_part.subspan(offset), parameter.scalar) <=> number_at(right_part.subspan(offset), parameter.scalar));
        };
        return part != nullptr                                      ? std::ranges::equal(records_in(parameter, *part, left_part), records_in(parameter, *part, right_part), nested)
               : parameter.kind == material_parameter_kind_picture  ? picture(got<field_picture_slot>(left_part)) == picture(got<field_picture_slot>(right_part))
               : parameter.kind == material_parameter_kind_guide    ? guide(got<material_guide>(left_part), got<material_guide>(right_part))
               : parameter.kind == material_parameter_kind_response ? same_response(got<field_response>(left_part), got<field_response>(right_part), std::max(1U, parameter.lanes))
               : parameter.kind == material_parameter_kind_field    ? got<std::uint32_t>(left_part) == got<std::uint32_t>(right_part)
                                                                    : std::ranges::all_of(std::views::indices(count * parameter.lanes), scalar);
    });
}

}

auto Node::repeats(const Node& earlier) const -> bool {
    return &stage() == &earlier.stage() && second == earlier.second && std::ranges::equal(made.executing(), earlier.made.executing(), same_control)
           && same_record(stage(), made.record, earlier.made.record);
}

auto Node::operator==(const Node& other) const -> bool { return before == other.before && repeats(other) && std::ranges::equal(made.held, other.made.held, same_control); }

// --- [PLACES]

auto joined(const std::string& path, std::string_view key) -> std::string { return path.empty() || key.starts_with('[') ? path + std::string{key} : std::format("{}.{}", path, key); }

auto indexed(const std::string& path, std::size_t index) -> std::string { return std::format("{}[{}]", path, index); }

auto parts_of(const Definition& definition, const Record_bytes& record, const Address& at, std::optional<const std::string&> place) -> std::vector<Part> {
    std::vector<Part> made{};
    const auto nested = [](const auto& row) static { return std::get<1>(row) != nullptr; };
    const auto visit = [&](this const auto& self, const Definition& of, const Address& start, const std::string& path) -> void {
        made.push_back({.definition = &of, .at = start, .place = path});
        std::ranges::for_each(std::views::zip(of.parameters, of.parts) | std::views::filter(nested), [&](const auto& row) -> void {
            const auto& [parameter, part] = row;
            const bool rows = parameter.kind == material_parameter_kind_rows;
            const Address own{.list = start.list, .offset = start.offset + parameter.offset};
            const auto first = rows ? Address{.list = record.list_at(own)} : own;
            const auto count = !rows ? std::max(1UZ, std::size_t{parameter.count}) : first.list != 0U ? record.lists[first.list - 1U].size() / part->size : 0UZ;
            const auto spot = place ? joined(path, parameter.name) : std::string{};
            std::ranges::for_each(std::views::indices(count),
                [&](std::size_t index) { self(*part, {.list = first.list, .offset = first.offset + index * part->size}, place && is_list(parameter) ? indexed(spot, index) : spot); });
        });
    };
    visit(definition, at, place.value_or(std::string{}));
    return made;
}

// --- [LISTING]

auto Definition::preset(std::string_view wanted) const -> std::optional<const material_preset&> {
    return find(presets, wanted, [](const material_preset& held) static { return std::string_view{held.name}; });
}

auto Definition::index(std::string_view wanted) const -> std::optional<std::size_t> {
    const auto found = std::ranges::find(parameters, wanted, [](const material_parameter& held) static { return std::string_view{held.name}; });
    return found != parameters.end() ? std::optional{static_cast<std::size_t>(found - parameters.begin())} : std::nullopt;
}

namespace {

auto written(const glz::generic& held) -> std::string { return glz::write_json(held).value_or(std::string{}); }

}

auto Catalog::read(const material_source& source) -> std::expected<Listed, Failure> {
    const auto stated = data::outcomes::borrowed(source.listing, source.listing_size);
    const auto beside = [&](std::string_view path) -> std::expected<Listed, Failure> {
        std::string text{};
        const auto fault = glz::file_to_buffer(text, std::filesystem::path{std::u8string{std::from_range, path}}.replace_extension(".json").string());
        return fault == glz::error_code::none ? read(std::string_view{text}) : failure(Cause::missing, std::format("no listing beside {}", path));
    };
    return !stated.empty() ? read(std::string_view{stated}) : source.shaders.path != nullptr ? beside(text_of(source.shaders.path)) : failure(Cause::missing, "a shader library needs a listing");
}

auto Catalog::read(std::string_view listing) -> std::expected<Listed, Failure> {
    glz::generic document{};
    const auto fault = listing.empty() ? glz::error_ctx{} : glz::read<glz::opts{.null_terminated = false}>(document, listing);
    const auto definitions = data::outcomes::borrowed(document.get_if<glz::generic::object_t>())
                                 .and_then([](glz::generic::object_t& root [[clang::lifetimebound]]) static { return find(root, "records"); })
                                 .and_then([](glz::generic& held [[clang::lifetimebound]]) static { return data::outcomes::borrowed(held.get_if<glz::generic::array_t>()); });
    Listed found{.digest = std::string{text_in(document, "digest")}};
    const auto remember = [&](glz::generic& row) -> std::expected<void, Failure> {
        const auto known = find(index, text_in(row, "name"));
        const auto laid = [&](const Definition& held) { found.stages.insert(found.stages.end(), held.role != material_role_part ? 1U : 0U, &held); };
        const auto keep = [&] {
            return definition_of(row).transform([&](Definition made) {
                made.stated = std::move(row);
                const auto& held = records.emplace_back(std::move(made));
                index.emplace(held.name, records.size() - 1U);
                laid(held);
            });
        };
        const auto repeat = [&] -> std::expected<void, Failure> {
            const auto fields = [](const glz::generic& held) static { return member(held, "parameters").transform(written); };
            auto& held = records[*known];
            laid(held);
            const auto join = [&] {
                auto& slot = held.stated.get_object()["presets"];
                auto* const original = slot.get_if<glz::generic::array_t>();
                auto looks = original != nullptr ? std::move(*original) : glz::generic::array_t{};
                const auto add = [&](const glz::generic& look) -> std::expected<void, Failure> {
                    const auto name = text_in(look, "name");
                    const auto same = find(looks, name, [](const glz::generic& one [[clang::lifetimebound]]) static { return text_in(one, "name"); });
                    const bool differs = same && written(*same) != written(look);
                    looks.insert(looks.end(), same ? 0U : 1U, look);
                    return differs ? failure(Cause::invalid, std::format("two listings give the look {} of {} different values", name, held.name)) : std::expected<void, Failure>{};
                };
                return each(rows_in(row, "presets"), add).transform([&] { slot = glz::generic(std::move(looks)); });
            };
            const bool alike = !held.stated.is_null() && whole_in<std::size_t>(row, "size") == held.size && fields(held.stated) == fields(row);
            return !alike ? failure(Cause::invalid, std::format("two listings describe {} differently", held.name)) : rows_in(row, "presets").empty() ? std::expected<void, Failure>{} : join();
        };
        return known ? repeat() : keep();
    };
    const auto describe_channels = [&] -> std::expected<void, Failure> {
        const auto rows = member(document, "channels").transform(written).value_or(std::string{});
        const auto keep = [&] {
            return data::outcomes::traverse(rows_in(document, "channels"), [&](const glz::generic& row) { return channel_of(texts, row); }).transform([&](std::vector<material_channel> entries) {
                channels = std::move(entries);
                channel_rows = rows;
            });
        };
        return rows.empty() || channel_rows == rows ? std::expected<void, Failure>{} : channel_rows ? failure(Cause::unsupported, "two listings describe different surface properties") : keep();
    };
    const auto ship = [&](const auto& row) -> std::expected<void, Failure> {
        const auto [held, fresh] = chains.try_emplace(row.first, row.second);
        return fresh || written(held->second) == written(row.second) ? std::expected<void, Failure>{}
                                                                     : failure(Cause::invalid, std::format("two listings ship the chain {} with different stages", row.first));
    };
    const auto table = [&](std::string_view group, auto keep) {
        const auto rows = as<glz::generic::object_t>(member(document, group));
        return each(rows | std::views::join, keep);
    };
    const auto keep_color = [&](const auto& row) -> std::expected<void, Failure> {
        const auto& [name, value] = row;
        const auto mean = lanes_of<double, 3U>(value);
        const auto [held, fresh] = colors.try_emplace(name, mean);
        return fresh || held->second == mean ? std::expected<void, Failure>{} : failure(Cause::invalid, std::format("two listings measure the color {} differently", name));
    };
    const auto keep_spread = [&](const auto& row) -> std::expected<void, Failure> {
        const auto& [name, value] = row;
        const auto mean = find(colors, name).value_or(std::array<double, 3U>{});
        std::array<double, 3U> spread{};
        std::ranges::transform(
            lanes_of<double, 3U>(value), mean, spread.begin(), [](double strayed, double middle) static { return middle > 0.0 ? std::sqrt(std::log1p(strayed / middle * (strayed / middle))) : 0.0; });
        spreads.insert_or_assign(name, spread);
        return {};
    };
    return fault ? failure(Cause::invalid, std::format("the listing is no JSON: {}", glz::format_error(fault, listing)))
                 : describe_channels()
                       .and_then([&] { return table("chains", ship); })
                       .and_then([&] { return table("colors", keep_color); })
                       .and_then([&] { return table("deviations", keep_spread); })
                       .and_then([&] { return each(definitions | std::views::join, remember); })
                       .transform([&] { return std::move(found); });
}

auto Catalog::describe() -> std::expected<void, Failure> {
    const auto link = [&](Definition& held) {
        return each(held.parameters, [&](const material_parameter& parameter) -> std::expected<void, Failure> {
            const bool holds = parameter.kind == material_parameter_kind_part || parameter.kind == material_parameter_kind_rows;
            const auto part = holds ? record(text_of(parameter.part)) : std::nullopt;
            const auto entry = parameter.kind == material_parameter_kind_rows       ? sizeof(field_knot_rows)
                               : parameter.kind == material_parameter_kind_picture  ? sizeof(field_picture_slot)
                               : parameter.kind == material_parameter_kind_guide    ? sizeof(material_guide)
                               : parameter.kind == material_parameter_kind_response ? sizeof(field_response)
                               : parameter.kind == material_parameter_kind_field    ? sizeof(std::uint32_t)
                               : part                                               ? part->size
                                                                                    : std::size_t{parameter.lanes} * parameter_scalar_size(parameter.scalar);
            held.parts.push_back(part ? &*part : nullptr);
            return holds && !part
                       ? failure(Cause::invalid, std::format("{}.{} is made of {}, which no listing describes", held.name, parameter.name, parameter.part != nullptr ? parameter.part : "nothing"))
                   : parameter.offset > held.size || entry == 0U || entry > (held.size - parameter.offset) / std::max(1U, parameter.count)
                           || (part && (part->size == 0U || (parameter.kind == material_parameter_kind_rows && part->size > std::numeric_limits<std::size_t>::max() / field_rows_limit)))
                       ? failure(Cause::invalid, std::format("{}.{} lies outside its record", held.name, parameter.name))
                       : std::expected<void, Failure>{};
        });
    };
    const auto shape = [&](Definition& held) { return each(rows_in(held.stated, "presets"), [&](const glz::generic& row) { return preset_graph(*this, held, row); }); };
    const auto list_of = [](const material_parameter& entry) static {
        const auto path = text_of(entry.part);
        return std::string{path.substr(path.rfind('.') + 1U)};
    };
    lists.insert_range(records | std::views::transform(&Definition::parameters) | std::views::join | std::views::filter([](const material_parameter& held) static {
        return held.kind == material_parameter_kind_entry && held.part != nullptr;
    }) | std::views::transform(list_of));
    return each(records, link).and_then([&] { return each(records, shape); }).transform([&] {
        const auto keep = [&](std::string held) -> const std::string& { return texts.emplace_back(std::move(held)); };
        const auto text = [&](const glz::generic& row, std::string_view key) -> const std::string& { return keep(std::string{text_in(row, key)}); };
        const auto words_of = [&](const glz::generic& row) {
            auto& words = synonyms.emplace_back();
            std::ranges::for_each(rows_in(row, "synonyms"), [&](const glz::generic& word) { words.push_back(keep(as<std::string>(word).value_or(std::string{})).c_str()); });
            return std::span<const char* const>{words};
        };
        stages.assign_range(records | std::views::transform([&](Definition& held) {
            const auto stated = std::exchange(held.stated, glz::generic{});
            const auto words = words_of(stated);
            held.presets.assign_range(std::views::zip(held.looks, rows_in(stated, "presets")) | std::views::transform([&](const auto& pair) {
                const auto& [look, row] = pair;
                const auto& graph = look.graph.graph;
                const auto called = words_of(row);
                const auto& source = text(row, "source");
                return material_preset{
                    .name = text(row, "name").c_str(),
                    .title = text(row, "title").c_str(),
                    .family = text(row, "family").c_str(),
                    .synonyms = called.data(),
                    .synonym_count = called.size(),
                    .source = source.empty() ? nullptr : source.c_str(),
                    .node = &look.graph.described.front(),
                    .fields = graph.fields,
                    .field_count = graph.field_count,
                };
            }));
            return material_stage{
                .name = held.name.c_str(),
                .title = text(stated, "title").c_str(),
                .meaning = text(stated, "meaning").c_str(),
                .family = text(stated, "family").c_str(),
                .subject = text(stated, "subject").c_str(),
                .synonyms = words.data(),
                .synonym_count = words.size(),
                .size = held.size,
                .parameters = held.parameters.data(),
                .parameter_count = held.parameters.size(),
                .presets = held.presets.data(),
                .preset_count = held.presets.size(),
                .role = held.role,
                .surfaces = held.surfaces,
                .lanes = held.lanes,
                .width = held.width,
            };
        }));
        histories.assign_range(chains | std::views::transform([&](const auto& row) {
            const auto words = words_of(row.second);
            const auto& source = text(row.second, "source");
            return material_chain{
                .name = row.first.c_str(),
                .title = text(row.second, "title").c_str(),
                .text = keep(std::format("{{ \"formed\": [{{ \"chain\": \"{}\" }}] }}\n", row.first)).c_str(),
                .family = text(row.second, "family").c_str(),
                .subject = text(row.second, "subject").c_str(),
                .source = source.empty() ? nullptr : source.c_str(),
                .synonyms = words.data(),
                .synonym_count = words.size(),
                .role = case_of<material_role>(text_in(row.second, "role")).value_or(material_role_substance),
                .width = static_cast<float>(number_in(row.second, "width")),
            };
        }));
        channel_rows.reset();
    });
}

auto Catalog::record(std::string_view name) const -> std::optional<const Definition&> {
    return find(index, name).transform([this](std::size_t at) -> const Definition& { return records[at]; });
}

auto Catalog::channel(std::uint32_t property) const -> std::optional<const material_channel&> { return find(channels, static_cast<material_property>(property), &material_channel::property); }

auto Catalog::lanes(std::uint32_t property) const -> std::uint32_t { return channel(property).transform(&material_channel::lanes).value_or(0U); }

auto Catalog::name(std::uint32_t property) const -> std::string {
    const auto held = channel(property);
    return held ? std::string{held->name} : std::format("property {}", property);
}

auto Catalog::kept(std::string text) const -> const std::string& {
    const std::scoped_lock held{guard};
    return *places.insert(std::move(text)).first;
}

}

// --- [INTERFACE]

auto material_library_stages_read(const material_library* library, const material_stage* _Nullable* _Nonnull stages) noexcept -> size_t {
    const auto& held = library->catalog->stages;
    *stages = held.data();
    return held.size();
}

auto material_library_chains_read(const material_library* library, const material_chain* _Nullable* _Nonnull chains) noexcept -> size_t {
    const auto& held = library->catalog->histories;
    *chains = held.data();
    return held.size();
}

auto material_library_channels_read(const material_library* library, const material_channel* _Nullable* _Nonnull channels) noexcept -> size_t {
    const auto& held = library->catalog->channels;
    *channels = held.data();
    return held.size();
}
