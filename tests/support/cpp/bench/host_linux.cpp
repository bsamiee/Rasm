#include <benchmark/benchmark_api.h>
#include <linux/perf_event.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <charconv>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <filesystem>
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

#include "counters.hxx"
#include "heap.hxx"
#include "host.hxx"

#pragma weak bench_heap_recorder

extern "C" auto open_event(long call, const perf_event_attr* attributes, int thread, int processor, int group, unsigned long flags) noexcept -> long __asm__("syscall");

namespace bench {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct File : std::unique_ptr<std::FILE, std::constant_wrapper<std::fclose>> {
    using unique_ptr::unique_ptr;

    explicit File(const std::filesystem::path& path)
        : unique_ptr{std::fopen(path.c_str(), "re")} {}

    auto text() const -> std::string {
        std::string held;
        held.resize_and_overwrite(64UZ, [this](char* into, std::size_t room) {
            const auto taken = *this == nullptr ? -1 : ::pread(::fileno(get()), into, room, 0);
            return static_cast<std::size_t>(std::max<ssize_t>(taken, 0));
        });
        return held;
    }

    auto number() const -> std::optional<std::int64_t> {
        const auto held = text();
        std::int64_t value{};
        return std::from_chars(std::to_address(held.begin()), std::to_address(held.end()), value).ec == std::errc{} ? std::optional{value} : std::nullopt;
    }
};

struct Hardware_event {
    perf_hw_id id;
    double Counters::* counter;

    auto opened() const -> int {
        const perf_event_attr attributes{
            .type = PERF_TYPE_HARDWARE,
            .size = sizeof(perf_event_attr),
            .config = id,
            .read_format = std::uint64_t{PERF_FORMAT_TOTAL_TIME_ENABLED} | std::uint64_t{PERF_FORMAT_TOTAL_TIME_RUNNING},
            .exclude_kernel = 1,
            .exclude_hv = 1
        };
        return static_cast<int>(open_event(SYS_perf_event_open, &attributes, 0, -1, -1, PERF_FLAG_FD_CLOEXEC));
    }
};

constexpr std::array hardware_events{
    Hardware_event{.id = PERF_COUNT_HW_INSTRUCTIONS, .counter = &Counters::instructions},
    Hardware_event{.id = PERF_COUNT_HW_CPU_CYCLES, .counter = &Counters::cycles},
    Hardware_event{.id = PERF_COUNT_HW_BRANCH_MISSES, .counter = &Counters::branch_misses},
    Hardware_event{.id = PERF_COUNT_HW_CACHE_MISSES, .counter = &Counters::cache_misses}
};

struct Package {
    File energy;
    std::int64_t range;
    std::int64_t last;
    std::int64_t spent{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto occurred(int event) -> double {
    struct Reading {
        std::uint64_t count;
        std::uint64_t enabled;
        std::uint64_t running;
    } reading{};

    const bool counted = event >= 0 && std::cmp_equal(::read(event, &reading, sizeof(reading)), sizeof(reading)) && reading.running != 0U;
    return counted ? static_cast<double>(reading.count) * static_cast<double>(reading.enabled) / static_cast<double>(reading.running) : uncounted;
}

auto packages() -> std::vector<Package> {
    std::error_code unlisted;
    return std::filesystem::directory_iterator{"/sys/class/powercap", unlisted}
           | std::views::transform([](const std::filesystem::directory_entry& zone) static {
                 const auto read = [&zone](std::string_view name) { return File{zone.path() / name}; };
                 const auto range = read("name").text().starts_with("package-") ? read("max_energy_range_uj").number() : std::nullopt;
                 return range.and_then([&](std::int64_t wrap) {
                     auto energy = read("energy_uj");
                     return energy.number().transform([&](std::int64_t last) { return Package{.energy = std::move(energy), .range = wrap, .last = last}; });
                 });
             })
           | std::views::join
           | std::views::as_rvalue
           | std::ranges::to<std::vector>();
}

auto spent(double held, Package& package) -> double {
    const auto now = package.energy.number().value_or(package.last);
    package.spent += (now + package.range - std::exchange(package.last, now)) % package.range;
    return held + 1000.0 * static_cast<double>(package.spent);
}

struct Meters {
    std::vector<Package> energy = packages();
    std::array<int, hardware_events.size()> events{};

    Meters() { std::ranges::transform(hardware_events, events.begin(), &Hardware_event::opened); }

    Meters(Meters&&) = delete;
    auto operator=(Meters&&) -> Meters& = delete;

    ~Meters() {
        std::ranges::for_each(events | std::views::filter([](int descriptor) static { return descriptor >= 0; }), ::close);
    }
};

auto thread_counters() -> std::function<Counters()> {
    return [meters = std::make_shared<Meters>()] {
        auto counters = std::ranges::fold_left(std::views::zip(hardware_events, meters->events), Counters{}, [](Counters held, const auto& row) static {
            const auto& [event, file] = row;
            held.*event.counter = occurred(file);
            return held;
        });
        counters.energy_nj = meters->energy.empty() ? uncounted : std::ranges::fold_left(meters->energy, 0.0, spent);
        return counters;
    };
}

auto describe_host() -> void {
#ifdef BENCH_HEAP_LIBRARY
    benchmark::AddCustomContext("counting_environment", R"({"LD_PRELOAD":"$ORIGIN/../)" BENCH_HEAP_LIBRARY R"("})");
#endif
    const auto level = File{"/proc/sys/kernel/perf_event_paranoid"}.number();
    benchmark::AddCustomContext("perf_event_paranoid", level.transform([](std::int64_t held) static { return std::to_string(held); }).value_or("absent"));
}

}

auto footprint_bytes() noexcept -> double {
    rusage usage{};
    return getrusage(RUSAGE_SELF, &usage) == 0 ? 1024.0 * static_cast<double>(usage.ru_maxrss) : uncounted;
}

auto reset_footprint() noexcept -> bool {
    File file{std::fopen("/proc/self/clear_refs", "we")};
    return file != nullptr && std::fputc('5', file.get()) != EOF && std::fclose(file.release()) == 0;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return bench::run(std::views::counted(argv, argc),
        {.describe = bench::describe_host,
            .recorder = &bench_heap_recorder == nullptr ? std::nullopt : std::optional<const bench::Heap_recorder&>{bench_heap_recorder},
            .thread_counters = bench::thread_counters},
        [](std::string_view message) static { std::println(stderr, "{}", message); });
}
