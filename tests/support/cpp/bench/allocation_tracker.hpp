#pragma once

#include <benchmark/managers.h>

#include <cstddef>
#include <cstdint>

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

    auto begin_timed_window() noexcept -> void;
    auto end_timed_window() noexcept -> void;

private:
    std::uint64_t alloc_count_{0U};
    std::uint64_t alloc_bytes_{0U};
    std::uint64_t free_bytes_{0U};
    std::uint64_t peak_live_bytes_{0U};
#ifdef __APPLE__
    std::size_t start_bytes_{0U};
    std::size_t end_bytes_{0U};
#endif
    std::uint64_t flags_{0U};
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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto begin_allocation_window() noexcept -> void;
auto end_allocation_window() noexcept -> void;

}
