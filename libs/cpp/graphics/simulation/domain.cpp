#include "domain.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <iterator>
#include <ranges>
#include <span>

#include "data/outcomes/borrowed.hpp"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/primitives.h"

namespace graphics::simulation {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto axes = 3UZ;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto halves(std::uint32_t count) -> bool {
    constexpr auto odd_parts = 3U * 5U;
    const auto odd = count >> static_cast<std::uint32_t>(std::countr_zero(count));
    return count == 1U || (count % 2U == 0U && odd < odd_parts && odd_parts % odd == 0U);
}

}

extern "C" auto simulation_domain_cells_read(const simulation_domain* domain, float cell, uint32_t* cells) noexcept -> void {
    constexpr auto most = static_cast<float>(simulation_most_side + 1);
    std::ranges::transform(std::array{domain->size.x, domain->size.y, domain->size.z}, data::outcomes::borrowed(cells, axes).begin(), [&](float length) {
        const auto count = static_cast<std::uint32_t>(std::fmin(std::fmax(std::round(length / cell), 1.0F), most));
        return *std::ranges::find_if(std::views::iota(count, 2U * count + 1U), halves);
    });
}

extern "C" auto simulation_domain_field(const simulation_domain* domain, const uint32_t* cells) noexcept -> field_picture {
    field_picture volume{
        .picture = {.content = field_picture_content_data, .form = field_picture_form_volume},
        .place = {.basis = field_basis_site, .origin = domain->origin},
        .extent = domain->size,
        .unit = parameter_unit_one,
        .scale = 1.0F,
        .lanes = 1U
    };
    std::ranges::transform(std::views::zip(std::span{domain->lower}, std::span{domain->upper}, data::outcomes::borrowed(cells, axes)), std::begin(volume.sides), [](const auto& axis) static {
        const auto& [lower, upper, count] = axis;
        const bool held = count == 1U || (lower == simulation_side_closed && upper == simulation_side_closed);
        return lower == simulation_side_periodic ? metal_wrap_mode_code_periodic : held ? metal_wrap_mode_code_clamp : metal_wrap_mode_code_black;
    });
    return volume;
}

}
