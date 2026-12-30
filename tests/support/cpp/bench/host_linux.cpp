#include <benchmark/benchmark_api.h>
#include <fcntl.h>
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
#include <span>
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

struct Descriptor {
    std::optional<int> fd;

    explicit Descriptor(int value) noexcept
        : fd{value >= 0 ? std::optional{value} : std::nullopt} {}

    Descriptor(Descriptor&& other) noexcept
        : fd{std::exchange(other.fd, std::nullopt)} {}

    auto operator=(Descriptor&&) -> Descriptor& = delete;

    ~Descriptor() { std::ranges::for_each(fd, ::close); }

    auto read(std::span<char> room) const noexcept -> std::span<const char> { return room.first(static_cast<std::size_t>(std::max<ssize_t>(fd ? ::pread(*fd, room.data(), room.size(), 0) : -1, 0))); }

    auto number() const noexcept -> std::optional<std::int64_t> {
        std::array<char, 64> room{};
        const auto held = read(room);
        std::int64_t value{};
        return std::from_chars(std::to_address(held.begin()), std::to_address(held.end()), value).ec == std::errc{} ? std::optional{value} : std::nullopt;
    }
};

struct Hardware_event {
    perf_hw_id id;
    double Counters::* counter;

    auto opened() const noexcept -> Descriptor {
        const perf_event_attr attributes{
            .type = PERF_TYPE_HARDWARE,
            .size = sizeof(perf_event_attr),
            .config = id,
            .read_format = std::uint64_t{PERF_FORMAT_TOTAL_TIME_ENABLED} | std::uint64_t{PERF_FORMAT_TOTAL_TIME_RUNNING},
            .exclude_kernel = 1,
            .exclude_hv = 1
        };
        return Descriptor{static_cast<int>(open_event(SYS_perf_event_open, &attributes, 0, -1, -1, PERF_FLAG_FD_CLOEXEC))};
    }
};

constexpr std::array hardware_events{
    Hardware_event{.id = PERF_COUNT_HW_INSTRUCTIONS, .counter = &Counters::instructions},
    Hardware_event{.id = PERF_COUNT_HW_CPU_CYCLES, .counter = &Counters::cycles},
    Hardware_event{.id = PERF_COUNT_HW_BRANCH_MISSES, .counter = &Counters::branch_misses},
    Hardware_event{.id = PERF_COUNT_HW_CACHE_MISSES, .counter = &Counters::cache_misses}
};

struct Package {
    Descriptor energy;
    std::int64_t range;
    std::int64_t last;
    std::int64_t spent{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto packages() -> std::vector<Package> {
    std::error_code unlisted;
    return std::filesystem::directory_iterator{"/sys/class/powercap", unlisted}
           | std::views::transform([](const std::filesystem::directory_entry& zone) static -> std::optional<Package> {
                 const auto open = [&zone](std::string_view name) { return Descriptor{::open((zone.path() / name).c_str(), O_RDONLY | O_CLOEXEC)}; };
                 std::array<char, 64> room{};
                 const auto range = std::ranges::starts_with(open("name").read(room), std::string_view{"package-"}) ? open("max_energy_range_uj").number() : std::nullopt;
                 return range.and_then([&](std::int64_t wrap) -> std::optional<Package> {
                     const auto open_energy = [&] {
                         auto energy = open("energy_uj");
                         return energy.number().transform([&](std::int64_t last) { return Package{.energy = std::move(energy), .range = wrap, .last = last}; });
                     };
                     return wrap > 0 ? open_energy() : std::nullopt;
                 });
             })
           | std::views::join
           | std::views::as_rvalue
           | std::ranges::to<std::vector>();
}

auto spent(double held, Package& package) -> double {
    const auto now = package.energy.number().value_or(package.last);
    const auto prior = std::exchange(package.last, now);
    const auto delta = now >= prior ? now - prior : package.range - prior + now;
    package.spent += std::max<std::int64_t>(delta, 0);
    return held + 1000.0 * static_cast<double>(package.spent);
}

auto thread_counters() -> std::function<Counters()> {
    struct Meters {
        std::vector<Package> energy = packages();
        std::vector<Descriptor> events = hardware_events | std::views::transform(&Hardware_event::opened) | std::ranges::to<std::vector>();
    };

    return [meters = std::make_shared<Meters>()] {
        auto counters = std::ranges::fold_left(std::views::zip(hardware_events, meters->events), Counters{}, [](Counters held, const auto& row) static {
            const auto& [event, descriptor] = row;
            std::array<std::uint64_t, 3> reading{};
            const bool loaded = descriptor.fd && std::cmp_equal(::read(*descriptor.fd, reading.data(), sizeof(reading)), sizeof(reading));
            const auto [count, enabled, running] = reading;
            held.*event.counter = loaded && running != 0U ? static_cast<double>(count) * static_cast<double>(enabled) / static_cast<double>(running) : uncounted;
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
    const auto level = Descriptor{::open("/proc/sys/kernel/perf_event_paranoid", O_RDONLY | O_CLOEXEC)}.number();
    benchmark::AddCustomContext("perf_event_paranoid", level.transform([](std::int64_t held) static { return std::to_string(held); }).value_or("absent"));
}

}

auto footprint_bytes() noexcept -> double {
    rusage usage{};
    return getrusage(RUSAGE_SELF, &usage) == 0 ? 1024.0 * static_cast<double>(usage.ru_maxrss) : uncounted;
}

auto reset_footprint() noexcept -> bool {
    const int descriptor = ::open("/proc/self/clear_refs", O_WRONLY | O_CLOEXEC);
    constexpr char clear = '5';
    const bool wrote = descriptor >= 0 && ::write(descriptor, &clear, 1UZ) == 1;
    return descriptor >= 0 && ::close(descriptor) == 0 && wrote;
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
