#include "catalog.hxx"

#include <glaze/core/context.hpp>
#include <glaze/core/opts.hpp>
#include <glaze/core/read.hpp>
#include <glaze/core/reflect.hpp>
#include <glaze/file/file_ops.hpp>
#include <glaze/json/generic_fwd.hpp>
#include <glaze/json/write.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <filesystem>
#include <format>
#include <functional>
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

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"
#include "design.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/pictures.h"
#include "library.h"
#include "records.hxx"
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

// --- [JSON]

auto written(const glz::generic& held) -> std::string { return glz::write_json(held).value_or(std::string{}); }

// --- [PARAMETERS]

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
    return std::ranges::fold_left(flags, 0U, [&](std::uint32_t held, const auto& flag) { return held | (member(row, flag.first) ? std::to_underlying(flag.second) : 0U); });
}

auto parameter_of(Definition& made, const glz::generic& row) -> std::expected<material_parameter, Failure> {
    constexpr auto endless = std::numeric_limits<double>::infinity();
    const auto kept = [&](std::string_view held) -> const std::string& { return made.texts.emplace_back(held); };
    const auto text = [&](std::string_view key) -> const std::string& { return kept(text_in(row, key)); };
    const auto kind = case_of<material_parameter_kind>(text_in(row, "kind"));
    const auto scalar = case_of<parameter_scalar>(member(row, "scalar") ? text_in(row, "scalar") : std::string_view{"float32"});
    const auto lanes = static_cast<std::uint32_t>(number_in(row, "lanes"));
    const auto build = [&] {
        const auto bound = [&](std::string_view key, double absent) { return stored(*scalar, number_in(row, key, absent)); };
        const auto least = bound("least", -endless);
        const auto most = bound("most", endless);
        const bool writes = (made.name == adjustment_stage || made.name == contribution_record) && text_in(row, "type") == "material_property";
        const auto cases = rows_in(row, "cases") | std::views::filter([&](const glz::generic& choice) {
            return !writes || material_property_is_stated(static_cast<material_property>(static_cast<std::uint32_t>(number_in(choice, "value"))));
        }) | std::views::transform([&](const glz::generic& choice) {
            return material_case{.name = kept(text_in(choice, "name")).c_str(), .value = static_cast<std::int64_t>(number_in(choice, "value"))};
        }) | std::ranges::to<std::vector>();
        const auto& held = made.cases.emplace_back(cases);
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
            .least = least,
            .most = most,
            .usual_least = bound("usual_least", least),
            .usual_most = bound("usual_most", most),
            .kind = *kind,
            .unit = static_cast<parameter_unit>(number_in(row, "unit")),
            .scalar = *scalar,
            .offset = static_cast<std::uint32_t>(number_in(row, "offset")),
            .lanes = lanes,
            .count = static_cast<std::uint32_t>(number_in(row, "count")),
            .flags = flags_of(row),
            .reserved = 0U,
        };
    };
    return !kind || !scalar || lanes > std::tuple_size_v<decltype(Control::lanes)>
               ? failure(
                     Cause::unsupported, std::format("{}.{} is listed as {} of {}, which this library does not read", made.name, text_in(row, "path"), text_in(row, "kind"), text_in(row, "scalar")))
               : std::expected<material_parameter, Failure>{build()};
}

auto definition_of(const glz::generic& row) -> std::expected<Definition, Failure> {
    const auto stated_role = text_in(row, "role");
    const auto role = stated_role.empty() ? std::optional{material_role_part} : case_of<material_role>(stated_role);
    Definition made{
        .name = std::string{text_in(row, "name")},
        .size = static_cast<std::size_t>(number_in(row, "size")),
        .omitted = rows_in(row, "omitted") | std::views::transform([](const glz::generic& part) static {
            return Span_in_record{.offset = static_cast<std::size_t>(number_in(part, "offset")), .size = static_cast<std::size_t>(number_in(part, "size"))};
        }) | std::ranges::to<std::vector>(),
        .surfaces = static_cast<std::uint32_t>(number_in(row, "surfaces")),
        .lanes = static_cast<std::uint32_t>(number_in(row, "lanes")),
        .role = role.value_or(material_role_part),
        .width = static_cast<float>(number_in(row, "width")),
        .stated = &row,
    };
    const auto keep = [&](const glz::generic& parameter) { return parameter_of(made, parameter).transform([&](const material_parameter& held) { made.parameters.push_back(held); }); };
    const auto listed = [](const glz::generic& parameter) static {
        return text_in(parameter, "kind") != name_of(material_parameter_kind_picture) || text_in(parameter, "type") == "field_picture_slot";
    };
    return made.name.empty() ? failure(Cause::invalid, "a listed record needs a name")
           : !role           ? failure(Cause::unsupported, std::format("{} is listed as {}, a role this library does not know", made.name, stated_role))
                             : each(rows_in(row, "parameters") | std::views::filter(listed), keep).transform([&] { return std::move(made); });
}

