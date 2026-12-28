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

using data::outcomes::each;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::viewed;

namespace graphics::materials {
namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto list_at(const Record_bytes& record, const Address& at) -> std::optional<std::size_t> {
    const auto found = std::ranges::find_if(record.links, [&](const List_link& link) { return link.block == at.list && link.offset == at.offset; });
    return found != record.links.end() ? std::optional{found->target} : std::nullopt;
}

auto count_at(const Record_bytes& record, const Address& at) -> std::size_t { return got<std::uint32_t>(record.at({.list = at.list, .offset = at.offset + sizeof(void*)})); }

auto making(std::string_view name) -> const field_type* _Nullable {
    const auto kinds =
        std::views::iota(field_kind_none + 1U, std::uint32_t{field_kind_added}) | std::views::transform([](std::uint32_t kind) static { return field_kind_type(static_cast<field_kind>(kind)); });
    const auto found = std::ranges::find_if(kinds, [&](const field_type* type) { return type->made != nullptr && type->name == name; });
    return found != kinds.end() ? *found : nullptr;
}

// --- [LAYOUT]

struct Layout {
    const Record_bytes& record;
    Record_blocks made{};

    auto grow(const field_type& type, const field_member& member, const Address& at, const std::string& place) -> std::expected<void, Failure> {
        const auto* const stated = record.at(at).data();
        const auto rows = type.made(stated, nullptr);
        const Address list{.list = at.list, .offset = at.offset + member.offset};
        const auto add = [&] {
            auto& tree = made.own.emplace_back(rows.bytes);
            type.made(stated, tree.data());
            std::ranges::for_each(list_at(record, list), [&](std::size_t replaced) { made.blocks[replaced] = {}; });
            std::erase_if(made.links, [&](const List_link& link) { return link.block == list.list && link.offset == list.offset; });
            made.links.push_back({.block = list.list, .offset = list.offset, .target = made.blocks.size()});
            made.blocks.emplace_back(tree);
            return std::expected<void, Failure>{};
        };
        return rows.reason != 0U ? failure(Cause::invalid, std::format("{} cannot be laid out for a shader. Entry {} is refused for reason {}", place, rows.entry, rows.reason)) : add();
    }

    auto part(const Definition& definition, const Address& at, const std::string& place) -> std::expected<void, Failure> {
        const auto* const type = making(definition.name);
        const auto members = viewed(type != nullptr ? type->members : nullptr, type != nullptr ? type->member_count : 0UZ)
                             | std::views::filter([](const field_member& member) static { return member.kind == field_member_kind_made; });
        const auto parameter = [&](std::size_t index) -> std::expected<void, Failure> {
            const auto& own = definition.parameters[index];
            const auto* const inner = definition.parts[index];
            const Address first{.list = at.list, .offset = at.offset + own.offset};
            const auto spot = joined(place, own.name);
            const auto entries = [&](const Address& from, std::size_t count, bool listed) {
                return each(std::views::indices(count),
                    [&](std::size_t entry) { return part(*inner, {.list = from.list, .offset = from.offset + entry * inner->size}, listed ? indexed(spot, entry) : spot); });
            };
            const auto guides = [&] {
                made.guides.append_range(std::views::indices(std::max(own.count, 1U))
                                         | std::views::transform([&](std::size_t entry) { return Address{.list = first.list, .offset = first.offset + entry * sizeof(material_guide)}; }));
                return std::expected<void, Failure>{};
            };
            switch (own.kind) {
            case material_parameter_kind_part:
                return entries(first, std::max(own.count, 1U), own.count > 0U);
            case material_parameter_kind_rows:
                return each(list_at(record, first), [&](std::size_t list) { return entries({.list = list}, count_at(record, first), true); });
            case material_parameter_kind_guide:
                return guides();
            case material_parameter_kind_number:
            case material_parameter_kind_color:
            case material_parameter_kind_choice:
            case material_parameter_kind_entry:
            case material_parameter_kind_surface:
            case material_parameter_kind_word:
            case material_parameter_kind_picture:
            case material_parameter_kind_response:
                return {};
            }
            __builtin_verbose_trap("material_parameter_kind", "the kind is no enumerator");
        };
        return each(members, [&](const field_member& member) { return grow(*type, member, at, place); }).and_then([&] { return each(std::views::indices(definition.parameters.size()), parameter); });
    }
};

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
    std::ranges::for_each(record.links, [&](const List_link& link) {
        const void* const first = record.lists[link.target - 1U].data();
        put(record.at({.list = link.block, .offset = link.offset}), first);
    });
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
    Layout layout{.record = record, .made = {.blocks = {std::span{record.record}}, .links = record.links}};
    layout.made.blocks.append_range(record.lists | std::views::transform([](const std::vector<std::byte>& list) static { return std::span{list}; }));
    return layout.part(definition, {}, place).transform([&] { return std::move(layout.made).arranged(); });
}

}

#pragma clang assume_nonnull end
