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

#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/timing.h"
#include "graphics/scheduling/timing.hpp"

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

auto run(const std::shared_ptr<scheduling_clock>& record) -> std::optional<Command> {
    Turn turn{record, patient};
    const auto committed = turn.enter().and_then([&] { return turn.commit(); });
    const auto began = std::chrono::steady_clock::now();
    std::this_thread::sleep_for(std::chrono::milliseconds{1});
    const auto ended = std::chrono::steady_clock::now();
    const auto landed = [&] {
        turn.land(ended, std::chrono::duration<double>{ended - began}.count());
        return Command{.began = began, .ended = ended};
    };
    return committed ? std::optional{landed()} : std::nullopt;
}

auto cause(const std::expected<void, Failure>& outcome) -> std::optional<Cause> { return outcome ? std::nullopt : std::optional{outcome.error().cause}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("libraries on one queue leave it as long a rest as each command took, whichever comes next", "[scheduling]") {
    constexpr auto rounds = 16UZ;
    const auto record = queue();
    const auto library = [&] { return std::views::indices(rounds) | std::views::transform([&](std::size_t) { return run(record); }) | std::ranges::to<std::vector>(); };
    std::array libraries{std::async(std::launch::async, library), std::async(std::launch::async, library), std::async(std::launch::async, library)};
    auto commands = libraries | std::views::transform([](auto& held) static { return held.get(); }) | std::views::join | std::views::join | std::ranges::to<std::vector>();
    std::ranges::sort(commands, {}, &Command::began);
    CHECK(commands.size() == rounds * libraries.size());
    CHECK(std::ranges::all_of(std::views::zip(commands, commands | std::views::drop(1)),
        [](const auto& pair) static { return std::get<1>(pair).began >= std::get<0>(pair).ended + (std::get<0>(pair).ended - std::get<0>(pair).began); }));
}

TEST_CASE("a library that stops before its commit gives up its turn and takes another", "[scheduling]") {
    const auto record = queue();
    Turn stopped{record, patient};
    Turn next{record, patient};
    REQUIRE(stopped.enter().has_value());
    REQUIRE(next.enter().has_value());
    REQUIRE(next.commit().has_value());
    auto late = std::async(std::launch::async, [&] {
        const auto committed = stopped.commit();
        return committed ? std::optional{std::chrono::steady_clock::now()} : std::nullopt;
    });
    std::this_thread::sleep_for(std::chrono::milliseconds{20});
    const auto ended = std::chrono::steady_clock::now();
    next.land(ended);
    CHECK(late.get() > std::optional{ended});
}

TEST_CASE("work behind a command that never ends learns that none of it ran, and runs once the command is gone", "[scheduling]") {
    const auto record = queue();
    Turn endless{record, patient};
    REQUIRE(endless.enter().has_value());
    REQUIRE(endless.commit().has_value());
    constexpr std::uint32_t raised{1U};
    CHECK(cause(Turn{record, hurried}.enter()) == Cause::interrupted);
    CHECK(cause(Turn{record, patient, raised}.enter()) == Cause::cancelled);
    CHECK(Turn{record, scheduling_pace_frame}.enter().has_value());
    endless.land(std::chrono::steady_clock::now());
    CHECK(Turn{record, patient}.enter().has_value());
}

}
