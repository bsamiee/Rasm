#pragma once

#include <cstddef>
#include <cstdint>
#include <span>
#include <vector>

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
    mutable std::vector<std::byte> bytes_;
    std::size_t size_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto available_memory() -> std::uint64_t;

}
