#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/print/copying.h"
#include "graphics/imaging/print/presets.h"
#include "graphics/imaging/print/proof.h"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace imaging {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 8U;
constexpr float pitch = 1.0e-3F;
constexpr std::size_t first_alone = 1U;
constexpr std::size_t both = 3U;

auto proof_of(std::span<const Print_plate> plates) -> Print_proof {
    auto proof = print_proof_offset;
    proof.process.texel_size = pitch;
    proof.process.size = {side * pitch, side * pitch};
    proof.process.separation = {.ink_limit = 4.0F, .absolute = 1.0F, .economy = 1.0e-5F};
    proof.process.stock.formation = 0.0F;
    proof.process.stock.tooth.height = 0.0F;
    proof.plates = {.first = plates.data(), .count = static_cast<std::uint32_t>(plates.size())};
    proof.columns = side;
    proof.rows = side;
    proof.sheet.paper.size = proof.process.size;
    return proof;
}

auto charted(const Print_plate& first, const Print_plate& last) -> std::vector<std::array<float, 4>> {
    const std::array plates{first, last};
    const auto proof = proof_of(plates);
    return Operation_stage{2U, 2U}.picture(imaging_print_plan, proof, print_role_chart);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SHEETS]

TEST_CASE("A faultless press prints the color it is given, and a flat sheet keeps it under every lamp", "[gpu][print]") {
    const auto [color, light] = GENERATE(table<std::array<float, 4>, Sheet_light>(
        {{{0.45F, 0.45F, 0.45F, 1.0F}, {.toward = {0.3F, 0.8F, 0.6F}, .ambient = 0.2F, .spread = 0.8F, .polarized = 1.0F}},
            {{0.6F, 0.3F, 0.2F, 1.0F}, {.toward = {-1.0F, -0.4F, 0.1F}, .ambient = 0.2F, .spread = 0.02F, .polarized = 1.0F}},
            {{0.25F, 0.4F, 0.55F, 1.0F}, {.toward = {0.0F, 0.0F, 1.0F}, .ambient = 0.2F, .spread = 0.02F, .polarized = 1.0F}}}));
    CAPTURE(color, light.toward.z);
    @autoreleasepool {
        const auto plates = print_proof_offset_plates | std::views::transform([](Print_plate plate) static {
            plate.press = {.film = plate.press.film, .roughness = plate.press.roughness};
            return plate;
        }) | std::ranges::to<std::vector>();
        auto proof = proof_of(plates);
        proof.sheet.paper.light = light;
        const Operation_stage stage{side, side};
        const auto picture = stage.plane([&](std::uint32_t, std::uint32_t) { return color; });
        const auto shown = [&](print_role role) {
            return stage.picture(imaging_print_plan, proof, role, {{.role = print_role_picture, .object = picture}})[(std::size_t{side} * (side / 2U)) + (side / 2U)];
        };
        const auto reflected = shown(print_role_reflectance);
        CHECK_THAT(reflected, Catch::Matchers::RangeEquals(color, test::Tolerance{0.02}));
        CHECK_THAT(shown(print_role_sheet), Catch::Matchers::RangeEquals(reflected, test::Tolerance{2.0e-3}));
    }
}

TEST_CASE("A sheet without plates shows its back where it turns over and nothing where it left", "[gpu][print]") {
    @autoreleasepool {
        constexpr std::uint32_t width = 32U;
        constexpr float half = 0.5F * static_cast<float>(width) * pitch;
        const Paper_curl curl{.from = {0.0F, -half}, .to = {0.0F, half}, .radius = {pitch, pitch}, .turn = std::numbers::pi_v<float>};
        auto proof = proof_of({});
        proof.sheet.paper.size = {2.0F * half, 2.0F * half};
        proof.sheet.curls = {.first = &curl, .count = 1U};
        const Operation_stage stage{width, width};
        const auto form = stage.picture(imaging_print_plan, proof, print_role_bare_sheet);
        const auto place = stage.picture(imaging_print_plan, proof, print_role_place);
        constexpr std::size_t row = std::size_t{width} * (width / 2U);
        constexpr std::size_t face = row + 1U;
        constexpr std::size_t back = row + 10U;
        constexpr std::size_t uncovered = row + 24U;
        CHECK(form[face][3] == 1.0F);
        CHECK(place[face][3] > 0.0F);
        CHECK(form[back][3] == 1.0F);
        CHECK(place[back][3] < 0.0F);
        CHECK(form[uncovered][3] == 0.0F);
    }
}

