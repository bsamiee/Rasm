#include "parts.hpp"

#include <algorithm>
#include <cstddef>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "library.h"
#include "records.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {
namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto seats_of(const material_parameter& parameter, std::size_t size, const Record_bytes& record, const Address& first, const std::string& place) -> std::vector<std::pair<Address, std::string>> {
    const auto entries = [&](const Address& from, std::size_t count, bool several) {
        return std::views::indices(count)
               | std::views::transform([&](std::size_t entry) { return std::pair{Address{.list = from.list, .offset = from.offset + entry * size}, several ? indexed(place, entry) : place}; })
               | std::ranges::to<std::vector>();
    };
    const auto listed = [&] {
        const auto link = std::ranges::find_if(record.links, [&](const List_link& held) { return held.block == first.list && held.offset == first.offset; });
        return link != record.links.end() ? entries({.list = link->target}, record.lists[link->target - 1U].size() / size, true) : std::vector<std::pair<Address, std::string>>{};
    };
    switch (parameter.kind) {
    case material_parameter_kind_part:
        return entries(first, std::max(parameter.count, 1U), parameter.count > 0U);
    case material_parameter_kind_rows:
        return listed();
    case material_parameter_kind_number:
    case material_parameter_kind_color:
    case material_parameter_kind_choice:
    case material_parameter_kind_entry:
    case material_parameter_kind_surface:
    case material_parameter_kind_picture:
    case material_parameter_kind_guide:
    case material_parameter_kind_response:
        return {};
    }
    __builtin_verbose_trap("material_parameter_kind", "the kind is no enumerator");
}

}

auto parts_of(const Definition& definition, const Record_bytes& record, const Address& at, const std::string& place) -> std::vector<Part> {
    std::vector<Part> parts{{.definition = &definition, .at = at, .place = place}};
    std::ranges::for_each(std::views::zip(definition.parameters, definition.parts), [&](const auto& pair) {
        const auto& [parameter, inner] = pair;
        const auto seats = inner != nullptr ? seats_of(parameter, inner->size, record, {.list = at.list, .offset = at.offset + parameter.offset}, joined(place, parameter.name))
                                            : std::vector<std::pair<Address, std::string>>{};
        std::ranges::for_each(seats, [&](const auto& seat) { parts.append_range(parts_of(*inner, record, seat.first, seat.second)); });
    });
    return parts;
}

}

#pragma clang assume_nonnull end
