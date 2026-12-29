#include "bytes.hxx"

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <span>

#include "data/outcomes/borrowed.hxx"

namespace graphics::emulation {

namespace {

auto held_bytes() -> std::atomic<std::uint64_t>& {
    static constinit std::atomic<std::uint64_t> total{0U};
    return total;
}

}

Bytes::Bytes(std::size_t size)
    : first_{std::make_unique<std::byte[]>(std::max(size, 1UZ))}, size_{size} {
    held_bytes().fetch_add(size_, std::memory_order_relaxed);
}

Bytes::~Bytes() { held_bytes().fetch_sub(size_, std::memory_order_relaxed); }

auto Bytes::view() const [[clang::lifetimebound]] -> std::span<std::byte> { return data::outcomes::borrowed(first_.get(), size_); }

auto Bytes::held() -> std::uint64_t { return held_bytes().load(std::memory_order_relaxed); }

}
