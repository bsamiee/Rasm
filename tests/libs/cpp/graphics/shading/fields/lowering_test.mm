#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "data/parameters/parameter.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/values.h"

namespace graphics::shading::fields {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr field_noise rough{.cell = {0.2F, 0.2F, 0.2F}, .octaves = 1U};
constexpr field_value even{.value = {7.5F, 0.0F, 0.0F, 1.0F}};
constexpr float unwritten = -123.5F;
constexpr std::byte filler{0xA5};

// --- [TYPES] ---------------------------------------------------------------------------

struct Lowered {
    field_lowered answer;
    std::vector<float> record;
    std::vector<std::byte> room;

    auto wrote() const -> bool {
        return std::ranges::any_of(record, [](float value) static { return value != unwritten; }) || std::ranges::any_of(room, [](std::byte byte) static { return byte != filler; });
    }
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto following(std::uint32_t field, std::size_t scalar) -> field_control {
    return {.field = field, .lane = field_lane_x, .reach = field_reach_texel, .lanes = 1U, .offset = static_cast<std::uint32_t>(scalar * sizeof(float)), .scalar = parameter_scalar_float32};
}

auto followed(std::uint32_t field, std::size_t count) -> std::vector<field_control> {
    return std::views::indices(count) | std::views::transform([field](std::size_t scalar) { return following(field, scalar); }) | std::ranges::to<std::vector>();
}

auto lowered(const field_graph& graph, std::size_t scalars, std::size_t capacity) -> Lowered {
    Lowered made{.record = std::vector(scalars, unwritten), .room = std::vector(capacity + 1UZ, filler)};
    const field_storage storage{.record = made.record.data(), .bytes = made.room.data(), .capacity = capacity};
    made.answer = field_graph_lower(&graph, &storage);
    return made;
}

auto needed(const field_graph& graph) -> std::size_t {
    constexpr field_storage sizing{};
    const auto answer = field_graph_lower(&graph, &sizing);
    REQUIRE(answer.refusal == field_refusal_none);
    return answer.bytes;
}

auto refuse_field(const field_graph& graph, std::uint32_t field, std::size_t scalars) -> void {
    constexpr field_storage sizing{};
    constexpr std::size_t ample = 1UZ << 20U;
    const auto written = lowered(graph, scalars, ample);
    std::ranges::for_each(std::array{field_graph_lower(&graph, nullptr), field_graph_lower(&graph, &sizing), written.answer}, [field](const field_lowered& answer) {
        CHECK(answer.refusal == field_refusal_capacity);
        CHECK(answer.field == field);
    });
    CHECK_FALSE(written.wrote());
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A chain without room for its last byte is refused with the room it needs, and nothing given to it changes", "[native][fields]") {
    const std::array nodes{field_node{.type = field_kind_noise, .record = &rough}, field_node{.type = field_kind_value, .record = &even}};
    const std::array controls{following(1U, 0UZ), following(2U, 1UZ)};
    const field_graph graph{.fields = nodes.data(), .field_count = nodes.size(), .controls = controls.data(), .control_count = controls.size()};
    const auto length = needed(graph);
    const auto capacity = GENERATE_COPY(0UZ, length - 1UZ);
    CAPTURE(length, capacity);
    const auto refused = lowered(graph, controls.size(), capacity);
    CHECK(refused.answer.refusal == field_refusal_capacity);
    CHECK(refused.answer.bytes == length);
    CHECK_FALSE(refused.wrote());
    const auto fitted = lowered(graph, controls.size(), length);
    CHECK(fitted.answer.refusal == field_refusal_none);
    CHECK(fitted.record == std::vector{unwritten, even.value.x});
    CHECK(fitted.room.back() == filler);
}

TEST_CASE("A varying field leads as many scalars of a caller as a step counts and is named past them", "[native][fields]") {
    constexpr auto most = std::size_t{field_controls_limit};
    const std::array nodes{field_node{.type = field_kind_noise, .record = &rough}, field_node{.type = field_kind_value, .record = &even}};
    auto controls = followed(1U, most);
    controls.push_back(following(2U, most));
    const field_graph graph{.fields = nodes.data(), .field_count = nodes.size(), .controls = controls.data(), .control_count = controls.size()};
    const auto fitted = lowered(graph, controls.size(), needed(graph));
    CHECK(fitted.answer.refusal == field_refusal_none);
    CHECK(fitted.record.back() == even.value.x);
    controls.back().field = 1U;
    refuse_field(graph, 1U, controls.size());
}

TEST_CASE("A field takes as many followers as a step counts and is named past them", "[native][fields]") {
    constexpr auto most = std::size_t{field_controls_limit};

    struct Wide {
        std::array<float, 260> scalars{};
    };

    constexpr Wide wide{};
    constexpr field_type type{.name = "wide", .size = sizeof(Wide)};
    constexpr std::uint32_t result = 2U;
    const auto controls = followed(1U, most + 1UZ);
    std::array nodes{field_node{.type = field_kind_noise, .record = &rough}, field_node{.type = field_kind_added, .control_count = field_controls_limit, .record = &wide, .controls = controls.data()}};
    const field_graph graph{.fields = nodes.data(), .field_count = nodes.size(), .results = &result, .result_count = 1U, .added = &type, .added_count = 1U};
    CHECK(needed(graph) > 0UZ);
    nodes.back().control_count += 1U;
    refuse_field(graph, result, 0UZ);
}

TEST_CASE("Rows that cannot be made once their length is known refuse for their own reason and leave no part of a chain", "[native][fields]") {
    constexpr field_member rows{.kind = field_member_kind_made, .offset = 0U, .size = sizeof(field_knot)};
    constexpr field_type type{.name = "etched", .size = sizeof(field_knot_rows), .members = &rows, .member_count = 1U, .made = [](const void*, void* _Nullable bytes) static {
                                  return field_made{.bytes = 3U * sizeof(field_knot), .reason = bytes == nullptr ? 0U : 7U, .entry = 2U, .part = 3U, .count = 3U};
                              }};
    constexpr field_knot_rows none{};
    constexpr std::uint32_t result = 1U;
    const std::array nodes{field_node{.type = field_kind_added, .record = &none}, field_node{.type = field_kind_value, .record = &even}};
    const auto control = following(2U, 0UZ);
    const field_graph graph{.fields = nodes.data(), .field_count = nodes.size(), .controls = &control, .control_count = 1U, .results = &result, .result_count = 1U, .added = &type, .added_count = 1U};
    const auto refused = lowered(graph, 1UZ, needed(graph));
    CHECK(refused.answer.refusal == field_refusal_record);
    CHECK(refused.answer.field == result);
    CHECK(refused.answer.reason == 7U);
    CHECK(refused.answer.entry == 2U);
    CHECK(refused.answer.part == 3U);
    CHECK_FALSE(refused.wrote());
}

}
