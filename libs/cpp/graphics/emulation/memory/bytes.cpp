#include "bytes.hpp"

#include <algorithm>
#include <atomic>
#include <new>

namespace graphics::emulation {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constinit std::atomic<std::uint64_t> held_bytes{0U};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto zeroed(std::size_t size) -> std::byte* {
    void* const made = std::calloc(std::max(size, 1UZ), 1U);
    return made != nullptr ? static_cast<std::byte*>(made) : throw std::bad_alloc{};
}

}

// --- [LIFETIME] ------------------------------------------------------------------------

Bytes::Bytes(std::size_t size)
    : first_{zeroed(size)}, size_{size} {
    held_bytes.fetch_add(size_, std::memory_order_relaxed);
}

Bytes::~Bytes() { held_bytes.fetch_sub(size_, std::memory_order_relaxed); }

auto Bytes::held() -> std::uint64_t { return held_bytes.load(std::memory_order_relaxed); }

}
