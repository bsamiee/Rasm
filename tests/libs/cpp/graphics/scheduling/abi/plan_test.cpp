#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::scheduling {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

struct alignas(16) Block {
    std::array<std::byte, 16> bytes;

    auto operator==(const Block&) const -> bool = default;
};

struct Written {
    std::vector<Block> storage;

    auto plan() const [[clang::lifetimebound]] -> const scheduling_plan& { return *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan))); }
};

auto written(std::invocable<void*, std::size_t> auto planner, std::vector<Block> storage) -> Written {
    CHECK(std::invoke(planner, storage.data(), std::as_bytes(std::span{storage}).size()) != 0U);
    return {.storage = std::move(storage)};
}

auto summing(void* storage, std::size_t size) -> std::size_t {
    constexpr scheduling_sum sum{.capacity = 5'000U};
    constexpr scheduling_request request{.held = 1U << scheduling_sum_role_values};
    return scheduling_sum_plan(&sum, &request, storage, size, nullptr);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a plan has the same bytes whatever its storage held, and every name it leads to lies among them", "[scheduling]") {
    const auto count = summing(nullptr, 0U) / sizeof(Block) + 1U;
    auto first = written(summing, std::vector(count, Block{}));
    const auto bytes = first.storage;
    Block used{};
    used.bytes.fill(std::byte{0xFF});
    std::ranges::fill(first.storage, used);
    const auto needed = summing(first.storage.data(), count * sizeof(Block));
    CHECK(std::ranges::equal(std::as_bytes(std::span{bytes}).first(needed), std::as_bytes(std::span{first.storage}).first(needed)));
    const auto held = std::as_bytes(std::span{first.storage});
    const auto passes = data::outcomes::borrowed(first.plan().passes, first.plan().pass_count);
    CHECK_FALSE(passes.empty());
    CHECK(std::ranges::all_of(passes, [&](const scheduling_pass& pass) {
        const auto* const name = reinterpret_cast<const std::byte*>(pass.function);
        return std::greater_equal{}(name, held.data()) && std::less{}(name, std::to_address(held.end()));
    }));
}

TEST_CASE("the margin of a window adds up along the passes in pixels, and a pass that states none needs the whole picture", "[scheduling]") {
    enum : std::uint32_t { role_scene, role_picture };

    const auto planner = [](bool stated) static {
        return [stated](void* storage, std::size_t size) {
            constexpr scheduling_request request{.width = 64U, .height = 64U};
            Plan plan{request, role_picture};
            const auto picture = plane(scheduling_format_rgba16_float, request.width, request.height);
            const auto scene = plan.required(role_scene, picture);
            const auto small = plan.run({.function = "reduced"}, halved(picture), {.resources = {scene}, .reach = {{.across = 3U}}});
            plan.output({.function = "enlarged"}, as_role(role_picture, picture), {.resources = {small}, .reach = std::vector(stated ? 1UZ : 0UZ, Reach{.across = 1U, .down = 1U})});
            return plan.write(std::views::counted(static_cast<std::byte*>(storage), static_cast<std::ptrdiff_t>(size)));
        };
    };
    const auto known = written(planner(true), std::vector<Block>(256U));
    CHECK(std::ranges::equal(known.plan().reach, std::array{6U, 3U}));
    CHECK(known.plan().step == 2U);
    CHECK(std::ranges::equal(written(planner(false), std::vector<Block>(256U)).plan().reach, std::array{0U, 0U}));
}

}
