#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <numeric>
#include <span>
#include <vector>

namespace graphics::emulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct alignas(64) Block {
    std::array<std::byte, 64> bytes;

    static auto count(std::size_t size) -> std::size_t { return 1UZ + std::saturating_sub(size, 1UZ) / sizeof(Block); }
};

class Bytes {
public:
    explicit Bytes(std::size_t size);

    Bytes(Bytes&&) = delete;

    ~Bytes();

    auto view() const [[clang::lifetimebound]] -> std::span<std::byte>;

    static auto held() -> std::uint64_t;

private:
    mutable std::vector<Block> bytes_;
    std::size_t size_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto available_memory() -> std::uint64_t;

}
