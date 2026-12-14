#pragma once

#include <benchmark/counter.h>
#include <benchmark/managers.h>
#include <benchmark/reporter.h>
#include <benchmark/state.h>

#include <cstdint>
#include <optional>
#include <vector>

#include "bench/interposer.h"

namespace rasm::bench {

// --- [SERVICES] ------------------------------------------------------------------------

class Allocation_tracker final : public benchmark::MemoryManager, public benchmark::JSONReporter {
public:
    Allocation_tracker();
    Allocation_tracker(Allocation_tracker&&) = delete;
    auto operator=(Allocation_tracker&&) -> Allocation_tracker& = delete;
    ~Allocation_tracker() override;

    static auto run(int argc, char** argv) -> int;
    static auto current() noexcept -> std::optional<Allocation_tracker&>;
    static auto associate(benchmark::State& state) -> void;

    auto Start() noexcept -> void override;
    auto Stop(Result& result) -> void override;
    auto ReportRuns(const std::vector<Run>& runs) -> void override;

    auto begin_timed_window() noexcept -> void;
    auto pause_timed_window() noexcept -> void;
    auto resume_timed_window() noexcept -> void;

private:
    static inline thread_local Allocation_tracker* installed{};
    bool measuring_{};
    bool recording_{};
    rasm_bench_allocation_counts counts_{};
    std::optional<std::int64_t> baseline_{};
    std::int64_t retained_{};
    std::vector<benchmark::UserCounters> passes_{};
};

}
