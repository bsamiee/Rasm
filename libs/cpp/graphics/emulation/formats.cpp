#include "formats.hxx"

#include <algorithm>
#include <array>
#include <cstdint>
#include <iterator>
#include <optional>

#include "data/outcomes/lookup.hxx"

#include "image.hxx"

namespace graphics::emulation {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Formats {
    Image_scalar scalar;
    std::array<std::uint32_t, 4> numbers;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array formats{
    Formats{.scalar = Image_scalar::float32, .numbers = {55U, 105U, 122U, 125U}},
    Formats{.scalar = Image_scalar::float16, .numbers = {25U, 65U, 99U, 115U}},
    Formats{.scalar = Image_scalar::uint32, .numbers = {53U, 103U, 120U, 123U}},
    Formats{.scalar = Image_scalar::int32, .numbers = {54U, 104U, 121U, 124U}},
    Formats{.scalar = Image_scalar::uint16, .numbers = {23U, 63U, 97U, 113U}},
    Formats{.scalar = Image_scalar::int16, .numbers = {24U, 64U, 98U, 114U}},
    Formats{.scalar = Image_scalar::uint8, .numbers = {13U, 33U, 47U, 73U}},
    Formats{.scalar = Image_scalar::int8, .numbers = {14U, 34U, 48U, 74U}},
    Formats{.scalar = Image_scalar::unorm16, .numbers = {20U, 60U, 95U, 110U}},
    Formats{.scalar = Image_scalar::unorm8, .numbers = {10U, 30U, 45U, 70U}}
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto layout_of(std::uint32_t format) -> std::optional<Texel_layout> {
    const auto number = format == 92U ? 115U : format == 252U ? 55U : format;
    return data::outcomes::find(formats, [number](const Formats& row) { return std::ranges::contains(row.numbers, number); }).transform([number](const Formats& row) {
        return Texel_layout{.scalar = row.scalar, .lanes = 1U + static_cast<std::uint32_t>(std::ranges::distance(row.numbers.begin(), std::ranges::find(row.numbers, number)))};
    });
}

auto format_of(const Texel_layout& layout) -> std::uint32_t {
    const auto read = [&](const Formats& row) { return layout.lanes > 0U && layout.lanes <= row.numbers.size() ? row.numbers[layout.lanes - 1U] : 0U; };
    return data::outcomes::find(formats, layout.scalar, &Formats::scalar).transform(read).value_or(0U);
}

}
