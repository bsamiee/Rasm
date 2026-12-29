#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <span>

namespace graphics::emulation {

// --- [TYPES] ---------------------------------------------------------------------------

class Bytes {
public:
    explicit Bytes(std::size_t size);

    Bytes(Bytes&&) = delete;

    ~Bytes();

    auto view() const [[clang::lifetimebound]] -> std::span<std::byte>;

    static auto held() -> std::uint64_t;

private:
    static inline constinit std::atomic<std::uint64_t> held_bytes{0U};
    std::unique_ptr<std::byte[]> first_;
    std::size_t size_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto available_memory() -> std::uint64_t;

}
