#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <format>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

#include "graphics/materials/bake.h"
#include "graphics/materials/design.h"
#include "graphics/scheduling/pace.h"
#include "graphics/shading/surfaces/substances.h"
#include "materials/library.hpp"
#include "metal/compute_harness.hpp"

namespace material {

namespace {

using Catch::Matchers::WithinAbs;
using test::material::answer;
using test::material::Library;
using test::metal::checked;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 256U;
constexpr float texel = 0x1p-9F;
constexpr std::uint64_t every_row = (std::uint64_t{1U} << material_texel_rows) - 1U;
constexpr std::size_t lanes = sizeof(simd_float4) / sizeof(float);
constexpr std::size_t numbers = sizeof(material_texel) / sizeof(float);
constexpr std::string_view dusted = "specimen_ground/mineral+material_dust/household";

// --- [FIXTURES] ------------------------------------------------------------------------

auto library() -> const Library& {
    [[clang::no_destroy]] static const Library opened = checked(Library::open(std::array{test::metal::companion_library()}));
    return opened;
}

template <typename Made, auto Destroy>
auto made(auto create) -> std::unique_ptr<Made, std::constant_wrapper<Destroy>> {
    std::unique_ptr<Made, std::constant_wrapper<Destroy>> value;
    const auto [status, message] = answer([&](const material_error** error) { return create(std::out_ptr(value), error); });
    INFO(message);
    REQUIRE(status == material_status_done);
    return value;
}

auto program_of(std::string_view chain) { return checked(library().program(checked(library().chain(chain)))); }

auto design_of(std::string_view text) {
    return made<material_design, material_design_destroy>([&](auto into, auto error) { return material_design_read(&library().handle(), text.data(), text.size(), into, error); });
}

auto compiled(const material_design& design, id<MTLTexture> shown) {
    std::array textures{(__bridge void*)shown};
    return made<material_program, material_program_destroy>([&](auto into, auto error) { return material_design_compile(&design, textures.data(), textures.size(), nullptr, into, error); });
}

auto square(std::uint32_t across) -> material_domain {
    return {.placement = {.texel = texel}, .width = across, .height = across, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic, .stretch = 1.0F};
}

auto opened(material_program& program, const material_domain& domain, float memory = 1.0F, const material_instance* _Nullable instance = nullptr) {
    return made<material_bake, material_bake_destroy>([&](auto into, auto error) { return material_bake_create(&program, instance, &domain, nullptr, memory, scheduling_pace_most, into, error); });
}

auto sheet(std::uint32_t across) -> id<MTLTexture> { return checked(test::material::target_for({.width = across, .height = across, .row_mask = every_row})); }

auto picture(std::uint32_t across, auto shade) -> id<MTLTexture> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:across height:across mipmapped:NO];
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    descriptor.storageMode = MTLStorageModeShared;
    const id<MTLTexture> held = checked(test::metal::default_device().and_then(
        [&](id<MTLDevice> device) { return test::metal::present([device newTextureWithDescriptor:descriptor], test::metal::Compute_failure::texture, "Cannot allocate a picture"); }));
    const auto texels =
        std::views::indices(std::size_t{across} * across) | std::views::transform([&](std::size_t at) { return simd_float4{shade(at % across, at / across)}; }) | std::ranges::to<std::vector>();
    [held replaceRegion:MTLRegionMake2D(0U, 0U, across, across) mipmapLevel:0U withBytes:texels.data() bytesPerRow:across * sizeof(simd_float4)];
    return held;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto texels_of(id<MTLTexture> texture) -> std::vector<simd_float4> {
    const auto area = texture.width * texture.height;
    const auto line = texture.width * sizeof(simd_float4);
    std::vector<simd_float4> held(area * texture.arrayLength);
    std::ranges::for_each(std::views::indices(texture.arrayLength), [&](NSUInteger slice) {
        [texture getBytes:&held[slice * area] bytesPerRow:line bytesPerImage:line * texture.height fromRegion:MTLRegionMake2D(0U, 0U, texture.width, texture.height) mipmapLevel:0U slice:slice];
    });
    return held;
}

auto written(material_bake& bake, const material_window& window, double& share, std::uint32_t parts = 0U, const std::uint32_t* _Nullable cancelled = nullptr) -> test::material::Answer {
    return answer([&](const material_error** error) { return material_bake_write(&bake, &window, nullptr, parts, cancelled, &share, error); });
}

auto write(material_bake& bake, const material_window& window) -> void {
    double share{};
    const auto [status, message] = written(bake, window, share);
    INFO(message);
    REQUIRE(status == material_status_done);
    CHECK(share == 1.0);
}

auto formed(material_bake& bake, std::uint32_t across = side) -> std::vector<simd_float4> {
    const auto rows = sheet(across);
    write(bake, {.rows = (__bridge void*)rows, .row_mask = every_row});
    return texels_of(rows);
}

auto blank(std::uint32_t across) -> id<MTLTexture> {
    return picture(across, [](std::size_t, std::size_t) static { return -1.0F; });
}

auto plane_over(id<MTLTexture> texture, std::span<const material_lane> channels) -> material_plane {
    material_plane plane{.texture = (__bridge void*)texture, .lane_count = static_cast<std::uint32_t>(channels.size())};
    std::ranges::copy(channels, std::span{plane.lanes}.begin());
    return plane;
}

auto drawn(material_bake& bake, std::span<const material_lane> channels, std::uint32_t across, metal_grid_origin first = {}, std::uint32_t reduction = 1U) -> std::vector<simd_float4> {
    const auto texture = blank(across);
    const auto plane = plane_over(texture, channels);
    write(bake, {.planes = &plane, .plane_count = 1U, .first = first, .reduction = reduction});
    return texels_of(texture);
}

auto value_at(std::span<const simd_float4> rows, std::size_t property, std::size_t at) -> float { return rows[property / lanes * (rows.size() / material_texel_rows) + at][property % lanes]; }

auto same(std::span<const simd_float4> one, std::span<const simd_float4> other) -> bool { return !one.empty() && std::ranges::equal(std::as_bytes(one), std::as_bytes(other)); }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a wall holds the same texels whatever share of the memory its bake may hold", "[native][gpu][materials]") {
    struct Held {
        std::string_view chain;
        double bytes;
        std::uint32_t parts;
    };