auto channel_of(std::deque<std::string>& texts, const glz::generic& row) -> material_channel {
    const auto text = [&](std::string_view key) -> const std::string& { return texts.emplace_back(text_in(row, key)); };
    const auto whole = [&](std::string_view key) { return static_cast<std::uint32_t>(number_in(row, key)); };
    const auto color = member(row, "color");
    std::array<float, 4U> unformed{};
    std::ranges::transform(rows_in(row, "unformed") | std::views::take(unformed.size()), unformed.begin(), [](const glz::generic& lane) static {
        const auto held = as<double>(std::optional<const glz::generic&>{lane});
        return held ? static_cast<float>(*held) : 0.0F;
    });
    return {
        .name = text("name").c_str(),
        .exchange = text("exchange").c_str(),
        .meaning = text("meaning").c_str(),
        .code = text("code").c_str(),
        .property = static_cast<material_property>(whole("property")),
        .unit = static_cast<parameter_unit>(whole("unit")),
        .lanes = whole("lanes"),
        .color = color && as<bool>(color).value_or(true) ? 1U : 0U,
        .least = static_cast<float>(number_in(row, "least")),
        .most = static_cast<float>(number_in(row, "most")),
        .unformed = {unformed[0], unformed[1], unformed[2], unformed[3]},
    };
}

}

// --- [GRAPHS]

Record_bytes::Record_bytes(const Record_bytes& other)
    : record{other.record},
      lists{other.lists},
      texts{other.texts},
      links{other.links},
      pictures{other.pictures},
      controls{other.controls},
      control_lists{other.control_lists},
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
        put(at({.list = link.block, .offset = link.offset}), first);
    });
    std::ranges::for_each(std::views::zip(pictures, texts), [&](const auto& pair) -> void {
        const auto& [slot, path] = pair;
        put(at({.list = slot.at.list, .offset = slot.at.offset + __builtin_offsetof(field_picture_slot, path)}), path.c_str());
    });
    follow(controls, control_lists);
    follow(held, held_lists);
}

auto Record_bytes::list_at(const Address& place) const -> std::size_t {
    const auto found = std::ranges::find_if(links, [&](const List_link& link) { return link.block == place.list && link.offset == place.offset; });
    return found != links.end() ? found->target : 0U;
}

auto Record_bytes::at(const Address& place) -> std::span<std::byte> { return std::span{place.list == 0U ? record : lists[place.list - 1U]}.subspan(place.offset); }

auto Record_bytes::at(const Address& place) const -> std::span<const std::byte> { return std::span{place.list == 0U ? record : lists[place.list - 1U]}.subspan(place.offset); }

auto Record_bytes::laid_at(const Address& place) const -> std::size_t {
    constexpr auto alignment = 16UZ;
    const auto aligned = [](const std::vector<std::byte>& block) static { return (block.size() + alignment - 1U) / alignment * alignment; };
    const auto before = lists | std::views::take(place.list - std::min(place.list, 1UZ)) | std::views::transform(aligned);
    return std::ranges::fold_left(before, place.list != 0U ? aligned(record) : 0UZ, std::plus{}) + place.offset;
}

