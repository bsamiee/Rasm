#include "bytes.hxx"

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <span>

namespace graphics::emulation {

namespace {

struct Allocations {
    mutable std::atomic<std::uint64_t> total{};
};

constinit const Allocations allocations{};

}

Bytes::Bytes(std::size_t size)
    : bytes_(std::max(size, 1UZ)), size_{size} {
    allocations.total.fetch_add(size_, std::memory_order_relaxed);
}

Bytes::~Bytes() { allocations.total.fetch_sub(size_, std::memory_order_relaxed); }

auto Bytes::view() const [[clang::lifetimebound]] -> std::span<std::byte> { return std::span{bytes_}.first(size_); }

auto Bytes::held() -> std::uint64_t { return allocations.total.load(std::memory_order_relaxed); }

}
