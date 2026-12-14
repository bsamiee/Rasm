#include "bench/allocation_tracker.hpp"

#include <benchmark/benchmark_api.h>

#ifdef __APPLE__
#include <malloc/malloc.h>
#endif
#ifndef _WIN32
#include <dlfcn.h>
#endif

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <cstdlib>
#include <filesystem>
#include <format>
#include <optional>
#include <ranges>
#include <string>
#include <string_view>
#include <utility>

#include "bench/interposer.h"
#include "bench/runner.hpp"

namespace rasm::bench {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto pass_key = "memory_pass";
constexpr std::array event_names{"lock_contention", "objc_retain", "objc_release", "objc_autorelease", "objc_msg_send"};
static_assert(event_names.size() == rasm_bench_event_count);

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto metric(std::uint64_t bytes) noexcept -> std::int64_t {
    return static_cast<std::int64_t>(std::ranges::min(bytes, static_cast<std::uint64_t>(benchmark::MemoryManager::TombstoneValue - 1)));
}

auto heap_in_use() noexcept -> std::optional<std::int64_t> {
#ifdef __APPLE__
    malloc_statistics_t stats{};
    malloc_zone_statistics(nullptr, &stats);
    return metric(stats.size_in_use);
#else
    return std::nullopt;
#endif
}

auto site_of(const void* caller) -> std::string {
    const auto pc = std::bit_cast<std::uintptr_t>(caller);
#ifndef _WIN32
    Dl_info info{};
    const bool resolved = caller != nullptr && dladdr(caller, &info) != 0 && info.dli_fname != nullptr;
    const auto image = resolved ? std::optional{info} : std::nullopt;
    return image
        .transform([pc](const Dl_info& found) { return std::format("{}+{:#x}", std::filesystem::path{found.dli_fname}.filename().string(), pc - std::bit_cast<std::uintptr_t>(found.dli_fbase)); })
        .value_or(caller == nullptr ? "overflow" : std::format("{:#x}", pc));
#else
    return std::format("{:#x}", pc);
#endif
}

}

// --- [SERVICES] ------------------------------------------------------------------------

Allocation_tracker::Allocation_tracker() {
#if !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)
    installed = this;
    benchmark::RegisterMemoryManager(this);
#endif
}

Allocation_tracker::~Allocation_tracker() {
    benchmark::RegisterMemoryManager(nullptr);
    installed = nullptr;
}

auto Allocation_tracker::current() noexcept -> std::optional<Allocation_tracker&> {
    return installed != nullptr && installed->measuring_ ? std::optional<Allocation_tracker&>{*installed} : std::nullopt;
}

auto Allocation_tracker::associate(benchmark::State& state) -> void {
    const auto pass = installed != nullptr && !installed->measuring_ && state.thread_index() == 0 ? std::optional{installed->passes_.size()} : std::nullopt;
    std::ranges::for_each(pass, [&](auto index) { state.counters.emplace(pass_key, static_cast<double>(index)); });
}

auto Allocation_tracker::Start() noexcept -> void {
    measuring_ = true;
    counts_ = {};
    retained_ = 0;
}

auto Allocation_tracker::begin_timed_window() noexcept -> void {
    baseline_ = heap_in_use();
    recording_ = true;
    rasm_bench_alloc_begin();
}

auto Allocation_tracker::pause_timed_window() noexcept -> void {
    const auto captured = std::exchange(recording_, false) ? std::optional{rasm_bench_alloc_end()} : std::nullopt;
    std::ranges::for_each(captured, [this](const auto& counts) {
        counts_ = counts;
        retained_ += heap_in_use().and_then([this](auto now) { return baseline_.transform([now](auto start) { return now - start; }); }).value_or(0);
    });
}

auto Allocation_tracker::resume_timed_window() noexcept -> void {
    baseline_ = heap_in_use();
    recording_ = true;
    rasm_bench_alloc_resume();
}

auto Allocation_tracker::Stop(Result& result) -> void {
    pause_timed_window();
    measuring_ = false;
    result.num_allocs = metric(counts_.alloc_count);
    result.total_allocated_bytes = metric(counts_.alloc_bytes);
    result.max_bytes_used = metric(counts_.peak_live_bytes);
    result.net_heap_growth = baseline_ ? retained_ : result.total_allocated_bytes - metric(counts_.free_bytes);
    auto& counters = passes_.emplace_back();
#ifdef __APPLE__
    constexpr auto available = event_names.size();
#elifdef __linux__
    constexpr auto available = 1U;
#else
    constexpr auto available = 0U;
#endif
    std::ranges::for_each(std::views::indices(available), [&](auto index) { counters.emplace(event_names[index], static_cast<double>(std::span{counts_.events}[index])); });
    rasm_bench_visit_sites(&counters, [](void* context, const void* caller, std::uint64_t count, std::uint64_t bytes) {
        auto& sites = *static_cast<benchmark::UserCounters*>(context);
        const auto site = site_of(caller);
        sites[std::format("alloc_count@{}", site)].value += static_cast<double>(count);
        sites[std::format("alloc_bytes@{}", site)].value += static_cast<double>(bytes);
    });
}

auto Allocation_tracker::ReportRuns(const std::vector<Run>& runs) -> void {
    const auto enrich = [this](Run run) {
        const auto pass = run.counters.extract(pass_key);
        const auto iterations = run.memory_result.memory_iterations;
        const auto selected = run.run_type == Run::RT_Iteration && iterations > 0 && !pass.empty() ? std::optional{static_cast<std::size_t>(pass.mapped().value)} : std::nullopt;
        std::ranges::for_each(selected, [&](auto index) {
            run.counters.emplace("measured_iterations", static_cast<double>(iterations));
            std::ranges::for_each(passes_.at(index), [&](const auto& item) { run.counters.emplace(item.first, item.second.value / static_cast<double>(iterations)); });
            passes_.at(index).clear();
        });
        return run;
    };
    JSONReporter::ReportRuns(runs | std::views::transform(enrich) | std::ranges::to<std::vector>());
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto Allocation_tracker::run(int argc, char** argv) -> int {
    const auto flags = std::views::counted(argv, argc) | std::views::transform([](const char* arg) { return std::string_view{arg}; });
    const bool json = std::ranges::any_of(flags, [](auto flag) { return flag.starts_with("--benchmark_out="); })
                      && std::ranges::none_of(flags, [](auto flag) { return flag.starts_with("--benchmark_out_format=") && flag != "--benchmark_out_format=json"; });
    Allocation_tracker tracker;
    register_benchmarks();
    benchmark::Initialize(&argc, argv);
    const bool accepted = !benchmark::ReportUnrecognizedArguments(argc, argv) && benchmark::RunSpecifiedBenchmarks(nullptr, json ? &tracker : nullptr) > 0U;
    benchmark::Shutdown();
    return accepted ? EXIT_SUCCESS : EXIT_FAILURE;
}

}