    constexpr std::uint32_t across = 1024U;
    constexpr std::array channels{
        material_lane{.property = material_property_visibility},
        material_lane{.property = material_property_convexity},
        material_lane{.property = material_property_height},
        material_lane{.property = material_property_base}
    };
    constexpr std::array walls{Held{.chain = dusted, .bytes = 0x1p25, .parts = 2U}, Held{.chain = "specimen_ground/mineral+material_weathering/wall_rain", .bytes = 0x1p28, .parts = 1U}};
    std::ranges::for_each(walls, [&](const Held& wall) {
        CAPTURE(wall.chain);
        const auto program = program_of(wall.chain);
        const auto whole = opened(*program, square(across));
        const auto roomy = material_bake_cost_read(whole.get());
        const auto narrow = opened(*program, square(across), static_cast<float>(wall.bytes / static_cast<double>(roomy.allowed)));
        const auto cost = material_bake_cost_read(narrow.get());
        REQUIRE(cost.bytes < roomy.bytes);
        CHECK(cost.bytes <= cost.allowed);
        CHECK(cost.parts >= wall.parts);
        CHECK(same(drawn(*narrow, channels, across), drawn(*whole, channels, across)));
        CHECK(std::isfinite(material_bake_cost_read(narrow.get()).seconds));
    });
}

TEST_CASE("a bake stopped between parts or inside one goes on to the texels of a bake that never stopped", "[native][gpu][materials]") {
    constexpr std::uint32_t across = 2560U;
    constexpr std::uint32_t stop = 1U;
    constexpr std::uint32_t most = 64U;
    constexpr std::array channels{material_lane{.property = material_property_visibility}, material_lane{.property = material_property_height}, material_lane{.property = material_property_base}};
    const auto program = program_of(dusted);
    const auto wanted = drawn(*opened(*program, square(across)), channels, across);
    const auto bake = opened(*program, square(across));
    const auto texture = blank(across);
    const auto plane = plane_over(texture, channels);
    const material_window window{.planes = &plane, .plane_count = 1U};
    double share{};
    std::uint32_t parts{};
    std::ranges::for_each(std::views::indices(most) | std::views::take_while([&](std::uint32_t) { return share < 1.0; }), [&](std::uint32_t) {
        double none{};
        CHECK(written(*bake, window, none, 1U, &stop).status == material_status_cancelled);
        const double before = share;
        const auto [status, message] = written(*bake, window, share, 1U);
        INFO(message);
        REQUIRE(status == material_status_done);
        CHECK(share > before);
        ++parts;
    });
    CHECK(parts > 1U);
    CHECK(same(texels_of(texture), wanted));

    std::uint32_t halted{};
    double seen{};
    const auto interrupted = [&] {
        const std::jthread watching{[&](const std::stop_token& ended) {
            const auto waits = [&](std::size_t) { return !ended.stop_requested() && std::atomic_ref{seen}.load() < 0.25; };
            std::ranges::for_each(std::views::iota(0UZ) | std::views::take_while(waits), [](std::size_t) static { std::this_thread::yield(); });
            std::atomic_ref{halted}.store(1U);
        }};
        return written(*bake, window, seen, 0U, &halted).status;
    }();
    CHECK((interrupted == material_status_cancelled || interrupted == material_status_done));
    write(*bake, window);
    CHECK(same(texels_of(texture), wanted));
}

