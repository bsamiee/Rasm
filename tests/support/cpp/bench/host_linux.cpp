#include <benchmark/benchmark_api.h>
#include <linux/perf_event.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <functional>
#include <memory>
#include <optional>
#include <print>
#include <ranges>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

#include "counters.hpp"
#include "heap.hpp"
#include "host.hpp"

#pragma weak bench_heap_recorder

extern "C" auto open_event(long call, const perf_event_attr* attributes, int thread, int processor, int group, unsigned long flags) noexcept -> long __asm__("syscall");

namespace bench {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Hardware_event {
    perf_hw_id id;
    double Counters::* counter;
};

constexpr std::array hardware_events{
    Hardware_event{.id = PERF_COUNT_HW_INSTRUCTIONS, .counter = &Counters::instructions},
    Hardware_event{.id = PERF_COUNT_HW_CPU_CYCLES, .counter = &Counters::cycles},
    Hardware_event{.id = PERF_COUNT_HW_BRANCH_MISSES, .counter = &Counters::branch_misses},
    Hardware_event{.id = PERF_COUNT_HW_CACHE_MISSES, .counter = &Counters::cache_misses}
};

struct Group_counts {
    std::uint64_t events;
    std::uint64_t enabled;
    std::uint64_t running;
    std::array<std::uint64_t, hardware_events.size()> values;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto number_in(const std::filesystem::path& file) -> std::optional<std::uint64_t> {
    std::uint64_t value{};
    return std::ifstream{file} >> value ? std::optional{value} : std::nullopt;
}

class Thread_meter {
public:
    Thread_meter() {
        std::ranges::for_each(hardware_events, [this](const Hardware_event& event) {
            perf_event_attr attributes{};
            attributes.type = PERF_TYPE_HARDWARE;
            attributes.size = sizeof(attributes);
            attributes.config = event.id;
            attributes.read_format = std::uint64_t{PERF_FORMAT_GROUP} | std::uint64_t{PERF_FORMAT_TOTAL_TIME_ENABLED} | std::uint64_t{PERF_FORMAT_TOTAL_TIME_RUNNING};
            attributes.exclude_kernel = 1;
            attributes.exclude_hv = 1;
            const auto descriptor = static_cast<int>(open_event(SYS_perf_event_open, &attributes, 0, -1, events_.empty() ? -1 : events_.front().descriptor, PERF_FLAG_FD_CLOEXEC));
            events_.append_range(descriptor >= 0 ? std::optional{Event{.descriptor = descriptor, .counter = event.counter}} : std::nullopt);
        });
        std::error_code unlisted;
        packages_ =
            std::filesystem::directory_iterator{"/sys/class/powercap", unlisted}
            | std::views::transform([](const std::filesystem::directory_entry& zone) {
                  std::string name;
                  const bool package = std::ifstream{zone.path() / "name"} >> name && name.starts_with("package-");
                  const auto energy = zone.path() / "energy_uj";
                  const auto range = package ? number_in(zone.path() / "max_energy_range_uj") : std::nullopt;
                  return range.and_then([&](std::uint64_t wrap) { return number_in(energy).transform([&](std::uint64_t last) { return Package{.energy = energy, .range = wrap, .last = last}; }); });
              })
            | std::views::join
            | std::ranges::to<std::vector>();
    }

    Thread_meter(Thread_meter&&) = delete;
    auto operator=(Thread_meter&&) -> Thread_meter& = delete;

    ~Thread_meter() {
        std::ranges::for_each(events_, [](const Event& event) static noexcept { static_cast<void>(::close(event.descriptor)); });
    }

    auto sample() -> Counters {
        Group_counts group{};
        const bool counted = !events_.empty() && ::read(events_.front().descriptor, &group, sizeof(group)) > 0 && group.running != 0U;
        const double share = counted ? static_cast<double>(group.enabled) / static_cast<double>(group.running) : uncounted;
        auto counters = std::ranges::fold_left(std::views::zip(events_, group.values), Counters{}, [share](Counters held, const auto& read) {
            const auto& [event, value] = read;
            held.*event.counter = static_cast<double>(value) * share;
            return held;
        });
        const auto microjoules = std::ranges::fold_left(packages_, 0.0, [](double sum, Package& package) {
            const auto now = number_in(package.energy).value_or(package.last);
            package.spent += (now + package.range - std::exchange(package.last, now)) % package.range;
            return sum + static_cast<double>(package.spent);
        });
        counters.energy_nj = packages_.empty() ? uncounted : 1000.0 * microjoules;
        return counters;
    }

private:
    struct Event {
        int descriptor;
        double Counters::* counter;
    };

    struct Package {
        std::filesystem::path energy;
        std::uint64_t range;
        std::uint64_t last;
        std::uint64_t spent{};
    };

    std::vector<Event> events_{};
    std::vector<Package> packages_{};
};

auto describe_host() -> void {
#ifdef BENCH_HEAP_LIBRARY
    benchmark::AddCustomContext("counting_environment", R"({"LD_PRELOAD":"$ORIGIN/../)" BENCH_HEAP_LIBRARY R"("})");
#endif
    std::string paranoid{"absent"};
    std::ifstream{"/proc/sys/kernel/perf_event_paranoid"} >> paranoid;
    benchmark::AddCustomContext("perf_event_paranoid", paranoid);
}

}

auto thread_counters() -> std::function<Counters()> {
    return [meter = std::make_shared<Thread_meter>()] { return meter->sample(); };
}

auto process_memory() noexcept -> Counters {
    rusage usage{};
    const double peak = getrusage(RUSAGE_SELF, &usage) == 0 ? 1024.0 * static_cast<double>(usage.ru_maxrss) : uncounted;
    return {.footprint_bytes = peak, .resident_peak_bytes = peak};
}

auto reset_footprint() noexcept -> bool { return static_cast<bool>(std::ofstream{"/proc/self/clear_refs"} << '5' << std::flush); }

auto heap_recorder() noexcept -> std::optional<const Heap_recorder&> { return &bench_heap_recorder == nullptr ? std::nullopt : std::optional<const Heap_recorder&>{bench_heap_recorder}; }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return bench::run(std::views::counted(argv, argc), {.describe = bench::describe_host}, [](std::string_view message) static { std::println(stderr, "{}", message); });
}
