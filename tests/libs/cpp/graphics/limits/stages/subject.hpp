#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <span>
#include <string_view>

namespace limits {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Scalar : std::uint8_t { float32, uint32, int32, uint16, uint8 };

struct Control {
    std::string_view path;
    std::size_t offset;
    Scalar scalar;
    std::size_t lanes;
    double least;
    double most;
};

struct Property {
    std::string_view name;
    std::size_t first;
    std::size_t lanes;
    double least;
    double most;
};

struct Preset {
    std::string_view name;
    std::span<const double> values;
};

struct Site {
    std::string_view name;
    std::array<float, 3> at;
    float texel;
};

struct Subject {
    std::string_view name;
    std::size_t size;
    std::span<const Control> controls;
    std::span<const Preset> presets;
    void (*form)(std::span<const std::byte> record, const Site& site, std::span<float> texel);
};

// --- [TABLES] --------------------------------------------------------------------------

auto subjects() -> std::span<const Subject>;

auto properties() -> std::span<const Property>;

auto texel_lanes() -> std::size_t;

}