// --- [PLATES]

TEST_CASE("A covering ink hides the plates printed before it and none printed after", "[gpu][print]") {
    @autoreleasepool {
        const Print_plate white{.ink = print_ink_opaque_white, .press = {.film = 2.0e-5F}};
        const Print_plate black{.ink = print_ink_carbon_black, .press = {.film = 2.0e-5F}};
        CHECK(charted(black, white)[both][1] > 5.0F * charted(white, black)[both][1]);
    }
}

TEST_CASE("An ink refused by wet ink prints nothing over it and prints in full once that ink has dried", "[gpu][print]") {
    @autoreleasepool {
        const auto printed = [](float refusal, std::uint32_t run) static {
            auto beneath = print_ink_offset_cyan;
            beneath.refusal = refusal;
            return charted({.ink = beneath, .press = {.film = 1.0e-6F}}, {.ink = print_ink_offset_magenta, .press = {.film = 1.0e-6F}, .run = run});
        };
        const auto wet = printed(1.0F, 0U);
        CHECK_THAT(wet[both], Catch::Matchers::RangeEquals(wet[first_alone], test::Tolerance{1.0e-5}));
        CHECK_THAT(printed(1.0F, 1U)[both], Catch::Matchers::RangeEquals(printed(0.0F, 0U)[both], test::Tolerance{1.0e-5}));
    }
}

