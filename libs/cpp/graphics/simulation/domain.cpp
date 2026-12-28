#include "domain.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <ranges>
#include <span>
#include <string>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

namespace graphics::simulation {

namespace {

using scheduling::each_row;
using scheduling::every;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto axes = 3UZ;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto halves(std::uint32_t count) -> bool {
    constexpr auto odd_parts = 3U * 5U;
    const auto odd = count >> static_cast<std::uint32_t>(std::countr_zero(count));
    return count == 1U || (count % 2U == 0U && odd < odd_parts && odd_parts % odd == 0U);
}

}

auto spacing_of(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) -> std::array<float, 3> {
    auto spacing = dimensions(domain);
    std::ranges::transform(spacing, cells, spacing.begin(), [](float size, std::uint32_t count) static { return size / static_cast<float>(count); });
    return spacing;
}

auto narrowest(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) -> float {
    return std::ranges::min(
        std::views::zip_transform([](float side, std::uint32_t count) static { return count > 1U ? side : std::numeric_limits<float>::infinity(); }, spacing_of(domain, cells), cells));
}

auto bounded(const simulation_domain& domain) -> std::expected<void, scheduling_refusal> {
    return each_row(std::views::zip(dimensions(domain), domain.lower, domain.upper), [](const auto& axis, std::uint32_t row) static {
        const auto& [size, lower, upper] = axis;
        const bool joined = upper == simulation_side_periodic;
        return every(within("domain.size", size, scheduling::least_normal, scheduling::greatest_finite, row),
            within("domain.upper", upper, +simulation_side_closed, +simulation_side_periodic, row),
            within("domain.lower", lower, joined ? +simulation_side_periodic : +simulation_side_closed, joined ? +simulation_side_periodic : +simulation_side_open, row));
    });
}

auto bounded(const simulation_domain& domain, std::span<const std::uint32_t, 3> cells) -> std::expected<void, scheduling_refusal> {
    return bounded(domain).and_then([&] { return each_row(cells, [](std::uint32_t count, std::uint32_t row) static { return within("cells", count, 1U, +simulation_most_side, row); }); });
}

auto field_of(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, const Quantity& quantity, double time) -> field_picture {
    field_picture volume{
        .picture = {.content = field_picture_content_data, .form = field_picture_form_volume},
        .place = {.basis = field_basis_site, .origin = domain.origin},
        .extent = domain.size,
        .unit = quantity.unit,
        .scale = quantity.scale,
        .offset = quantity.offset,
        .first = quantity.first,
        .lanes = quantity.lanes,
        .weight = quantity.weight,
        .staggered = quantity.staggered,
        .time = static_cast<float>(time)
    };
    std::ranges::transform(std::views::zip(domain.lower, domain.upper, cells), std::begin(volume.sides), [](const auto& axis) static {
        const auto& [lower, upper, count] = axis;
        const bool held = count == 1U || (lower == simulation_side_closed && upper == simulation_side_closed);
        return lower == simulation_side_periodic ? shading_texture_wrap_periodic : held ? shading_texture_wrap_clamp : shading_texture_wrap_transparent_black;
    });
    return volume;
}

auto run(scheduling::Plan& plan,
    const std::string& function,
    const std::array<std::uint32_t, 3>& cells,
    const std::vector<scheduling::Resource>& targets,
    const scheduling::Reads& reads,
    double weight,
    scheduling_access access) -> void {
    plan.update({.function = function.c_str(), .grid = {cells[0], cells[1], cells[2]}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(weight)}, targets, reads, access);
}

extern "C" auto simulation_domain_cells_read(const simulation_domain* domain, float cell, uint32_t* cells) noexcept -> void {
    constexpr auto most = static_cast<float>(simulation_most_side + 1);
    std::ranges::transform(dimensions(*domain), data::outcomes::borrowed(cells, axes).begin(), [&](float length) {
        const auto count = static_cast<std::uint32_t>(std::fmin(std::fmax(std::round(length / cell), 1.0F), most));
        return *std::ranges::find_if(std::views::iota(count, 2U * count + 1U), halves);
    });
}

}
