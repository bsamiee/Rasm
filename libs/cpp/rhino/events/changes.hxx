#pragma once

#include <atomic>
#include <cstdint>
#include <expected>
#include <functional>

#include "rhino/errors.hxx"

namespace rhino::events {

// --- [TYPES] ---------------------------------------------------------------------------

struct Document_changes {
    std::atomic<std::uint64_t> shapes{};
    std::atomic<std::uint64_t> looks{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto watch_documents() -> std::expected<std::reference_wrapper<const Document_changes>, values::Rhino_error>;

}
