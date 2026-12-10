#pragma once

#include <benchmark/managers.h>

#ifdef __APPLE__
#include <cstddef>
#endif

namespace rasm::bench {

// --- [SERVICES] ------------------------------------------------------------------------

class Allocation_tracker final : public benchmark::MemoryManager {
public:
    auto Start() -> void override;
    auto Stop(Result& result) -> void override;

private:
#ifdef __APPLE__
    std::size_t start_blocks_{0U};
    std::size_t start_bytes_{0U};
    std::size_t start_allocated_{0U};
#endif
};

class Allocation_scope final {
public:
    Allocation_scope() noexcept;

    Allocation_scope(const Allocation_scope&) = delete;
    Allocation_scope(Allocation_scope&&) = delete;
    auto operator=(const Allocation_scope&) -> Allocation_scope& = delete;
    auto operator=(Allocation_scope&&) -> Allocation_scope& = delete;

    ~Allocation_scope() noexcept;

private:
    Allocation_tracker tracker_{};
};

}