TEST_CASE("an edited bake holds what a fresh bake of the edited program holds", "[native][gpu][materials]") {
    const auto programs = std::to_array<std::string_view>(
                              {dusted,
                                  "specimen_ground/mineral+material_dust/city_sill",
                                  dusted,
                                  "specimen_ground/iron+material_dust/household",
                                  "specimen_ground/iron+material_paint/limewash",
                                  "specimen_ground/iron+material_paint/distemper"})
                          | std::views::transform(program_of)
                          | std::ranges::to<std::vector>();
    const auto bake = opened(*programs.front(), square(side));
    formed(*bake);
    std::ranges::for_each(programs | std::views::drop(1), [&](const auto& program) {
        const auto [status, message] = answer([&](const material_error** error) { return material_bake_edit(bake.get(), program.get(), nullptr, error); });
        INFO(message);
        REQUIRE(status == material_status_done);
        CHECK(same(formed(*bake), formed(*opened(*program, square(side)))));
    });
}

TEST_CASE("a window recorded into the commands of a caller holds the texels a write gives", "[native][gpu][materials]") {
    constexpr std::uint32_t across = 128U;
    const auto bake = opened(*program_of(dusted), square(across));
    const auto wanted = formed(*bake, across);
    const auto rows = sheet(across);
    const material_window window{.rows = (__bridge void*)rows, .row_mask = every_row};
    const id<MTLCommandBuffer> commands = [[rows.device newCommandQueue] commandBuffer];
    const auto [status, message] = answer([&](const material_error** error) { return material_bake_write(bake.get(), &window, (__bridge void*)commands, 0U, nullptr, nullptr, error); });
    INFO(message);
    REQUIRE(status == material_status_done);
    [commands commit];
    [commands waitUntilCompleted];
    CHECK(same(texels_of(rows), wanted));
}

