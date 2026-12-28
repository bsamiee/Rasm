#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/print/presets.h"
#include "graphics/imaging/print/proof.h"
#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 8U;

struct Single_plate {
    Print_process process;
    Print_plate plate;
};

auto faultless(std::span<const Print_plate> plates) -> std::vector<Print_plate> {
    return plates | std::views::transform([](Print_plate plate) static {
        plate.press = {.film = plate.press.film, .roughness = plate.press.roughness};
        return plate;
    }) | std::ranges::to<std::vector>();
}

auto proof_of(std::span<const Print_plate> plates) -> Print_proof {
    return {
        .process =
            {.texel_size = 1.0e-3F,
                .size = {side * 1.0e-3F, side * 1.0e-3F},
                .separation = {.ink_limit = 4.0F, .absolute = 1.0F, .economy = 1.0e-5F},
                .stock =
                    {.reflectance = reflectance_coated_paper,
                        .weight = 0.115F,
                        .density = 1250.0F,
                        .scattering = 70.0F,
                        .spread = 4.0e-5F,
                        .tooth = {.size = {1.8e-4F, 6.0e-5F}},
                        .fiber = 6.0e-5F,
                        .formation_size = 3.0e-3F,
                        .roughness = 0.35F,
                        .relaxation = 0.02F,
                        .crossing = 4.0e-3F}},
        .plates = {.first = plates.data(), .count = static_cast<std::uint32_t>(plates.size())},
        .columns = side,
        .rows = side,
        .sheet = {
            .paper = {.size = {side * 1.0e-3F, side * 1.0e-3F}, .contact = 1.0F, .age = {.color = {1.0F, 1.0F, 1.0F}, .edge_reach = 0.01F}, .light = {.toward = {0.0F, 0.0F, 1.0F}, .ambient = 1.0F}}
        }
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A faultless press prints the color it is given", "[gpu][print]") {
    @autoreleasepool {
        const auto color = GENERATE(std::array{0.45F, 0.45F, 0.45F, 1.0F}, std::array{0.6F, 0.3F, 0.2F, 1.0F}, std::array{0.25F, 0.4F, 0.55F, 1.0F});
        CAPTURE(color);
        const auto plates = faultless(print_proof_offset_plates);
        const auto proof = proof_of(plates);
        const test::metal::Operation_stage stage{side, side};
        const auto picture = stage.plane([&](std::uint32_t, std::uint32_t) { return color; });
        const auto printed = stage.picture(imaging_print_plan, proof, print_role_sheet, {{.role = print_role_picture, .object = picture}});
        CHECK_THAT(printed[(std::size_t{side} * (side / 2U)) + (side / 2U)], Catch::Matchers::RangeEquals(color, test::Tolerance{0.02}));
    }
}

TEST_CASE("A flat sheet keeps its color under every lamp", "[gpu][print]") {
    @autoreleasepool {
        const auto toward = GENERATE(packed_float3{-1.0F, -0.4F, 0.1F}, packed_float3{0.3F, 0.8F, 0.6F}, packed_float3{0.0F, 0.0F, 1.0F});
        const auto spread = GENERATE(0.02F, 0.8F);
        CAPTURE(toward.z, spread);
        const auto plates = faultless(print_proof_offset_plates);
        auto proof = proof_of(plates);
        proof.sheet.paper.light = {.toward = toward, .ambient = 0.2F, .spread = spread, .polarized = 1.0F};
        const test::metal::Operation_stage stage{side, side};
        const auto picture = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{0.6F, 0.3F, 0.2F, 1.0F}; });
        const auto shown = [&](print_role role) {
            return stage.picture(imaging_print_plan, proof, role, {{.role = print_role_picture, .object = picture}})[(std::size_t{side} * (side / 2U)) + (side / 2U)];
        };
        CHECK_THAT(shown(print_role_sheet), Catch::Matchers::RangeEquals(shown(print_role_reflectance), test::Tolerance{2.0e-3}));
    }
}

TEST_CASE("A sheet without plates shows its back where it turns over and nothing where it left", "[gpu][print]") {
    @autoreleasepool {
        constexpr std::uint32_t width = 32U;
        constexpr float half = 0.5F * static_cast<float>(width) * 1.0e-3F;
        const Paper_curl curl{.from = {0.0F, -half}, .to = {0.0F, half}, .radius = {1.0e-3F, 1.0e-3F}, .turn = std::numbers::pi_v<float>};
        auto proof = proof_of({});
        proof.sheet.paper.size = {2.0F * half, 2.0F * half};
        proof.sheet.curls = {.first = &curl, .count = 1U};
        const test::metal::Operation_stage stage{width, width};
        const auto along = [&](print_role role) {
            return stage.picture(imaging_print_plan, proof, role) | std::views::drop(std::size_t{width} * (width / 2U)) | std::views::take(width) | std::ranges::to<std::vector>();
        };
        const auto form = along(print_role_bare_sheet);
        const auto place = along(print_role_place);
        constexpr std::size_t face = 1U;
        constexpr std::size_t back = 10U;
        constexpr std::size_t uncovered = 24U;
        CHECK(form[face][3] == 1.0F);
        CHECK(place[face][3] > 0.0F);
        CHECK(form[back][3] == 1.0F);
        CHECK(place[back][3] < 0.0F);
        CHECK(form[uncovered][3] == 0.0F);
    }
}

