#include "bytes.hxx"

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <span>

namespace graphics::emulation {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Allocations {
    mutable std::atomic<std::uint64_t> total{};
};

// --- [VALUES] --------------------------------------------------------------------------

constinit const Allocations allocations{};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

Bytes::Bytes(std::size_t size)
    : bytes_(Block::count(size)), size_{size} {
    allocations.total.fetch_add(size_, std::memory_order_relaxed);
}

Bytes::~Bytes() { allocations.total.fetch_sub(size_, std::memory_order_relaxed); }

auto Bytes::view() const [[clang::lifetimebound]] -> std::span<std::byte> { return std::as_writable_bytes(std::span{bytes_}).first(size_); }

auto Bytes::held() -> std::uint64_t { return allocations.total.load(std::memory_order_relaxed); }

}
