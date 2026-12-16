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
#include <limits>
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

#include "bench/host.hpp"

namespace bench {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Hardware_event {
    perf_hw_id id;
    Quantity quantity;
};

constexpr std::array hardware_events{
    Hardware_event{.id = PERF_COUNT_HW_INSTRUCTIONS, .quantity = Quantity::instructions},
    Hardware_event{.id = PERF_COUNT_HW_CPU_CYCLES, .quantity = Quantity::cycles},
    Hardware_event{.id = PERF_COUNT_HW_BRANCH_MISSES, .quantity = Quantity::branch_misses},
    Hardware_event{.id = PERF_COUNT_HW_CACHE_MISSES, .quantity = Quantity::cache_misses}
};

struct Group_counts {
    std::uint64_t count;
    std::uint64_t enabled;
    std::uint64_t running;
    std::array<std::uint64_t, hardware_events.size()> values;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_file(const std::filesystem::path& path, bool write) noexcept {
    return std::unique_ptr<std::FILE, decltype([](std::FILE* held) static noexcept { static_cast<void>(std::fclose(held)); })>{std::fopen(path.c_str(), write ? "we" : "re")};
}

auto read_file(const std::filesystem::path& path, std::span<char> buffer) noexcept -> std::optional<std::string_view> {
    constexpr std::string_view space{" \t\r\n"};
    const auto file = open_file(path, false);
    const std::string_view text{buffer.data(), file ? std::fread(buffer.data(), 1U, buffer.size(), file.get()) : 0U};
    const auto first = text.find_first_not_of(space);
    return file && std::ferror(file.get()) == 0 ? std::optional{first == std::string_view::npos ? std::string_view{} : text.substr(first, text.find_last_not_of(space) - first + 1U)} : std::nullopt;
}

auto parse_uint64(std::string_view text) noexcept -> std::optional<std::uint64_t> {
    const auto first = text.find_first_not_of(" \t\r\n");
    const auto token = first == std::string_view::npos ? std::string_view{} : text.substr(first);
    std::uint64_t value{};
    return std::from_chars(std::to_address(token.begin()), std::to_address(token.end()), value).ec == std::errc{} ? std::optional{value} : std::nullopt;
}

auto read_uint64(const std::filesystem::path& path) noexcept -> std::optional<std::uint64_t> {
    std::array<char, 64> buffer{};
    return read_file(path, buffer).and_then(parse_uint64);
}

// --- [SERVICES] ------------------------------------------------------------------------

class Thread_meter final {
public:
    Thread_meter() {
        events_.reserve(hardware_events.size());
        std::ranges::for_each(hardware_events, [this](const Hardware_event& event) {
            perf_event_attr attributes{};
            attributes.type = PERF_TYPE_HARDWARE;
            attributes.size = sizeof(attributes);
            attributes.config = event.id;
            attributes.read_format = PERF_FORMAT_GROUP | PERF_FORMAT_TOTAL_TIME_ENABLED | PERF_FORMAT_TOTAL_TIME_RUNNING;
            attributes.exclude_kernel = 1;
            attributes.exclude_hv = 1;
            const int descriptor = static_cast<int>(syscall(SYS_perf_event_open, &attributes, 0, -1, events_.empty() ? -1 : events_.front().descriptor, PERF_FLAG_FD_CLOEXEC));
            events_.append_range(descriptor >= 0 ? std::optional{Event{.descriptor = descriptor, .quantity = event.quantity}} : std::nullopt);
        });
        std::error_code unlisted;
        packages_ = std::filesystem::directory_iterator{"/sys/class/powercap", unlisted}
                    | std::views::transform([](const auto& entry) {
                          const auto& path = entry.path();
                          const auto energy = path / "energy_uj";
                          const auto range = read_uint64(path / "max_energy_range_uj");
                          const auto last = read_uint64(energy);
                          std::array<char, 64> name{};
                          const bool package = read_file(path / "name", name).transform([](std::string_view text) static { return text.starts_with("package-"); }).value_or(false);
                          return package && range && *range > 0U && last ? std::optional{Package{.path = energy, .range = *range, .last = *last}} : std::nullopt;
                      })
                    | std::views::join
                    | std::ranges::to<std::vector>();
    }

