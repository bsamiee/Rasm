#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <expected>
#include <future>
#include <memory>
#include <optional>
#include <ranges>
#include <thread>
#include <vector>

#include "graphics/scheduling/timing.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pace.h"

namespace graphics::scheduling {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr scheduling_pace patient{.command = 0.001F, .share = 0.5F, .timeout = 60.0F};
constexpr scheduling_pace hurried{.command = 0.001F, .share = 0.5F, .timeout = 0.1F};

struct Command {
    std::chrono::steady_clock::time_point began;
    std::chrono::steady_clock::time_point ended;
};

auto queue() -> std::shared_ptr<scheduling_clock> { return std::make_shared<scheduling_clock>(); }

auto run(const Clock& clock) -> std::optional<Command> {
    auto turn = clock.enter(patient);
    const bool committed = turn && turn->commit();
    const auto began = std::chrono::steady_clock::now();
    std::this_thread::sleep_for(std::chrono::milliseconds{1});
    const auto ended = std::chrono::steady_clock::now();
    const auto landed = [&] {
        turn->land(ended, ended - began);
        return Command{.began = began, .ended = ended};
    };
    return committed ? std::optional{landed()} : std::nullopt;
}

auto cause(const std::expected<Turn, Failure>& turn) -> std::optional<Cause> { return turn ? std::nullopt : std::optional{turn.error().cause}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("libraries on one queue leave it as long a rest as each command took, whichever comes next", "[scheduling]") {
    constexpr auto rounds = 16UZ;
    const auto record = queue();
    const auto library = [&] { return std::views::indices(rounds) | std::views::transform([clock = Clock{record}](std::size_t) { return run(clock); }) | std::ranges::to<std::vector>(); };
    std::array libraries{std::async(std::launch::async, library), std::async(std::launch::async, library), std::async(std::launch::async, library)};
    auto commands = libraries | std::views::transform([](auto& held) static { return held.get(); }) | std::views::join | std::views::join | std::ranges::to<std::vector>();
    std::ranges::sort(commands, {}, &Command::began);
    CHECK(commands.size() == rounds * libraries.size());
    CHECK(std::ranges::all_of(std::views::zip(commands, commands | std::views::drop(1)),
        [](const auto& pair) static { return std::get<1>(pair).began >= std::get<0>(pair).ended + (std::get<0>(pair).ended - std::get<0>(pair).began); }));
}

TEST_CASE("a library that stops before its commit gives up its turn and takes another", "[scheduling]") {
    const auto record = queue();
    auto stopped = Clock{record}.enter(patient);
    auto next = Clock{record}.enter(patient);
    REQUIRE(stopped.has_value());
    REQUIRE(next.has_value());
    REQUIRE(next->commit().has_value());
    auto late = std::async(std::launch::async, [&] {
        const auto committed = stopped->commit();
        return committed ? std::optional{std::chrono::steady_clock::now()} : std::nullopt;
    });
    std::this_thread::sleep_for(std::chrono::milliseconds{20});
    const auto ended = std::chrono::steady_clock::now();
    next->land(ended, {});
    CHECK(late.get() > std::optional{ended});
}

TEST_CASE("work behind a command that never ends learns that none of it ran, and runs once the command is gone", "[scheduling]") {
    const auto record = queue();
    const Clock clock{record};
    auto endless = clock.enter(patient);
    REQUIRE(endless.has_value());
    REQUIRE(endless->commit().has_value());
    constexpr std::uint32_t raised{1U};
    CHECK(cause(clock.enter(hurried)) == Cause::interrupted);
    CHECK(cause(clock.enter(patient, raised)) == Cause::cancelled);
    CHECK(clock.enter(scheduling_pace_frame).has_value());
    endless->land(std::chrono::steady_clock::now(), {});
    CHECK(clock.enter(patient).has_value());
}

}
