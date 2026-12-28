#pragma once

#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <mutex>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "catalog.hpp"
#include "graphics/shading/fields/repeats.h"
#include "library.h"
#include "spacings.h"
#include "stated_steps.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Nudged_number {
    std::string place;
    const material_parameter* parameter;
    Address at;
    float stated;
    float nudged;
};

struct Pattern_record {
    std::string kernel;
    std::string place;
    std::size_t node;
    Address at;
    std::vector<Nudged_number> numbers;

    auto variants() const -> std::size_t { return numbers.size() + 1U; }

    auto written(Record_bytes made, std::size_t variant) const -> Record_bytes;
};

struct Spacing_rows {
    std::vector<Pattern_record> records{};
    std::deque<std::vector<material_spacing_control>> controls{};
    std::vector<material_spacing> rows{};
};

struct Kept_spacings {
    std::mutex guard{};
    std::optional<Spacing_rows> rows{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pattern_records(const Graph& graph, const Catalog& catalog, const std::function<bool(std::string_view)>& published) -> std::vector<Pattern_record>;

auto spacing_rows(std::vector<Pattern_record> records, std::span<const std::span<const Pattern_steps>> measured) -> Spacing_rows;

}

#pragma clang assume_nonnull end
