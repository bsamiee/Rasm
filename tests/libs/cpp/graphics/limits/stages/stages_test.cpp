#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <format>
#include <ranges>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "catch2/deadline.hpp"
#include "limits.hpp"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr std::array sites{
    limits::Site{"the origin", {0.0F, 0.0F, 0.0F}, 1e-4F},
    limits::Site{"a place inside", {0.137F, 0.731F, 0.0F}, 1e-3F},
    limits::Site{"a texel of a meter", {-41.7F, 28.3F, 0.0F}, 1.0F},
};

auto formed(const limits::Subject& subject, const std::vector<std::byte>& record, const limits::Site& site) -> std::vector<float> {
    std::vector<float> texel(limits::texel_lanes());
    subject.form(record, site, texel);
    return texel;
}

auto records(const limits::Subject& subject) -> std::vector<std::pair<std::string, std::vector<std::byte>>> {
    const auto read = [&](const limits::Preset& preset) { return std::pair{std::string{preset.name}, limits::recorded(subject, preset)}; };
    const auto least = std::ranges::fold_left(subject.controls, std::vector<std::byte>(subject.size), [](std::vector<std::byte> held, const limits::Control& control) { return limits::with(std::move(held), control, control.least); });
    return subject.presets.empty() ? std::vector{std::pair{std::string{"every control at its least"}, least}} : subject.presets | std::views::transform(read) | std::ranges::to<std::vector>();
}

// --- [LAWS]

auto expect_bounded_at_limits(const limits::Subject& subject) -> void {
    std::vector<std::string> faults;
    const auto judged = [&](const std::string& change, const std::vector<std::byte>& record) {
        std::ranges::for_each(sites, [&](const limits::Site& site) {
            INFO(std::format("{} with {} at {}", subject.name, change, site.name));
            const test::Deadline deadline;
            const auto found = limits::outliers(formed(subject, record, site), limits::properties());
            faults.append_range(found | std::views::transform([&](const std::string& fault) { return std::format("{} at {}: {}", change, site.name, fault); }));
        });
    };
    std::ranges::for_each(records(subject), [&](const auto& preset) {
        const auto& [name, record] = preset;
        judged(name, record);
        std::ranges::for_each(subject.controls, [&](const limits::Control& control) {
            std::ranges::for_each(limits::within(control), [&](const double value) { judged(std::format("{}, {} = {}", name, control.path, value), limits::with(record, control, value)); });
        });
    });
    std::ranges::for_each(faults | std::views::take(12), [](const std::string& fault) { UNSCOPED_INFO(fault); });
    CHECK(faults.size() == 0U);
}

auto expect_return_past_limits(const limits::Subject& subject) -> void {
    const auto record = records(subject).front().second;
    std::size_t returned = 0;
    const auto entered = [&](const std::string& change, const std::vector<std::byte>& wrong) {
        INFO(std::format("{} with {}", subject.name, change));
        const test::Deadline deadline;
        returned += formed(subject, wrong, sites[1]).size();
    };
    std::ranges::for_each(subject.controls, [&](const limits::Control& control) {
        std::ranges::for_each(limits::outside(control), [&](const double value) { entered(std::format("{} = {}", control.path, value), limits::with(record, control, value)); });
    });
    std::ranges::for_each(std::views::iota(1UZ, 85UZ) | std::views::transform([](const std::size_t words) { return words * sizeof(float); }) | std::views::filter([&](const std::size_t bytes) { return bytes < record.size(); }),
        [&](const std::size_t bytes) { entered(std::format("its record read {} bytes late", bytes), limits::shifted(record, bytes)); });
    CHECK(returned > 0U);
}

auto subject(const std::string_view name) -> const limits::Subject& { return *std::ranges::find(limits::subjects(), name, &limits::Subject::name); }

}

// --- [TESTS] ---------------------------------------------------------------------------

#define STAGE(name)                                                                                                                             \
    TEST_CASE(name " keeps every property in its range at each limit of its controls", "[limits]") { expect_bounded_at_limits(subject(name)); } \
    TEST_CASE(name " returns whatever its record holds", "[limits]") { expect_return_past_limits(subject(name)); }

#include CASES