    Thread_meter(Thread_meter&&) = delete;
    auto operator=(Thread_meter&&) -> Thread_meter& = delete;

    ~Thread_meter() noexcept {
        std::ranges::for_each(events_ | std::views::reverse, [](const Event& event) static noexcept { static_cast<void>(::close(event.descriptor)); });
    }

    auto sample() noexcept -> Reading {
        Group_counts counts{};
        const auto expected_bytes = static_cast<ssize_t>(sizeof(std::uint64_t) * (3U + events_.size()));
        const bool read = !events_.empty() && ::read(events_.front().descriptor, &counts, sizeof(counts)) == expected_bytes && counts.count == events_.size();
        const double scale = !read || counts.running == 0U      ? std::numeric_limits<double>::quiet_NaN()
                             : counts.enabled == counts.running ? 1.0
                                                                : static_cast<double>(counts.enabled) / static_cast<double>(counts.running);
        const auto counted = std::ranges::fold_left(std::views::zip(events_, counts.values), Reading{}, [scale](Reading held, const auto& entry) {
            const auto& [event, value] = entry;
            return held.with(event.quantity, static_cast<double>(value) * scale);
        });
        std::ranges::for_each(packages_, [](Package& package) noexcept {
            const auto now = read_uint64(package.path).value_or(package.last);
            package.microjoules += (now + package.range - std::exchange(package.last, now)) % package.range;
        });
        const auto microjoules = std::ranges::fold_left(packages_ | std::views::transform(&Package::microjoules), std::uint64_t{}, std::plus{});
        return packages_.empty() ? counted : counted.with(Quantity::energy_nj, 1000.0 * static_cast<double>(microjoules));
    }

private:
    struct Event {
        int descriptor;
        Quantity quantity;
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

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thermal_state() noexcept -> std::optional<Thermal> { return std::nullopt; }

auto prepare_host() -> void {
    std::array<char, 64> buffer{};
    benchmark::AddCustomContext("perf_event_paranoid", std::string{read_file("/proc/sys/kernel/perf_event_paranoid", buffer).value_or("absent")});
}

auto thread_meter() -> std::function<Reading()> {
    return [meter = std::make_shared<Thread_meter>()] { return meter->sample(); };
}

auto reset_footprint() noexcept -> bool {
    const auto file = open_file("/proc/self/clear_refs", true);
    constexpr std::string_view command{"5\n"};
    return file && std::fwrite(command.data(), 1U, command.size(), file.get()) == command.size() && std::fflush(file.get()) == 0;
}

auto footprint() noexcept -> Reading {
    constexpr auto unread = std::numeric_limits<double>::quiet_NaN();
    std::array<char, 8192> status{};
    const auto hwm = read_file("/proc/self/status", status)
                         .and_then([](std::string_view content) static noexcept -> std::optional<std::uint64_t> {
                             constexpr std::string_view key{"VmHWM:"};
                             const auto found = content.find(key);
                             return found == std::string_view::npos ? std::nullopt : parse_uint64(content.substr(found + key.size()));
                         })
                         .transform([](std::uint64_t kib) static noexcept { return static_cast<double>(kib) * 1024.0; });
    rusage usage{};
    return Reading{}
        .with(Quantity::footprint_bytes, hwm.value_or(unread))
        .with(Quantity::resident_peak_bytes, getrusage(RUSAGE_SELF, &usage) == 0 ? static_cast<double>(usage.ru_maxrss) * 1024.0 : unread);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return bench::run(std::views::counted(argv, argc), [](std::string_view message) static { std::println(stderr, "{}", message); });
}
