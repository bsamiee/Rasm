#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#include "selection.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Chain {
    std::vector<std::byte> bytes;
    std::uint32_t pictures;

    static auto of(const void* _Nullable fields) -> Chain;

    auto handles(scheduling::Plan& plan, std::uint32_t first_role, std::size_t record, std::size_t start) const -> std::vector<scheduling::Handle>;
};

}

#pragma clang assume_nonnull end
