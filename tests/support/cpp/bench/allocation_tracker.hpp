#pragma once

#include <benchmark/managers.h>

#ifdef __APPLE__
#include <cstddef>
#endif

namespace rasm::bench {

// --- [SERVICES] ------------------------------------------------------------------------

class Allocation_tracker final : public benchmark::MemoryManager {
public:
    Allocation_tracker() noexcept = default;

    Allocation_tracker(const Allocation_tracker&) = delete;
    Allocation_tracker(Allocation_tracker&&) = delete;
    auto operator=(const Allocation_tracker&) -> Allocation_tracker& = delete;
    auto operator=(Allocation_tracker&&) -> Allocation_tracker& = delete;

    ~Allocation_tracker() noexcept override;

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
