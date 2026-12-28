#pragma once

#include <atomic>
#include <cstdint>
#include <memory>

namespace rhino::events {

// --- [TYPES] ---------------------------------------------------------------------------

struct Document_changes {
    std::atomic<std::uint64_t> shapes{};
    std::atomic<std::uint64_t> looks{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto watch_documents() -> std::shared_ptr<const Document_changes>;

}
