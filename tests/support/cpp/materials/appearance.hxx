#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <optional>
#include <span>
#include <utility>
#include <vector>

namespace test::appearance {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::size_t levels = 9U;
inline constexpr std::array texel_scales{-12, -9};
inline constexpr int finest = -10;
inline constexpr std::size_t octaves = 10U;
inline constexpr float unmeasured = std::numeric_limits<float>::quiet_NaN();

// --- [TYPES] ---------------------------------------------------------------------------

struct Window {
    int texel;
    float resolved{};
    std::size_t side;
    std::vector<std::array<float, 4>> color;
    std::vector<float> height;
};

struct Octave {
    float lightness{unmeasured};
    float green{unmeasured};
    float blue{unmeasured};
    float roughness{unmeasured};
    float slope{unmeasured};
    float sparsity{unmeasured};
    float asymmetry{unmeasured};
    float persistence{unmeasured};
    std::array<float, 2> axis{unmeasured, unmeasured};
    std::array<float, 2> cross{unmeasured, unmeasured};
    float relief_sparsity{unmeasured};
    float relief_asymmetry{unmeasured};
    float gloss_agreement{unmeasured};
    float relief_agreement{unmeasured};
    float repetition{unmeasured};
};

struct Appearance {
    std::array<std::array<float, levels>, 4> levels_of{};
    std::array<Octave, octaves> octave{};
    float roughness_from_color{unmeasured};
    float height_from_color{unmeasured};
    float metric{1.0F};
};

enum class Measure : std::uint8_t { color, gloss, contrast, sheen, edges, direction, relief, form, agreement, repetition, independence };

struct Differences : std::array<float, std::to_underlying(Measure::independence) + 1U> {
    auto distance() const -> float;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto measured(std::span<const Window> windows) -> Appearance;

auto trusted(const Appearance& look, std::optional<const Appearance&> shine) -> Appearance;

auto differences(const Appearance& reference, const Appearance& made) -> Differences;

}
