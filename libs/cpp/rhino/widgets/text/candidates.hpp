#pragma once

#include <array>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <span>
#include <tuple>
#include <vector>

#include "lettering.hpp"
#include "rhino/identities.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Rows;
struct View;

// --- [PLACEMENT]

enum class Verdict : std::uint8_t { pending, accepted, refused };

struct Option {
    Anchor anchor;
    double cost{};
};

struct Cover {
    ON_Line line;
    double weight;
};

struct Candidate {
    Anchor anchor{};
    std::vector<Option> options{};
    std::optional<ON_2dPoint> origin{};
    std::optional<std::uint32_t> chosen{};
    double most{std::numeric_limits<double>::infinity()};
    double depth{};
    double zoom{};
    std::uint32_t part{};
    std::uint32_t primitive{};
    std::uint32_t run{};
    std::int32_t priority{};
    Claim claim{};
    Verdict verdict{};
    bool stands{};
};

// --- [EVALUATIONS]

struct Label_slot {
    std::reference_wrapper<Candidate> candidate;
    rhino_handle list;
    std::optional<const Rows&> rows{};
};

struct Panel_footprint {
    ON_BoundingBox box;
    std::array<double, 4> corners;
    rhino_handle list;
    std::uint32_t part;

    auto overlaps(ON_BoundingBox other) const -> bool;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto claim_of = [](const Candidate& held) static noexcept { return std::tuple{held.claim, held.part, held.primitive}; };

constexpr auto candidate_key_of(const Candidate& held) noexcept -> Candidate_key { return {.claim = held.claim, .part = held.part, .primitive = held.primitive, .run = held.run}; }

auto resolve_candidates(std::span<Label_slot> board, std::span<const Cover> covers, std::span<const Panel_footprint> panels, const View& view) -> void;

}
