#include "place.h"

#include <algorithm>
#include <cstddef>
#include <cstring>
#include <ranges>
#include <span>

#include "graphics/shading/climate.h"
#include "graphics/shading/fields/lowering.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto standing(const material_place& place) -> material_standing { return {.place = place, .year = shading_climate_year_of(&place.climate)}; }

}

// --- [EXPORTS] -------------------------------------------------------------------------

auto material_setting_made(const void* const setting, void* _Nullable const bytes) noexcept -> field_made {
    material_setting held{};
    std::memcpy(&held, setting, sizeof(held));
#pragma clang unsafe_buffer_usage begin
    const std::span places{held.places.first, held.places.first != nullptr ? held.places.count : 0U};
    const std::span made{static_cast<std::byte*>(bytes), bytes != nullptr ? places.size() * sizeof(material_standing) : 0U};
#pragma clang unsafe_buffer_usage end
    std::ranges::for_each(std::views::zip(places | std::views::transform(standing), std::views::indices(made.size() / sizeof(material_standing))), [&](const auto& row) {
        const auto& [stood, index] = row;
        std::ranges::copy(std::as_bytes(std::span{&stood, 1UZ}), made.subspan(index * sizeof(material_standing)).begin());
    });
    return {.bytes = places.size() * sizeof(material_standing)};
}