TEST_CASE("A covering ink hides the plates printed before it and none printed after", "[gpu][print]") {
    @autoreleasepool {
        const Print_plate white{.ink = print_ink_opaque_white, .press = {.film = 2.0e-5F}};
        const Print_plate black{.ink = print_ink_carbon_black, .press = {.film = 2.0e-5F}};
        const auto both_printed = [](const Print_plate& first, const Print_plate& last) {
            const std::array plates{first, last};
            const auto proof = proof_of(plates);
            return test::metal::Operation_stage{2U, 2U}.picture(imaging_print_plan, proof, print_role_chart).back()[1];
        };
        CHECK(both_printed(black, white) > 5.0F * both_printed(white, black));
    }
}

TEST_CASE("An ink refused by wet ink prints nothing over it and prints in full once that ink has dried", "[gpu][print]") {
    @autoreleasepool {
        constexpr std::size_t cyan_alone = 1U;
        constexpr std::size_t both = 3U;
        const auto charted = [](float refusal, std::uint32_t run) {
            auto beneath = print_ink_offset_cyan;
            beneath.refusal = refusal;
            const std::array plates{Print_plate{.ink = beneath, .press = {.film = 1.0e-6F}}, Print_plate{.ink = print_ink_offset_magenta, .press = {.film = 1.0e-6F}, .run = run}};
            const auto proof = proof_of(plates);
            return test::metal::Operation_stage{2U, 2U}.picture(imaging_print_plan, proof, print_role_chart);
        };
        const auto wet = charted(1.0F, 0U);
        CHECK_THAT(wet[both], Catch::Matchers::RangeEquals(wet[cyan_alone], test::Tolerance{1.0e-5}));
        CHECK_THAT(charted(1.0F, 1U)[both], Catch::Matchers::RangeEquals(charted(0.0F, 0U)[both], test::Tolerance{1.0e-5}));
    }
}

TEST_CASE("A poster takes every ruling whose solved rows fit in one picture, turned plates by the rows they share", "[print]") {
    const auto bytes = [](std::int32_t run, float ruling) {
        const std::array plates{Print_plate{
            .ink = print_ink_carbon_black,
            .screen = {.ruling = ruling, .layout = screen_layout_form, .lattice = screen_lattice_square, .mark = screen_mark_euclidean, .run = run},
            .press = {.film = 1.0e-6F}
        }};
        auto proof = proof_of(plates);
        proof.process.size = {0.841F, 1.189F};
        proof.sheet.paper.size = {0.841F, 1.189F};
        const scheduling_request request{
            .width = side, .height = side, .held = std::uint64_t{1} << std::to_underlying(print_role_picture), .wanted = std::uint64_t{1} << std::to_underlying(print_role_edges)
        };
        scheduling_refusal refusal{};
        return imaging_print_plan(&proof, &request, nullptr, 0U, &refusal);
    };
    CHECK(bytes(0, 85.0F) > 0U);
    CHECK(bytes(0, 200.0F) == 0U);
    CHECK(bytes(3, 200.0F) > 0U);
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

TEST_CASE("A plate image holds the first dot of a row in the highest bit", "[gpu][print]") {
    with_image(1U, 1U, [](const Image& image) static {
        constexpr float pitch = 1.0e-3F;
        constexpr std::array<float, 8> tones{1.0F, 1.0F, 1.0F, 0.0F, 0.0F, 0.0F, 0.0F, 1.0F};
        const auto texels = tones | std::views::transform([](float tone) static { return std::array{tone, 0.0F, 0.0F, 0.0F}; }) | std::ranges::to<std::vector>();
        const auto separations = checked(image.gpu.texture(MTLSizeMake(8U, 1U, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{texels}), {.slices = 1U}));
        const auto exposed = checked(image.gpu.texture(MTLSizeMake(1U, 1U, 1U), MTLPixelFormatR8Unorm, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, {}, {.slices = 1U}));
        const Single_plate job{.process = {.count = 1U, .texel_size = pitch, .size = {8.0F * pitch, pitch}}, .plate = {}};
        const Plate_setter setter{.resolution = 0.0254F / pitch, .trim = {8.0F * pitch, pitch}};
        const std::array<Step, 1> steps{test::metal::Dispatch{
            .entry = "imaging_plate_bits",
            .grid = image.extent,
            .buffers = {{.index = 0U, .buffer = image.uniform(job)}, {.index = 2U, .buffer = image.uniform(setter)}},
            .textures = {{.index = 0U, .texture = exposed}, {.index = 1U, .texture = separations}, {.index = 2U, .texture = image.solid({})}}
        }};
        const auto row = checked(image.gpu.run(steps).and_then([&](const test::metal::Commit_timing&) { return image.gpu.read_texture<std::byte>(exposed, 0U); }));
        CHECK(row.front() == std::byte{0b1110'0001});
    });
}

}