TEST_CASE("windows of an atlas join to the whole, and texels past a chart hold the surface that goes on there", "[native][gpu][materials]") {
    constexpr std::uint32_t across = 256U;
    constexpr std::uint32_t half = across / 2U;
    constexpr std::uint32_t block = 4U;
    constexpr std::array channels{material_lane{.property = material_property_height}, material_lane{.property = material_property_base}, material_lane{.property = material_property_coverage}};
    const auto away = [](std::size_t x, std::size_t y) static { return std::hypot(float(x) - 127.5F, float(y) - 127.5F); };
    const auto chart = [&](std::size_t x, std::size_t y) { return away(x, y) < 90.0F ? 1.0F : away(x, y) < 100.0F ? -1.0F : 0.0F; };
    const auto placed = [&](auto alpha) { return picture(across, [=](std::size_t x, std::size_t y) { return simd_float4{(float(x) + 0.5F) * texel, (float(y) + 0.5F) * texel, 0.0F, alpha(x, y)}; }); };
    const auto program = program_of("specimen_ground/mineral");
    const auto over = [&](id<MTLTexture> positions) {
        auto domain = square(across);
        domain.positions = (__bridge void*)positions;
        domain.across = domain.down = metal_wrap_mode_code_clamp;
        domain.padding = 16U;
        return opened(*program, domain);
    };
    const auto atlas = over(placed(chart));
    const auto whole = drawn(*atlas, channels, across);
    std::ranges::for_each(std::views::indices(4U), [&](std::uint32_t quarter) {
        const metal_grid_origin first{.x = quarter % 2U * half, .y = quarter / 2U * half};
        const auto window = drawn(*atlas, channels, half, first);
        CAPTURE(quarter);
        CHECK(std::ranges::all_of(
            std::views::indices(window.size()), [&](std::size_t at) { return same(std::span{&window[at], 1U}, std::span{&whole[(first.y + at / half) * across + first.x + at % half], 1U}); }));
    });

    const auto open = over(placed([](std::size_t, std::size_t) static { return 1.0F; }));
    const auto goes_on = [&](std::uint32_t reduction) {
        const auto width = across / reduction;
        const auto cut = drawn(*atlas, channels, width, {}, reduction);
        const auto uncut = drawn(*open, channels, width, {}, reduction);
        const auto reach = [&](std::size_t at) {
            return std::ranges::max(std::views::indices(std::size_t{reduction} * reduction)
                                    | std::views::transform([&](std::size_t sample) { return away(at % width * reduction + sample % reduction, at / width * reduction + sample / reduction); }));
        };
        CAPTURE(reduction);
        CHECK(std::ranges::all_of(std::views::indices(cut.size()) | std::views::filter([&](std::size_t at) { return reach(at) < 100.0F; }),
            [&](std::size_t at) { return cut[at].x == uncut[at].x && cut[at].y == uncut[at].y && (reach(at) < 90.0F ? cut[at].z == 1.0F : cut[at].z < 1.0F); }));
    };
    goes_on(1U);
    goes_on(block);
    CHECK(std::ranges::any_of(std::views::indices(whole.size()), [&](std::size_t at) { return away(at % across, at / across) > 104.0F && whole[at].y > 0.0F && whole[at].z == 0.0F; }));
}

TEST_CASE("each channel of a plane holds its own lane in the range the plane states", "[native][gpu][materials]") {
    constexpr std::array channels{
        material_lane{.property = material_property_height, .least = -0.002F, .most = 0.002F},
        material_lane{.property = material_property_visibility, .least = 1.0F, .most = 0.0F},
        material_lane{.property = material_property_base, .lane = 2U},
        material_lane{.property = material_property_wear, .least = 0.25F, .most = 0.75F}
    };
    const auto bake = opened(*program_of(dusted), square(side));
    const auto packed = drawn(*bake, channels, side);
    const auto rows = formed(*bake);
    std::ranges::for_each(std::views::enumerate(channels), [&](const auto& entry) {
        const auto& [channel, lane] = entry;
        const float range = lane.most == lane.least ? 1.0F : lane.most - lane.least;
        const auto farthest = std::ranges::max(std::views::indices(packed.size()) | std::views::transform([&](std::size_t at) {
            return std::abs(packed[at][static_cast<int>(channel)] - (value_at(rows, std::size_t{lane.property} + lane.lane, at) - lane.least) / range);
        }));
        CAPTURE(channel);
        CHECK_THAT(farthest, WithinAbs(0.0, 1.0e-4));
    });
}

TEST_CASE("wool dyed to a chip comes out in its color, and is gray to an eye used to sodium light", "[native][gpu][materials]") {
    constexpr std::array channels{
        material_lane{.property = material_property_base}, material_lane{.property = material_property_base, .lane = 1U}, material_lane{.property = material_property_base, .lane = 2U}
    };
    constexpr Viewing_lamp sodium{.emitter = lamp_sodium_low_pressure, .adaptation = 1.0F};
    const auto program = checked(library().program(std::array{
        test::material::Node{.stage = "specimen_ground", .text = R"({"stage": "specimen_ground", "base": "mineral", "color": [0.62, 0.57, 0.47], "metal_share": 0, "state": 0})"},
        test::material::Node{.stage = "material_dye", .text = R"({"stage": "material_dye", "base": "chart_moderate_red_on_wool", "mottling": 0})"}
    }));
    const auto bake = opened(*program, square(side));
    const auto day = blank(side);
    const auto night = blank(side);
    std::array planes{plane_over(day, channels), plane_over(night, channels)};
    planes.back().light = &sodium;
    write(*bake, {.planes = planes.data(), .plane_count = planes.size()});
    const auto chip = color_chart_moderate_red.mean;
    const auto seen = texels_of(day).front();
    const auto lit = texels_of(night).front();
    CAPTURE(seen.x, seen.y, seen.z, lit.x, lit.y, lit.z);
    CHECK(simd_reduce_max(simd_abs(seen.xyz - simd_float3{chip.x, chip.y, chip.z})) < 0.01F);
    CHECK(lit.y > 0.05F);
    CHECK(simd_reduce_max(simd_abs(lit.xyz - lit.y)) < 0.05F * lit.y);
}

