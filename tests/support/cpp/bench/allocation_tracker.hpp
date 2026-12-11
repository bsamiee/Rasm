#pragma once

#include <benchmark/managers.h>

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>

namespace rasm::bench {

// --- [SERVICES] ------------------------------------------------------------------------

class Allocation_tracker final : public benchmark::MemoryManager {
public:
    Allocation_tracker() noexcept = default;

    Allocation_tracker(Allocation_tracker&&) = delete;
    auto operator=(Allocation_tracker&&) -> Allocation_tracker& = delete;

    ~Allocation_tracker() noexcept override;

    auto Start() -> void override;
    auto Stop(Result& result) -> void override;

    static auto current() noexcept -> std::optional<std::reference_wrapper<Allocation_tracker>>;

    auto begin_timed_window() noexcept -> void;
    auto pause_timed_window() noexcept -> void;
    auto resume_timed_window() noexcept -> void;
    auto end_timed_window() noexcept -> void;

private:
    enum class Window_state : std::uint8_t {
        idle,
        running,
        window_active,
        window_paused,
        window_captured,
    };

    auto capture_segment() noexcept -> void;
    auto start_segment() noexcept -> void;
    auto reset_counts() noexcept -> void;

    std::uint64_t alloc_count_{0U};
    std::uint64_t alloc_bytes_{0U};
    std::uint64_t free_bytes_{0U};
    std::uint64_t peak_live_bytes_{0U};
#ifdef __APPLE__
    std::size_t segment_start_bytes_{0U};
    std::int64_t net_zone_delta_{0};
#endif
    Window_state state_{Window_state::idle};

    static std::atomic<Allocation_tracker*> active_tracker;
};

class Allocation_scope final {
public:
    Allocation_scope() noexcept;

    Allocation_scope(Allocation_scope&&) = delete;
    auto operator=(Allocation_scope&&) -> Allocation_scope& = delete;

    ~Allocation_scope() noexcept;

private:
    Allocation_tracker tracker_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto begin_allocation_window() noexcept -> void;
auto pause_allocation_window() noexcept -> void;
auto resume_allocation_window() noexcept -> void;
auto end_allocation_window() noexcept -> void;

}
