#pragma once

#include <benchmark/managers.h>

#include <cstddef>
#include <cstdint>
#include <optional>

namespace rasm::bench {

// --- [SERVICES] ------------------------------------------------------------------------

class Allocation_tracker final : public benchmark::MemoryManager {
public:
    Allocation_tracker() noexcept = default;

    Allocation_tracker(Allocation_tracker&&) = delete;
    auto operator=(Allocation_tracker&&) -> Allocation_tracker& = delete;

    auto Start() -> void override;
    auto Stop(Result& result) -> void override;

    auto begin_timed_window() noexcept -> void;
    auto pause_timed_window() noexcept -> void;
    auto resume_timed_window() noexcept -> void;
    auto end_timed_window() noexcept -> void;

private:
    enum class Window : std::uint8_t {
        idle,
        recording,
        paused,
        captured,
    };

    struct Counts {
        std::uint64_t allocs;
        std::uint64_t allocated_bytes;
        std::uint64_t freed_bytes;
        std::uint64_t peak_bytes;
        std::int64_t heap_growth;
    };

    auto restart() noexcept -> void;
    auto capture() noexcept -> void;

    Counts counts_{};
    std::optional<std::size_t> heap_at_restart_{};
    Window window_{Window::idle};
};

class Allocation_scope final {
public:
    Allocation_scope() noexcept;

    Allocation_scope(Allocation_scope&&) = delete;
    auto operator=(Allocation_scope&&) -> Allocation_scope& = delete;

    ~Allocation_scope() noexcept;

private:
    mutable Allocation_tracker tracker_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto begin_allocation_window() noexcept -> void;
auto pause_allocation_window() noexcept -> void;
auto resume_allocation_window() noexcept -> void;
auto end_allocation_window() noexcept -> void;

}