TEST_CASE("a plane that asks for shade holds that of its relief, though no stage wears or shelters it", "[native][gpu][materials]") {
    constexpr std::array channels{material_lane{.property = material_property_visibility}, material_lane{.property = material_property_height}};
    const auto program = checked(library().program(std::array{test::material::Node{.stage = "specimen_ground", .text = R"({"stage": "specimen_ground", "base": "mineral", "shelter": 0})"}}));
    const auto plane = drawn(*opened(*program, square(side)), channels, side);
    const auto [low, high] = std::ranges::minmax(plane, {}, [](simd_float4 held) static { return held.y; });
    CHECK(low.x < high.x);
    CHECK(low.x > 0.5F);
    CHECK(low.x < 0.999F);
}

TEST_CASE("a surface given its own picture and record holds what a design with them holds", "[native][gpu][materials]") {
    const auto text = [](std::string_view extent) static {
        return std::format(R"({{"fields": {{"stain": {{"stage": "field_picture", "picture": {{"path": "stain", "content": "data"}}, "extent": [{0}, {0}, 0]}}}},
            "formed": [{{"stage": "specimen_ground", "base": "mineral", "state": {{"field": "stain", "knots": [[0, 0], [1, 1]], "blend": "linear"}}}},
                       {{"stage": "material_dust", "base": "household"}}]}})",
            extent);
    };
    const auto across = picture(64U, [](std::size_t x, std::size_t) static { return float(x) / 63.0F; });
    const auto down = picture(64U, [](std::size_t, std::size_t y) static { return float(y) / 63.0F; });
    const auto design = design_of(text("1"));
    const auto wider = design_of(text("2"));
    const auto shared = compiled(*design, across);
    const auto alone = [&](const material_design& own, id<MTLTexture> shown) { return formed(*opened(*compiled(own, shown), square(side))); };
    const auto given = [&](const material_instance& instance) { return formed(*opened(*shared, square(side), 1.0F, &instance)); };
    const auto plain = alone(*design, across);
    void* const other = (__bridge void*)down;
    const auto painted = given({.textures = &other, .texture_count = 1U});
    CHECK_FALSE(same(painted, plain));
    CHECK(same(painted, alone(*design, down)));
    CHECK(same(given({.given = material_design_graph_read(wider.get())->fields, .given_count = 1U}), alone(*wider, across)));
    CHECK(same(given({}), plain));
    CHECK_FALSE(same(given({.object = 7U}), plain));
}

TEST_CASE("a measure states the least and most of every lane and which rows vary", "[native][gpu][materials]") {
    const auto bake = opened(*program_of(dusted), square(side));
    material_measure measure{};
    double share{};
    const auto [status, message] = answer([&](const material_error** error) { return material_bake_measure(bake.get(), 0U, 0U, nullptr, &share, &measure, error); });
    INFO(message);
    REQUIRE(status == material_status_done);
    CHECK(share == 1.0);
    const auto rows = formed(*bake);
    CHECK(same(rows, formed(*opened(*program_of(dusted), square(side)))));
    const auto least = std::bit_cast<std::array<float, numbers>>(measure.least);
    const auto most = std::bit_cast<std::array<float, numbers>>(measure.most);
    const auto ranges = std::views::indices(least.size()) | std::views::transform([&](std::size_t lane) {
        return std::ranges::minmax(std::views::indices(std::size_t{side} * side) | std::views::transform([&, lane](std::size_t at) { return value_at(rows, lane, at); }));
    }) | std::ranges::to<std::vector>();
    std::ranges::for_each(std::views::indices(least.size()), [&](std::size_t lane) {
        CAPTURE(lane);
        CHECK(least[lane] == ranges[lane].min);
        CHECK(most[lane] == ranges[lane].max);
    });
    std::ranges::for_each(std::views::indices(std::size_t{material_texel_rows}), [&](std::size_t row) {
        CAPTURE(row);
        CHECK((measure.varying >> row & 1U)
              == (std::ranges::any_of(ranges | std::views::drop(row * lanes) | std::views::take(lanes), [](const auto& held) static { return held.min < held.max; }) ? 1U : 0U));
    });
}

}
