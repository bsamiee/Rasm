#include <benchmark/benchmark_api.h>
#include <linux/perf_event.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <print>
#include <ranges>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

#include "bench/host.hpp"
#include "bench/reading.hpp"
#include "bench/runner.hpp"

namespace rasm::bench {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Hardware_event {
    Quantity quantity;
    perf_hw_id id;
};

constexpr std::array hardware_events{
    Hardware_event{.quantity = Quantity::instructions, .id = PERF_COUNT_HW_INSTRUCTIONS},
    Hardware_event{.quantity = Quantity::cycles, .id = PERF_COUNT_HW_CPU_CYCLES},
    Hardware_event{.quantity = Quantity::branch_misses, .id = PERF_COUNT_HW_BRANCH_MISSES},
    Hardware_event{.quantity = Quantity::cache_misses, .id = PERF_COUNT_HW_CACHE_MISSES},
};

struct Group_counts {
    std::uint64_t count;
    std::uint64_t enabled;
    std::uint64_t running;
    std::array<std::uint64_t, hardware_events.size()> values;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_event(perf_hw_id event, int leader) noexcept -> int {
    perf_event_attr attributes{};
    attributes.type = PERF_TYPE_HARDWARE;
    attributes.size = sizeof(attributes);
    attributes.config = event;
    attributes.read_format = PERF_FORMAT_GROUP | PERF_FORMAT_TOTAL_TIME_ENABLED | PERF_FORMAT_TOTAL_TIME_RUNNING;
    attributes.exclude_kernel = 1;
    attributes.exclude_hv = 1;
    return static_cast<int>(syscall(SYS_perf_event_open, &attributes, 0, -1, leader, PERF_FLAG_FD_CLOEXEC));
}

template <typename Value = std::uint64_t>
auto read_meter(const std::filesystem::path& path) -> std::optional<Value> {
    std::ifstream stream{path};
    Value value{};
    return stream >> value ? std::optional{value} : std::nullopt;
}

auto kibibytes_at(const std::filesystem::path& path, std::string_view key) -> std::optional<double> {
    std::ifstream stream{path};
    auto fields = std::views::istream<std::string>(stream);
    const bool found = std::ranges::find(fields, key) != fields.end();
    double kib{};
    return found && stream >> kib ? std::optional{kib * 1024.0} : std::nullopt;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Thread_meter final {
public:
    Thread_meter();
    Thread_meter(Thread_meter&&) = delete;
    auto operator=(Thread_meter&&) -> Thread_meter& = delete;
    ~Thread_meter();

    auto sample() noexcept -> Reading;

private:
    struct Event {
        Quantity quantity;
        int descriptor;
    };

    struct Package {
        std::filesystem::path path;
        std::uint64_t range;
        std::uint64_t last{};
        std::uint64_t microjoules{};
    };

    std::vector<Event> events_{};
    std::vector<Package> packages_{};
};

Thread_meter::Thread_meter() {
    std::ranges::for_each(hardware_events, [this](const Hardware_event& event) {
        const int descriptor = open_event(event.id, events_.empty() ? -1 : events_.front().descriptor);
        events_.append_range(descriptor >= 0 ? std::optional{Event{.quantity = event.quantity, .descriptor = descriptor}} : std::nullopt);
    });
    std::error_code unlisted;
    packages_ = std::filesystem::directory_iterator{"/sys/class/powercap", unlisted}
                | std::views::transform([](const auto& entry) {
                      const auto& path = entry.path();
                      const auto energy = path / "energy_uj";
                      const auto range = read_meter(path / "max_energy_range_uj");
                      const auto last = read_meter(energy);
                      return read_meter<std::string>(path / "name").value_or("").starts_with("package-") && range && *range > 0U && last
                                 ? std::optional{Package{.path = energy, .range = *range, .last = *last}}
                                 : std::nullopt;
                  })
                | std::views::join
                | std::ranges::to<std::vector>();
}

Thread_meter::~Thread_meter() {
    std::ranges::for_each(events_ | std::views::reverse, [](const Event& event) { close(event.descriptor); });
}

auto Thread_meter::sample() noexcept -> Reading {
    Group_counts counts{};
    const bool read = !events_.empty() && ::read(events_.front().descriptor, &counts, sizeof(counts)) > 0 && counts.count == events_.size();
    const double scale = !read ? std::numeric_limits<double>::quiet_NaN() : counts.enabled == counts.running ? 1.0 : static_cast<double>(counts.enabled) / static_cast<double>(counts.running);
    const auto counted = std::ranges::fold_left(std::views::zip(events_, counts.values), Reading{}, [scale](Reading held, const auto& entry) {
        const auto& [event, value] = entry;
        return held.with(event.quantity, static_cast<double>(value) * scale);
    });
    std::ranges::for_each(packages_, [](Package& package) {
        const auto now = read_meter(package.path).value_or(package.last);
        package.microjoules += (now + package.range - std::exchange(package.last, now)) % package.range;
    });
    const auto microjoules = std::ranges::fold_left(packages_ | std::views::transform(&Package::microjoules), std::uint64_t{}, std::plus{});
    return packages_.empty() ? counted : counted.with(Quantity::energy_nj, 1000.0 * static_cast<double>(microjoules));
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thermal_state() noexcept -> std::optional<Thermal> { return std::nullopt; }

auto prepare_host() -> void { benchmark::AddCustomContext("perf_event_paranoid", read_meter<std::string>("/proc/sys/kernel/perf_event_paranoid").value_or("absent")); }

auto thread_meter() -> std::function<Reading()> {
    return [meter = std::make_shared<Thread_meter>()] { return meter->sample(); };
}

auto reset_footprint() noexcept -> bool { return static_cast<bool>(std::ofstream{"/proc/self/clear_refs"} << "5\n" << std::flush); }

auto footprint() noexcept -> Reading {
    constexpr auto unread = std::numeric_limits<double>::quiet_NaN();
    rusage usage{};
    return Reading{}
        .with(Quantity::footprint_bytes, kibibytes_at("/proc/self/status", "VmHWM:").value_or(unread))
        .with(Quantity::resident_peak_bytes, getrusage(RUSAGE_SELF, &usage) == 0 ? static_cast<double>(usage.ru_maxrss) * 1024.0 : unread);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return rasm::bench::run(std::views::counted(argv, argc), [](std::string_view message) static { std::println(stderr, "{}", message); });
}