auto Record_bytes::lay(std::span<std::byte> contents, std::uint64_t address) const -> void {
    std::ranges::copy(record, contents.begin());
    std::ranges::for_each(std::views::indices(lists.size()), [&](std::size_t list) { std::ranges::copy(lists[list], contents.subspan(laid_at({.list = list + 1U})).begin()); });
    std::ranges::for_each(links, [&](const List_link& link) {
        put(contents.subspan(laid_at({.list = link.block, .offset = link.offset})), lists[link.target - 1U].empty() ? std::uint64_t{} : address + laid_at({.list = link.target}));
    });
}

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
    stated.assign_range(every | std::views::transform([](const Node& node) static {
        std::vector<const char*> places{};
        std::ranges::for_each(node.stated, [&](const std::string& held) { places.push_back(held.c_str()); });
        return places;
    }));
    static constexpr const char* unstated = "";
    described.assign_range(std::views::zip(every, entries, stated) | std::views::transform([](const auto& row) static {
        const auto& [node, named, set] = row;
        return material_node{
            .stage = node.stage.c_str(),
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
            const auto path = data::outcomes::borrowed(slot.path);
            return material_image{
                .place = held.place.c_str(), .path = path ? &*path : "", .color = slot.content == field_picture_content_color ? 1U : 0U, .page = held.page, .layer = held.layer.c_str()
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

auto alike(const Node& one, const Node& other) -> bool {
    const auto same = [](std::span<const std::byte> held, std::span<const std::byte> wanted) static { return std::ranges::equal(held, wanted); };
    const auto bare = [](Record_bytes held) static {
        std::ranges::for_each(held.links, [&](const List_link& link) { put(held.at({.list = link.block, .offset = link.offset}), std::uint64_t{}); });
        std::ranges::for_each(
            held.pictures, [&](const Picture_slot& slot) { put(held.at({.list = slot.at.list, .offset = slot.at.offset + __builtin_offsetof(field_picture_slot, path)}), std::uint64_t{}); });
        std::ranges::for_each(held.controls, [](field_control& control) static { control.response.knots.first = nullptr; });
        return held;
    };
    const auto mine = bare(one.made);
    const auto theirs = bare(other.made);
    return one.stage == other.stage && one.before == other.before && one.second == other.second && same(mine.record, theirs.record) && std::ranges::equal(mine.lists, theirs.lists)
           && same(std::as_bytes(std::span{mine.controls}), std::as_bytes(std::span{theirs.controls}));
}

// --- [PLACES]

auto joined(const std::string& path, std::string_view key) -> std::string { return path.empty() || key.starts_with('[') ? path + std::string{key} : std::format("{}.{}", path, key); }

auto indexed(const std::string& path, std::size_t index) -> std::string { return std::format("{}[{}]", path, index); }

auto parts_of(const Definition& definition, const Record_bytes& record, const Address& at, const std::string& place) -> std::vector<Part> {
    std::vector<Part> made{{.definition = &definition, .at = at, .place = place}};
    std::ranges::for_each(std::views::zip(definition.parameters, definition.parts), [&](const auto& row) -> void {
        const auto& [parameter, part] = row;
        const bool rows = parameter.kind == material_parameter_kind_rows;
        const Address own{.list = at.list, .offset = at.offset + parameter.offset};
        const auto list = rows ? record.list_at(own) : 0UZ;
        const auto first = rows ? Address{.list = list} : own;
        const auto count = part == nullptr ? 0UZ : !rows ? std::max(1UZ, std::size_t{parameter.count}) : list != 0U ? record.lists[list - 1U].size() / part->size : 0UZ;
        const auto spot = joined(place, parameter.name);
        std::ranges::for_each(std::views::indices(count), [&](std::size_t index) {
            made.append_range(parts_of(*part, record, {.list = first.list, .offset = first.offset + index * part->size}, rows || parameter.count > 0U ? indexed(spot, index) : spot));
        });
    });
    return made;
}

auto holds(const Definition& definition, const std::function<bool(const material_parameter&)>& wanted) -> bool {
    return std::ranges::any_of(definition.parameters, wanted) || std::ranges::any_of(definition.parts, [&](const Definition* _Nullable part) { return part != nullptr && holds(*part, wanted); });
}

// --- [LISTING]

auto Definition::preset(std::string_view wanted) const -> std::optional<const material_preset&> {
    return find(presets, wanted, [](const material_preset& held) static { return std::string_view{held.name}; });
}

auto Definition::index(std::string_view wanted) const -> std::optional<std::size_t> {
    const auto found = std::ranges::find(parameters, wanted, [](const material_parameter& held) static { return std::string_view{held.name}; });
    return found != parameters.end() ? std::optional{static_cast<std::size_t>(found - parameters.begin())} : std::nullopt;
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
    glz::generic parsed{};
    const auto fault = listing.empty() ? glz::error_ctx{} : glz::read<glz::opts{.null_terminated = false}>(parsed, listing);
    const auto& document = documents.emplace_back(std::move(parsed));
    Listed found{.digest = std::string{text_in(document, "digest")}};
    const auto remember = [&](const glz::generic& row) -> std::expected<void, Failure> {
        const auto known = record(text_in(row, "name"));
        const auto laid = [&](const Definition& held) { found.stages.insert(found.stages.end(), held.role != material_role_part ? 1U : 0U, &held); };
        const auto keep = [&] {
            return definition_of(row).transform([&](Definition made) {
                const auto& held = records.emplace_back(std::move(made));
                index.emplace(held.name, &held);
                laid(held);
            });
        };
        const auto repeat = [&] -> std::expected<void, Failure> {
            const auto shape = [](const glz::generic& held) static { return std::pair{number_in(held, "size"), member(held, "parameters").transform(written)}; };
            auto& held = *std::ranges::find(records, known->name, &Definition::name);
            laid(held);
            const auto join = [&] {
                auto whole = *held.stated;
                auto looks = rows_in(whole, "presets") | std::ranges::to<glz::generic::array_t>();
                const auto add = [&](const glz::generic& look) -> std::expected<void, Failure> {
                    const auto name = text_in(look, "name");
                    const auto own = written(look);
                    const auto same = find(looks, name, [](const glz::generic& one [[clang::lifetimebound]]) static { return text_in(one, "name"); }).transform(written);
                    looks.insert(looks.end(), same ? 0U : 1U, look);
                    return same.value_or(own) == own ? std::expected<void, Failure>{} : failure(Cause::invalid, std::format("two listings give the look {} of {} different values", name, held.name));
                };
                return each(rows_in(row, "presets"), add).transform([&] {
                    whole.get_object()["presets"] = glz::generic(std::move(looks));
                    held.stated = &documents.emplace_back(std::move(whole));
                });
            };
            const bool alike = held.stated != nullptr && shape(*held.stated) == shape(row);
            return !alike ? failure(Cause::invalid, std::format("two listings describe {} differently", held.name)) : rows_in(row, "presets").empty() ? std::expected<void, Failure>{} : join();
        };
        return known ? repeat() : keep();
    };
    const auto describe_channels = [&] -> std::expected<void, Failure> {
        const auto rows = member(document, "channels").transform(written).value_or(std::string{});
        const auto keep = [&] {
            channel_rows = rows;
            channels.assign_range(rows_in(document, "channels") | std::views::transform([&](const glz::generic& row) { return channel_of(texts, row); }));
            return std::expected<void, Failure>{};
        };
        return rows.empty() || channel_rows == rows ? std::expected<void, Failure>{} : channel_rows ? failure(Cause::unsupported, "two listings describe different surface properties") : keep();
    };
    const auto shipped = as<glz::generic::object_t>(member(document, "chains"));
    const auto ship = [&] {
        const auto keep = [&](const auto& row) -> std::expected<void, Failure> {
            const auto [held, fresh] = chains.try_emplace(row.first, row.second);
            return fresh || written(held->second) == written(row.second) ? std::expected<void, Failure>{}
                                                                         : failure(Cause::invalid, std::format("two listings ship the chain {} with different stages", row.first));
        };
        return shipped ? each(*shipped, keep) : std::expected<void, Failure>{};
    };
    const auto each_color = [&](std::string_view group, auto keep) {
        const auto table = member(document, group);
        const auto rows = as<glz::generic::object_t>(table);
        const auto read_color = [&](const auto& row) {
            std::array<double, 3U> lanes{};
            std::ranges::transform(rows_in(*table, row.first) | std::views::take(lanes.size()), lanes.begin(), [](const glz::generic& lane) static {
                const auto number = as<double>(std::optional<const glz::generic&>{lane});
                return number ? double{static_cast<float>(*number)} : 0.0;
            });
            return keep(row.first, lanes);
        };
        return rows ? each(*rows, read_color) : std::expected<void, Failure>{};
    };
    const auto keep_color = [&](const std::string& name, const std::array<double, 3U>& mean) -> std::expected<void, Failure> {
        const auto [held, fresh] = colors.try_emplace(name, mean);
        return fresh || held->second == mean ? std::expected<void, Failure>{} : failure(Cause::invalid, std::format("two listings measure the color {} differently", name));
    };
    const auto keep_spread = [&](const std::string& name, const std::array<double, 3U>& deviation) -> std::expected<void, Failure> {
        const auto mean = find(colors, name).transform([](const std::array<double, 3U>& held) static { return held; }).value_or(std::array<double, 3U>{});
        std::array<double, 3U> spread{};
        std::ranges::transform(deviation, mean, spread.begin(), [](double strayed, double middle) static { return middle > 0.0 ? std::sqrt(std::log1p(strayed / middle * (strayed / middle))) : 0.0; });
        spreads.insert_or_assign(name, spread);
        return {};
    };
    return fault ? failure(Cause::invalid, std::format("the listing is no JSON: {}", glz::format_error(fault, listing)))
                 : describe_channels()
                       .and_then(ship)
                       .and_then([&] { return each_color("colors", keep_color); })
                       .and_then([&] { return each_color("deviations", keep_spread); })
                       .and_then([&] { return each(rows_in(document, "records"), remember); })
                       .transform([&] { return std::move(found); });
}

auto Catalog::describe() -> std::expected<void, Failure> {
    const auto link = [&](Definition& held) {
        return each(held.parameters, [&](const material_parameter& parameter) -> std::expected<void, Failure> {
            const bool holds = parameter.kind == material_parameter_kind_part || parameter.kind == material_parameter_kind_rows;
            const auto part = holds ? record(text_of(parameter.part)) : std::nullopt;
            const auto entry = parameter.kind == material_parameter_kind_rows ? sizeof(field_knot_rows) : part ? part->size : std::size_t{parameter.lanes} * parameter_scalar_size(parameter.scalar);
            held.parts.push_back(part ? &*part : nullptr);
            return holds && !part
                       ? failure(Cause::invalid, std::format("{}.{} is made of {}, which no listing describes", held.name, parameter.name, parameter.part != nullptr ? parameter.part : "nothing"))
                   : parameter.offset + entry * std::max(1U, parameter.count) > held.size ? failure(Cause::invalid, std::format("{}.{} lies outside its record", held.name, parameter.name))
                                                                                          : std::expected<void, Failure>{};
        });
    };
    const auto shape = [&](Definition& held) {
        const auto presets = held.stated != nullptr ? rows_in(*held.stated, "presets") : std::span<const glz::generic>{};
        return each(presets, [&](const glz::generic& row) {
            return preset_graph(*this, held, row).transform([&](Listed_preset made) {
                held.looks.emplace_back(std::string{text_in(row, "name")}, std::string{text_in(row, "source")}, std::vector<Node>{std::move(made.record)}, std::move(made.fields));
            });
        });
    };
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
        stages.assign_range(records
                            | std::views::transform([&](Definition& held) {
                                  return data::outcomes::borrowed(std::exchange(held.stated, nullptr)).transform([&](const glz::generic& stated) {
                                      const auto words = words_of(stated);
                                      held.presets.assign_range(std::views::zip(held.looks, rows_in(stated, "presets")) | std::views::transform([&](const auto& pair) {
                                          const auto& [look, row] = pair;
                                          const auto& graph = look.graph.graph;
                                          const auto called = words_of(row);
                                          return material_preset{
                                              .name = look.name.c_str(),
                                              .title = text(row, "title").c_str(),
                                              .family = text(row, "family").c_str(),
                                              .synonyms = called.data(),
                                              .synonym_count = called.size(),
                                              .source = look.source.empty() ? nullptr : look.source.c_str(),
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
                                  });
                              })
                            | std::views::join
                            | std::ranges::to<std::vector>());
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
        }) | std::ranges::to<std::vector>());
        documents.clear();
        channel_rows.reset();
    });
}

auto Catalog::record(std::string_view name) const -> std::optional<const Definition&> {
    return find(index, name).transform([](const auto& held) static -> const Definition& { return *held; });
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

using graphics::materials::catalog_of;

auto material_library_stages_read(const material_library* library, const material_stage* _Nullable* _Nonnull stages) noexcept -> size_t {
    const auto& held = catalog_of(*library)->stages;
    *stages = held.data();
    return held.size();
}

auto material_library_chains_read(const material_library* library, const material_chain* _Nullable* _Nonnull chains) noexcept -> size_t {
    const auto& held = catalog_of(*library)->histories;
    *chains = held.data();
    return held.size();
}

auto material_library_channels_read(const material_library* library, const material_channel* _Nullable* _Nonnull channels) noexcept -> size_t {
    const auto& held = catalog_of(*library)->channels;
    *channels = held.data();
    return held.size();
}
