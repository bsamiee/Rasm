#pragma once

#include <string>
#include <vector>

#include "catalog.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Part {
    const Definition* definition;
    Address at;
    std::string place;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto parts_of(const Definition& definition, const Record_bytes& record, const Address& at, const std::string& place) -> std::vector<Part>;

}

#pragma clang assume_nonnull end
