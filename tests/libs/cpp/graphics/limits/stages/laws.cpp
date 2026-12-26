#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <format>
#include <map>
#include <ranges>
#include <set>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "catch2/deadline.hpp"
#include "limits.hpp"
#include "subject.hpp"

namespace limits {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr std::array sites{
    Site{.name = "the origin", .at = {0.0F, 0.0F, 0.0F}, .texel = 1e-4F},
    Site{.name = "a place inside", .at = {0.137F, 0.731F, 0.0F}, .texel = 1e-3F},
    Site{.name = "a texel of a meter", .at = {-41.7F, 28.3F, 0.0F}, .texel = 1.0F},
};

struct Held {
    std::string preset;
    std::vector<std::byte> record;
};

auto formed(const Subject& subject, const std::vector<std::byte>& record, const Site& site) -> std::vector<float> {
    std::vector<float> texel(texel_lanes());
    subject.form(record, site, texel);
    return texel;
}

auto records(const Subject& subject) -> std::vector<Held> {
    const auto read = [&](const Preset& preset) { return Held{.preset = std::string{preset.name}, .record = recorded(subject, preset)}; };
    const auto least = std::ranges::fold_left(
        subject.controls, std::vector<std::byte>(subject.size), [](std::vector<std::byte> held, const Control& control) { return with(std::move(held), control, control.least); });
    return subject.presets.empty() ? std::vector{Held{.preset = "every control at its least", .record = least}} : subject.presets | std::views::transform(read) | std::ranges::to<std::vector>();
}

}

// --- [LAWS]

auto expect_bounded_at_limits(const Subject& subject) -> void {
    struct Fault {
        Outlier worst;
        std::set<std::string> presets;
    };

    std::map<std::pair<std::string, std::string>, Fault> faults;
    const auto judged = [&](const std::string& preset, const std::string& change, const std::vector<std::byte>& record, const Site& site) {
        INFO(std::format("{} {} with {} at {}", subject.name, preset, change, site.name));
        const test::Deadline deadline;
        return outliers(formed(subject, record, site), properties());
    };
    const auto noted = [&](const std::string& preset, const std::string& change, const Outlier& found) {
        auto& [worst, presets] = faults.try_emplace({change, found.property}, found).first->second;
        worst = std::ranges::max(worst, found, {}, &Outlier::excess);
        presets.insert(preset);
    };
    std::ranges::for_each(records(subject) | std::views::enumerate, [&](const auto& row) {
        const auto& [at, held] = row;
        const auto& [preset, record] = held;
        const auto current = standing(subject, record);
        std::ranges::for_each(current.broken, [&](const std::string_view path) {
            INFO(std::format("{} {} holds {} outside its limits, which the library refuses", subject.name, preset, path));
            CHECK(false);
        });
        std::set<std::string> own;
        std::ranges::for_each(sites, [&](const Site& site) {
            std::ranges::for_each(judged(preset, "nothing changed", record, site), [&](const Outlier& found) {
                own.insert(found.property);
                noted(preset, "the preset itself", found);
            });
        });
        std::ranges::for_each(subject.controls | std::views::enumerate, [&](const auto& listed_entry) {
            const auto& [index, control] = listed_entry;
            const bool offered = listed(subject, record, control);
            const auto accepted = [&](const auto& limit) { return offered && !current.refuses(control, std::get<1>(limit)); };
            std::ranges::for_each(within(control) | std::views::enumerate | std::views::filter(accepted), [&](const auto& limit) {
                const auto& [end, value] = limit;
                const auto change = std::format("{} = {}", control.path, static_cast<float>(value));
                const auto& site = sites[static_cast<std::size_t>(at + index + end) % sites.size()];
                std::ranges::for_each(judged(preset, change, with(record, control, value), site) | std::views::filter([&](const Outlier& found) { return !own.contains(found.property); }),
                    [&](const Outlier& found) { noted(preset, change, found); });
            });
        });
    });
    std::ranges::for_each(faults, [&](const auto& fault) {
        const auto& [key, held] = fault;
        UNSCOPED_INFO(std::format("{} | {} | {} of {} to {} | {} | {}",
            subject.name,
            key.first,
            key.second,
            held.worst.least,
            held.worst.most,
            static_cast<float>(held.worst.value),
            held.presets | std::views::take(3) | std::views::join_with(std::string{", "}) | std::ranges::to<std::string>()));
    });
    CHECK(faults.empty());
}

auto expect_return_past_limits(const Subject& subject) -> void {
    const auto record = records(subject).front().record;
    std::size_t returned = 0;
    const auto entered = [&](const std::string& change, const std::vector<std::byte>& wrong) {
        INFO(std::format("{} with {}", subject.name, change));
        const test::Deadline deadline;
        returned += formed(subject, wrong, sites[1]).size();
    };
    std::ranges::for_each(subject.controls,
        [&](const Control& control) { std::ranges::for_each(outside(control), [&](const double value) { entered(std::format("{} = {}", control.path, value), with(record, control, value)); }); });
    std::ranges::for_each(std::views::iota(1UZ, 85UZ) | std::views::transform([](const std::size_t words) { return words * sizeof(float); }) | std::views::filter([&](const std::size_t bytes) {
        return bytes < record.size();
    }),
        [&](const std::size_t bytes) { entered(std::format("its record read {} bytes late", bytes), shifted(record, bytes)); });
    CHECK(returned > 0U);
}

auto subject(const std::string_view name) -> const Subject& { return *std::ranges::find(subjects(), name, &Subject::name); }

}
