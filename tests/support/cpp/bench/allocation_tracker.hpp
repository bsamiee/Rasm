#pragma once

#include <benchmark/managers.h>

#include <cstddef>
#include <cstdint>
#include <optional>

namespace rasm::bench {

// --- [SERVICES] ------------------------------------------------------------------------

class Allocation_tracker final : public benchmark::MemoryManager {
public:
    Allocation_tracker() noexcept;

    Allocation_tracker(Allocation_tracker&&) = delete;
    auto operator=(Allocation_tracker&&) -> Allocation_tracker& = delete;
    ~Allocation_tracker() noexcept override;

    auto Start() noexcept -> void override;
    auto Stop(Result& result) noexcept -> void override;

    static auto current() noexcept -> std::optional<Allocation_tracker&>;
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

    inline static thread_local Allocation_tracker* active_{};
    Counts counts_{};
    std::optional<std::size_t> heap_at_restart_{};
    Window window_{Window::idle};
};

}
