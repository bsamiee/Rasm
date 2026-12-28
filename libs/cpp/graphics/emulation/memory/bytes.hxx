#pragma once

#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <memory>
#include <span>
#include <utility>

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
    std::unique_ptr<std::byte, std::constant_wrapper<std::free>> first_;
    std::size_t size_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto available_memory() -> std::uint64_t;

}
