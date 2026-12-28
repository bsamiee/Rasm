#include "formats.hpp"

#include <algorithm>
#include <array>

namespace graphics::emulation {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Format {
    std::uint32_t number;
    Texel_layout layout;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto formats = std::to_array<Format>(
    {{.number = 125U, .layout = {.scalar = Image_scalar::float32, .lanes = 4U}},
        {.number = 122U, .layout = {.scalar = Image_scalar::float32, .lanes = 3U}},
        {.number = 105U, .layout = {.scalar = Image_scalar::float32, .lanes = 2U}},
        {.number = 55U, .layout = {.scalar = Image_scalar::float32, .lanes = 1U}},
        {.number = 115U, .layout = {.scalar = Image_scalar::float16, .lanes = 4U}},
        {.number = 99U, .layout = {.scalar = Image_scalar::float16, .lanes = 3U}},
        {.number = 65U, .layout = {.scalar = Image_scalar::float16, .lanes = 2U}},
        {.number = 25U, .layout = {.scalar = Image_scalar::float16, .lanes = 1U}},
        {.number = 123U, .layout = {.scalar = Image_scalar::uint32, .lanes = 4U}},
        {.number = 120U, .layout = {.scalar = Image_scalar::uint32, .lanes = 3U}},
        {.number = 103U, .layout = {.scalar = Image_scalar::uint32, .lanes = 2U}},
        {.number = 53U, .layout = {.scalar = Image_scalar::uint32, .lanes = 1U}},
        {.number = 124U, .layout = {.scalar = Image_scalar::int32, .lanes = 4U}},
        {.number = 121U, .layout = {.scalar = Image_scalar::int32, .lanes = 3U}},
        {.number = 104U, .layout = {.scalar = Image_scalar::int32, .lanes = 2U}},
        {.number = 54U, .layout = {.scalar = Image_scalar::int32, .lanes = 1U}},
        {.number = 113U, .layout = {.scalar = Image_scalar::uint16, .lanes = 4U}},
        {.number = 97U, .layout = {.scalar = Image_scalar::uint16, .lanes = 3U}},
        {.number = 63U, .layout = {.scalar = Image_scalar::uint16, .lanes = 2U}},
        {.number = 23U, .layout = {.scalar = Image_scalar::uint16, .lanes = 1U}},
        {.number = 114U, .layout = {.scalar = Image_scalar::int16, .lanes = 4U}},
        {.number = 98U, .layout = {.scalar = Image_scalar::int16, .lanes = 3U}},
        {.number = 64U, .layout = {.scalar = Image_scalar::int16, .lanes = 2U}},
        {.number = 24U, .layout = {.scalar = Image_scalar::int16, .lanes = 1U}},
        {.number = 73U, .layout = {.scalar = Image_scalar::uint8, .lanes = 4U}},
        {.number = 47U, .layout = {.scalar = Image_scalar::uint8, .lanes = 3U}},
        {.number = 33U, .layout = {.scalar = Image_scalar::uint8, .lanes = 2U}},
        {.number = 13U, .layout = {.scalar = Image_scalar::uint8, .lanes = 1U}},
        {.number = 74U, .layout = {.scalar = Image_scalar::int8, .lanes = 4U}},
        {.number = 48U, .layout = {.scalar = Image_scalar::int8, .lanes = 3U}},
        {.number = 34U, .layout = {.scalar = Image_scalar::int8, .lanes = 2U}},
        {.number = 14U, .layout = {.scalar = Image_scalar::int8, .lanes = 1U}},
        {.number = 110U, .layout = {.scalar = Image_scalar::unorm16, .lanes = 4U}},
        {.number = 95U, .layout = {.scalar = Image_scalar::unorm16, .lanes = 3U}},
        {.number = 60U, .layout = {.scalar = Image_scalar::unorm16, .lanes = 2U}},
        {.number = 20U, .layout = {.scalar = Image_scalar::unorm16, .lanes = 1U}},
        {.number = 70U, .layout = {.scalar = Image_scalar::unorm8, .lanes = 4U}},
        {.number = 45U, .layout = {.scalar = Image_scalar::unorm8, .lanes = 3U}},
        {.number = 30U, .layout = {.scalar = Image_scalar::unorm8, .lanes = 2U}},
        {.number = 10U, .layout = {.scalar = Image_scalar::unorm8, .lanes = 1U}},
        {.number = 0U, .layout = {.scalar = Image_scalar::float32, .lanes = 4U}},
        {.number = 92U, .layout = {.scalar = Image_scalar::float16, .lanes = 4U}},
        {.number = 252U, .layout = {.scalar = Image_scalar::float32, .lanes = 1U}}});

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto layout_of(std::uint32_t format) -> std::optional<Texel_layout> {
    const auto* const found = std::ranges::find(formats, format, &Format::number);
    return found != formats.end() ? std::optional{found->layout} : std::nullopt;
}

auto format_of(const Texel_layout& layout) -> std::uint32_t {
    const auto* const found = std::ranges::find(formats, layout, &Format::layout);
    return found != formats.end() ? found->number : 0U;
}

}
