#include "lists.hpp"

#include <algorithm>
#include <format>
#include <functional>
#include <numeric>
#include <optional>
#include <ranges>
#include <string_view>
#include <utility>

#include "data/outcomes/traversal.hpp"
#include "graphics/shading/fields/evaluation.h"
#include "records.hpp"

#pragma clang assume_nonnull begin

using data::outcomes::fold;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::viewed;

namespace graphics::materials {
namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto count_at(const Record_bytes& record, const Address& at) -> std::size_t { return got<std::uint32_t>(record.at({.list = at.list, .offset = at.offset + sizeof(void*)})); }

auto making(std::string_view name) -> const field_type* _Nullable {
    const auto kinds =
        std::views::iota(field_kind_none + 1U, std::uint32_t{field_kind_added}) | std::views::transform([](std::uint32_t kind) static { return field_kind_type(static_cast<field_kind>(kind)); });
    const auto found = std::ranges::find_if(kinds, [&](const field_type* type) { return type->made != nullptr && type->name == name; });
    return found != kinds.end() ? *found : nullptr;
}

// --- [LAYOUT]

auto grown(Record_blocks made, const field_type& type, const field_member& member, const Record_bytes& record, const Part& part) -> std::expected<Record_blocks, Failure> {
    const auto* const stated = record.at(part.at).data();
    const auto rows = type.made(stated, nullptr);
    const Address list{.list = part.at.list, .offset = part.at.offset + member.offset};
    const auto add = [&] {
        auto& tree = made.own.emplace_back(rows.bytes);
        type.made(stated, tree.data());
        const auto replaced = record.list_at(list);
        made.blocks[replaced] = replaced != 0U ? std::span<const std::byte>{} : made.blocks[replaced];
        std::erase_if(made.links, [&](const List_link& link) { return link.block == list.list && link.offset == list.offset; });
        made.links.push_back({.block = list.list, .offset = list.offset, .target = made.blocks.size()});
        made.blocks.emplace_back(tree);
        return std::move(made);
    };
    return rows.reason != 0U ? failure(Cause::invalid, std::format("{} cannot be laid out for a shader. Entry {} is refused for reason {}", part.place, rows.entry, rows.reason))
                             : std::expected<Record_blocks, Failure>{add()};
}

auto guides_of(const Part& part) -> std::vector<Address> {
    return part.definition->parameters
           | std::views::filter([](const material_parameter& held) static { return held.kind == material_parameter_kind_guide; })
           | std::views::transform([&](const material_parameter& held) {
                 return std::views::indices(std::max(held.count, 1U))
                        | std::views::transform([&part, &held](std::size_t entry) { return Address{.list = part.at.list, .offset = part.at.offset + held.offset + entry * sizeof(material_guide)}; });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

}

// --- [EXPORTED]

auto Record_blocks::arranged() && -> Record_blocks {
    constexpr auto alignment = 16UZ;
    starts.assign(blocks.size() + 1U, 0U);
    std::transform_inclusive_scan(
        blocks.begin(), blocks.end(), starts.begin() + 1, std::plus{}, [](std::span<const std::byte> block) static { return (block.size() + alignment - 1U) / alignment * alignment; }, 0UZ);
    return std::move(*this);
}

auto Record_blocks::write(std::span<std::byte> contents, std::uint64_t address) const -> void {
    std::ranges::for_each(std::views::zip(blocks, starts), [&](const auto& entry) {
        const auto& [block, start] = entry;
        std::ranges::copy(block, contents.subspan(start).begin());
    });
    std::ranges::for_each(links, [&](const List_link& link) {
        const auto first = blocks[link.target].empty() ? std::uint64_t{} : address + starts[link.target];
        put(contents.subspan(place({.list = link.block, .offset = link.offset})), first);
    });
}

auto settled(const field_graph& fields, std::span<const field_control> controls, Record_bytes record) -> Record_bytes {
    const auto lists = record.links | std::views::filter([](const List_link& link) static { return link.block == 0U; }) | std::views::transform([&](const List_link& link) {
        auto& rows = record.lists[link.target - 1U];
        const auto count = count_at(record, {.offset = link.offset});
        return field_list{
            .rows = rows.data(),
            .place = static_cast<std::uint32_t>(link.offset) + 1U,
            .count = static_cast<std::uint32_t>(count),
            .size = static_cast<std::uint32_t>(rows.size() / std::max(count, 1UZ)),
            .reserved = 0U
        };
    }) | std::ranges::to<std::vector>();
    const field_storage storage{.record = record.record.data(), .lists = lists.data(), .list_count = lists.size()};
    auto asked = fields;
    asked.controls = controls.data();
    asked.control_count = controls.size();
    field_graph_lower(&asked, &storage);
    return record;
}

auto blocks_of(const Definition& definition, const Record_bytes& record, const std::string& place) -> std::expected<Record_blocks, Failure> {
    Record_blocks whole{.blocks = {std::span{record.record}}, .links = record.links};
    whole.blocks.append_range(record.lists | std::views::transform([](const std::vector<std::byte>& list) static { return std::span{list}; }));
    const auto parts = parts_of(definition, record, {}, place);
    whole.guides = parts | std::views::transform(guides_of) | std::views::join | std::ranges::to<std::vector>();
    return fold(parts, std::move(whole), [&](Record_blocks made, const Part& part) {
        const auto* const type = making(part.definition->name);
        const auto members = viewed(type != nullptr ? type->members : nullptr, type != nullptr ? type->member_count : 0UZ)
                             | std::views::filter([](const field_member& member) static { return member.kind == field_member_kind_made; });
        return fold(members, std::move(made), [&](Record_blocks held, const field_member& member) { return grown(std::move(held), *type, member, record, part); });
    }).transform([](Record_blocks made) static { return std::move(made).arranged(); });
}

}

#pragma clang assume_nonnull end