TEST_CASE("A plate image holds the first dot of a row in the highest bit", "[gpu][print]") {
    @autoreleasepool {
        const std::array plates{Print_plate{.ink = print_ink_carbon_black, .press = {.film = 2.0e-5F}}};
        const Plate_setter setter{.resolution = 25.4F};
        auto proof = proof_of(plates);
        proof.setter = &setter;
        const Operation_stage stage{side, side};
        const auto picture = stage.plane([](std::uint32_t x, std::uint32_t) static { return x < 3U || x == 7U ? std::array{0.0F, 0.0F, 0.0F, 1.0F} : std::array{1.0F, 1.0F, 1.0F, 1.0F}; });
        MTLTextureDescriptor* const exposed = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:1U height:side mipmapped:NO];
        exposed.textureType = MTLTextureType2DArray;
        exposed.storageMode = MTLStorageModeShared;
        exposed.usage = MTLTextureUsageShaderWrite;
        const id<MTLTexture> plate = [stage.device newTextureWithDescriptor:exposed];
        stage.run(imaging_print_plan, proof, {.role = print_role_bits, .object = plate}, {{.role = print_role_picture, .object = picture}});
        std::vector<std::byte> bytes(side);
        [plate getBytes:bytes.data() bytesPerRow:1U bytesPerImage:side fromRegion:MTLRegionMake2D(0U, 0U, 1U, side) mipmapLevel:0U slice:0U];
        CHECK(bytes == std::vector(side, std::byte{0b1110'0001}));
    }
}

// --- [SCREENS]

TEST_CASE("A poster takes every ruling whose solved rows fit in one picture, turned plates by the rows they share", "[print]") {
    const auto [run, ruling, fits] = GENERATE(table<std::int32_t, float, bool>({{0, 85.0F, true}, {0, 200.0F, false}, {3, 200.0F, true}}));
    CAPTURE(run, ruling);
    const std::array plates{Print_plate{
        .ink = print_ink_carbon_black,
        .screen = {.ruling = ruling, .layout = screen_layout_form, .lattice = screen_lattice_square, .mark = screen_mark_euclidean, .run = run},
        .press = {.film = 1.0e-6F}
    }};
    auto proof = proof_of(plates);
    proof.process.size = {0.841F, 1.189F};
    const scheduling_request request{
        .width = side, .height = side, .held = std::uint64_t{1} << std::to_underlying(print_role_picture), .wanted = std::uint64_t{1} << std::to_underlying(print_role_edges)
    };
    CHECK((imaging_print_plan(&proof, &request, nullptr, 0U, nullptr) > 0U) == fits);
}

TEST_CASE("A view one millimeter across takes no picture wider than itself, whatever rain, folds and lamp bring into it", "[print]") {
    const Paper_marks drops{.scattered = {.shape = mark_shape_spot, .spacing = 0.03F, .size = 4.0e-3F}, .carrying = 0.012F};
    const Paper_curl curl{.from = {0.075F, -0.15F}, .to = {0.106F, -0.112F}, .radius = {1.0e-3F, 1.0e-3F}, .turn = 2.7F};
    auto proof = print_proof_offset;
    proof.process.texel_size = 2.5e-7F;
    proof.columns = side;
    proof.rows = side;
    proof.sheet.paper.duplex = 1.0F;
    proof.sheet.paper.light = {.toward = {-1.0F, 0.0F, 0.1F}, .spread = 0.05F};
    proof.sheet.marks = {.first = &drops, .count = 1U};
    proof.sheet.curls = {.first = &curl, .count = 1U};
    const scheduling_request request{.width = 4096U, .height = 4096U, .held = std::uint64_t{1} << std::to_underlying(print_role_picture)};
    std::vector<std::max_align_t> storage(imaging_print_plan(&proof, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    REQUIRE(imaging_print_plan(&proof, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    const auto& plan = *static_cast<const scheduling_plan*>(static_cast<const void*>(storage.data()));
    CHECK(std::ranges::all_of(
        data::outcomes::borrowed(plan.resources, plan.resource_count), [](const scheduling_resource& resource) static { return std::max(resource.extent[0], resource.extent[1]) <= 4096U; }));
}

TEST_CASE("Two screens repeat their figure after the size their angle was taken from, on any lattice", "[print]") {
    const auto lattice = GENERATE(screen_lattice_square, screen_lattice_hexagonal);
    const auto figure = GENERATE(0.003F, 0.02F);
    const Print_screen first{.ruling = 85.0F, .angle = 0.3F, .lattice = lattice, .mark = screen_mark_euclidean};
    auto second = first;
    const float finest = 85.0F * (lattice.stagger > 0.0F ? 2.0F / std::numbers::sqrt3_v<float> : 1.0F);
    second.angle += imaging_screen_turn(finest, figure);
    CHECK_THAT(imaging_screen_figure(first, second), Catch::Matchers::WithinRel(figure, 0.01F));
}

// --- [COPIES]

TEST_CASE("A photocopier spreads a dot evenly in every direction", "[gpu][print]") {
    @autoreleasepool {
        constexpr std::uint32_t width = 64U;
        constexpr float texel = 5.0e-5F;
        const Photocopier copier{.blur = 4.0F * texel, .exposure = 0.5F, .contrast = 1.0F, .drum_length = 0.1F, .supply = 1.0F};
        const Scanned_picture scanned{
            .scan = {.texel_size = texel, .enlargement = 1.0F, .gutter_reach = 0.03F, .lamp = 0.012F, .drag_length = 0.05F, .streak_width = 4.0e-3F, .white = 1.0F},
            .copier = &copier,
            .copies = 1U,
            .columns = width,
            .rows = width
        };
        const Operation_stage stage{width, width};
        const auto dot = stage.plane([](std::uint32_t column, std::uint32_t row) static {
            const float light = std::hypot(static_cast<float>(column) - 31.5F, static_cast<float>(row) - 31.5F) > 4.0F ? 1.0F : 0.0F;
            return std::array{light, light, light, 1.0F};
        });
        const auto copy = stage.picture(imaging_scan_plan, scanned, imaging_scan_role_picture, {{.role = imaging_scan_role_reflectance, .object = dot}});
        const auto at = [&](std::size_t across, std::size_t down) { return double{copy[(width * (32U + down)) + 32U + across][0]}; };
        CHECK(at(0U, 0U) < at(4U, 3U));
        CHECK(at(4U, 3U) < at(12U, 12U));
        CHECK_THAT(at(5U, 1U), Catch::Matchers::WithinAbs(at(4U, 3U), 0.02));
        CHECK_THAT(at(3U, 4U), Catch::Matchers::WithinAbs(at(4U, 3U), 0.02));
    }
}

}
