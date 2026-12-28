#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/imaging/print/copying.h"
#include "graphics/imaging/print/presets.h"
#include "graphics/imaging/print/proof.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/scheduling/queue.h"
#include "graphics/session/session.h"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/camera/defocus.h"
#include "graphics/imaging/camera/flares.h"
#include "graphics/imaging/camera/glare.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/imaging/film/damage.h"
#include "graphics/imaging/film/photograph.h"
#include "graphics/imaging/film/presets.h"
#include "graphics/imaging/film/stocks.h"
}

namespace imaging {

namespace {

using graphics::scheduling::planner_of;
using test::metal::Operation_stage;
using test::metal::Picture_size;

// --- [TYPES] ---------------------------------------------------------------------------

struct Bound {
    std::uint32_t role;
    graphics_resource resource;
};

struct Step {
    scheduling_planner planner;
    const void* record;
    Picture_size size;
    std::vector<Bound> reads;
    std::vector<Bound> fills;
};

struct Seen {
    std::array<float, 4> light;
    float meters;
    std::array<float, 4> place{};
};

struct Street {
    Picture_size size;

    auto operator()(std::uint32_t column, std::uint32_t row) const -> Seen {
        const auto across = 0.72F * ((static_cast<float>(column) + 0.5F) / static_cast<float>(size.width) - 0.5F);
        const auto up = 0.48F * (0.5F - (static_cast<float>(row) + 0.5F) / static_cast<float>(size.height));
        const auto coat = up < 0.02F && std::abs(across + 0.06F) < 0.1F - 0.12F * up;
        const auto turn = 260.0F * (across + 0.35F * up);
        const auto meters = 2.1F - 0.012F * std::cos(turn);
        const auto cloth = 0.05F + 0.09F * (1.0F + std::sin(turn));
        return std::hypot((across + 0.06F) / 0.034F, (up - 0.075F) / 0.048F) < 1.0F ? Seen{{0.3F, 0.22F, 0.17F, 1.0F}, 2.0F}
               : coat                                                               ? Seen{{cloth, cloth, cloth, 1.0F}, meters, {across * meters, up * meters, -meters, 1.0F}}
               : std::hypot(across - 0.19F, up - 0.13F) < 0.0022F                   ? Seen{{400.0F, 300.0F, 180.0F, 1.0F}, 25.0F}
                                                                                    : Seen{{0.012F, 0.01F, 0.008F, 1.0F}, 40.0F};
    }
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr Lens_prescription bare_glass{
    .faces =
        {{.thickness = 0.002F, .index = 1.0F, .extent = 0.0125F, .coating = {.index = 1.0F}, .blades = 1U},
            {.curvature = 20.0F, .thickness = 0.004F, .index = 1.5168F, .extent = 0.014F, .coating = {.index = 1.0F}},
            {.curvature = -20.0F, .thickness = 0.02F, .index = 1.0F, .extent = 0.014F, .coating = {.index = 1.0F}}},
    .count = 3U
};

constexpr Film_marks scratch{
    .shape = film_mark_code_stroke, .place = film_place_code_strip, .span = {.count = 1U}, .size = 21000.0F, .width = 60.0F, .depth = 12.0F, .opacity = 0.9F, .across = 5200.0F
};

auto handed(std::uint32_t number) -> graphics_resource { return {.passed = number, .format = scheduling_format_rgba16_float}; }

auto run(const Operation_stage& stage, std::span<const Step> steps) -> void {
    const auto bits = [](std::span<const Bound> bound) static {
        return std::ranges::fold_left(bound, std::uint64_t{}, [](std::uint64_t held, const Bound& next) static { return held | std::uint64_t{1} << next.role; });
    };
    auto tables = steps | std::views::transform([](const Step& step) static {
        std::vector<graphics_resource> table(64UZ);
        std::ranges::for_each(std::views::concat(step.reads, step.fills), [&](const Bound& bound) { table[bound.role] = bound.resource; });
        return table;
    }) | std::ranges::to<std::vector>();
    const auto operations = std::views::zip_transform(
                                [&](const Step& step, std::vector<graphics_resource>& table) {
                                    return graphics_operation{
                                        .planner = step.planner,
                                        .record = step.record,
                                        .request = {.width = step.size.width, .height = step.size.height, .held = bits(step.reads), .wanted = bits(step.fills)},
                                        .resources = table.data(),
                                        .resource_count = table.size()
                                    };
                                },
                                steps,
                                tables)
                            | std::ranges::to<std::vector>();
    void* reported = nullptr;
    const auto status = graphics_session_run(stage.session.get(), operations.data(), operations.size(), nullptr, &reported);
    const auto fault = graphics_error_read(reported);
    NSError* const error = (__bridge_transfer NSError*)reported;
    CAPTURE(fault.operation, fault.role, std::string{error != nil ? error.localizedDescription.UTF8String : ""});
    REQUIRE(status == scheduling_status_done);
}

auto texels_of(id<MTLTexture> picture) -> std::vector<std::array<float, 4>> {
    std::vector<std::array<float, 4>> texels(picture.width * picture.height);
    [picture getBytes:texels.data() bytesPerRow:picture.width * sizeof(std::array<float, 4>) fromRegion:MTLRegionMake2D(0U, 0U, picture.width, picture.height) mipmapLevel:0U];
    return texels;
}

auto greatest_difference(id<MTLTexture> first, id<MTLTexture> second) -> float {
    return std::ranges::max(std::views::zip_transform(
        [](const std::array<float, 4>& one, const std::array<float, 4>& other) static {
            return std::ranges::max(std::views::zip_transform([](float left, float right) static { return std::abs(left - right); }, one, other));
        },
        texels_of(first),
        texels_of(second)));
}

auto exposed(const Operation_stage& stage, const Street& street) -> id<MTLTexture> {
    constexpr float focal_length = 0.05F;
    const auto size = street.size;
    const auto wide = 1.0e-6F * film_gauge_still35.picture.x;
    const auto height = wide * static_cast<float>(size.height) / static_cast<float>(size.width);
    const Lens lens{
        .projection = {.width = size.width, .height = size.height, .size = {wide / focal_length, height / focal_length}},
        .focus = {.focal_length = focal_length, .f_number = 2.0F, .sensor_height = height, .distance = 2.0F},
        .pupil = {.iris = {.blades = 9, .roundness = 0.3F, .squeeze = 1.0F}}
    };
    const imaging_defocus_shot shot{
        .defocus = {.lens = lens, .strength = {1.0F, 1.0F}, .channel_scale = {1.0F, 1.0F, 1.0F, 1.0F}, .limit = 0.06F, .detail = 8.0F, .border = metal_wrap_mode_code_clamp}
    };
    imaging_glare_cause halo{.kind = imaging_glare_kind_halo};
    halo.halo = {.share = {0.08F, 0.08F, 0.08F}, .reach = {0.5F, 0.5F, 0.5F}, .core = 0.001F, .falloff = 0.25F};
    const imaging_glare_scene glare{.glare = {.tint = {1.0F, 1.0F, 1.0F}}, .causes = {.first = &halo, .count = 1U}};
    const imaging_lamp lamp{
        .anchor = {.position = {static_cast<float>(size.width) * (0.5F + 0.19F / 0.72F), static_cast<float>(size.height) * (0.5F - 0.13F / 0.48F)}, .flags = imaging_anchor_flags_foremost},
        .light = {400.0F, 300.0F, 180.0F},
        .radius = 0.0046F
    };
    const imaging_flare_scene ghosts{.flare = {.lens = lens, .reflected = 1.0F}, .lamps = {.first = &lamp, .count = 1U}, .glass = bare_glass};
    const auto scene = stage.plane([&](std::uint32_t x, std::uint32_t y) { return street(x, y).light; });
    const auto depth = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array<float, 4>{street(x, y).meters, 0.0F, 0.0F, 1.0F}; });
    const auto light = stage.plane(size);
    run(stage,
        std::array{
            Step{
                planner_of<imaging_defocus_plan>,
                &shot,
                size,
                {{imaging_defocus_role_scene, {.object = scene}}, {imaging_defocus_role_depth, {.object = depth}}},
                {{imaging_defocus_role_picture, handed(1U)}}
            },
            Step{planner_of<imaging_glare_plan>, &glare, size, {{imaging_glare_role_scene, handed(1U)}, {imaging_glare_role_distance, {.object = depth}}}, {{imaging_glare_role_picture, handed(2U)}}},
            Step{
                planner_of<imaging_flare_plan>, &ghosts, size, {{imaging_flare_role_before, handed(2U)}, {imaging_flare_role_depth, {.object = depth}}}, {{imaging_flare_role_light, {.object = light}}}
            }
        });
    return light;
}

auto photographed(const Film_stock& paper) -> Film_photograph {
    Film_photograph photograph{.process = film_process_silver_print, .gauge = film_gauge_still35, .finish = {.color = 1.0F}};
    photograph.process.camera.stops = -2.0F;
    photograph.process.camera.development.push = 2.0F;
    photograph.process.print.stock = paper;
    photograph.camera = {.grain = {1.0F, 1.0F, 1.0F}, .reel = 7U, .damage = &film_damage_scanned, .wear = {.marks = &scratch, .mark_count = 1U}};
    return photograph;
}

auto filmed(const Operation_stage& stage, const Film_photograph& photograph, Picture_size size, std::vector<Bound> reads, film_role role) -> id<MTLTexture> {
    const auto made = stage.plane(size);
    run(stage, std::array{Step{planner_of<imaging_film_plan>, &photograph, size, std::move(reads), {{role, {.object = made}}}}});
    return made;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A street at night goes through a lens, a film, a press and a camera, and a negative keeps to itself", "[gpu][chain]") {
    @autoreleasepool {
        constexpr Picture_size size{.width = 1080U, .height = 720U};
        constexpr Picture_size shot{.width = 480U, .height = 360U};
        const Operation_stage stage{size.width, size.height};
        const Street street{.size = size};
        const auto light = exposed(stage, street);
        const auto places = stage.plane([&](std::uint32_t x, std::uint32_t y) { return street(x, y).place; });
        const auto photograph = photographed(film_stock_silver_paper);
        auto plates = std::array{print_proof_newsprint_plates[0], print_proof_newsprint_plates[2]};
        std::ranges::for_each(std::views::zip(std::views::iota(0U), plates), [](const auto& row) static {
            const auto& [field, plate] = row;
            plate.screen.layout = screen_layout_form;
            plate.screen.field = field;
        });
        auto proof = print_proof_newsprint;
        proof.plates = {.first = plates.data(), .count = plates.size()};
        proof.sheet = whole_sheet_folded;
        proof.sheet.paper.size = {0.3F, 0.2F};
        proof.columns = size.width;
        proof.rows = size.height;
        Photographed_page page{.photograph = imaging_page_photograph_sheet, .columns = size.width, .rows = size.height};
        page.photograph.size = proof.sheet.paper.size;
        const auto print = stage.plane(size);
        const auto shown = stage.plane(shot);
        run(stage,
            std::array{
                Step{planner_of<imaging_film_plan>, &photograph, size, {{film_role_scene, {.object = light}}}, {{film_role_picture, {.object = print}}}},
                Step{
                    planner_of<imaging_print_plan>,
                    &proof,
                    size,
                    {{print_role_picture, {.object = print}}, {print_role_positions, {.object = places}}},
                    {{print_role_reflectance, handed(1U)}, {print_role_surface, handed(2U)}}
                },
                Step{
                    planner_of<imaging_page_photograph_plan>,
                    &page,
                    shot,
                    {{imaging_scan_role_reflectance, handed(1U)}, {imaging_scan_role_relief, handed(2U)}},
                    {{imaging_scan_role_picture, {.object = shown}}}
                }
            });
        const auto enlarged = texels_of(print);
        const auto tone = [&](float across, float down) { return enlarged[static_cast<std::size_t>(down * size.height) * size.width + static_cast<std::size_t>(across * size.width)][1]; };
        CHECK(tone(0.417F, 0.344F) > 2.0F * tone(0.1F, 0.3F));
        const auto [darkest, lightest] = std::ranges::minmax(texels_of(shown) | std::views::elements<1>);
        CHECK(lightest - darkest > 0.1F);

        const auto negative = filmed(stage, photograph, size, {{film_role_scene, {.object = light}}}, film_role_negative);
        const auto on_other_paper = filmed(stage, photographed(film_stock_color_paper), size, {{film_role_scene, {.object = light}}}, film_role_negative);
        CHECK(greatest_difference(negative, on_other_paper) == 0.0F);
        const auto printed_again = filmed(stage, photograph, size, {{film_role_scene, {.object = light}}, {film_role_negative, {.object = negative}}}, film_role_picture);
        CHECK(greatest_difference(print, printed_again) < 0.01F);
    }
}

TEST_CASE("A window of a photograph shows what the whole frame shows there, with the margin its plan asks for", "[gpu][chain]") {
    @autoreleasepool {
        constexpr Picture_size size{.width = 1536U, .height = 1024U};
        constexpr std::uint32_t side = 128U;
        const Operation_stage stage{size.width, size.height};
        const Street street{.size = size};
        auto photograph = photographed(film_stock_silver_paper);
        const auto scene = stage.plane([&](std::uint32_t x, std::uint32_t y) { return street(x, y).light; });
        const auto whole = texels_of(filmed(stage, photograph, size, {{film_role_scene, {.object = scene}}}, film_role_picture));
        photograph.width = size.width;
        photograph.height = size.height;
        const scheduling_request asked{.width = side, .height = side, .held = std::uint64_t{1} << film_role_scene};
        std::vector<std::max_align_t> storage(imaging_film_plan(&photograph, &asked, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
        REQUIRE(imaging_film_plan(&photograph, &asked, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
        const auto& plan = *static_cast<const scheduling_plan*>(static_cast<const void*>(storage.data()));
        REQUIRE(std::ranges::min(plan.reach) > 0U);
        const auto stepped = [&](std::uint32_t pixels) { return (pixels + plan.step - 1U) / plan.step * plan.step; };
        const auto margin = stepped(std::ranges::max(plan.reach) - 1U);
        const auto wide = stepped(side) + 2U * margin;
        const auto first = stepped(256U);
        CAPTURE(margin, plan.step);
        REQUIRE(first + wide <= size.height);
        photograph.origin = {.x = first, .y = first};
        const auto part = stage.plane({.width = wide, .height = wide}, [&](std::uint32_t x, std::uint32_t y) { return street(x + first, y + first).light; });
        const auto window = texels_of(filmed(stage, photograph, {.width = wide, .height = wide}, {{film_role_scene, {.object = part}}}, film_role_picture));
        CHECK(std::ranges::max(std::views::indices(side * side) | std::views::transform([&](std::uint32_t at) {
            const auto x = margin + at % side;
            const auto y = margin + at / side;
            return std::abs(window[y * wide + x][1] - whole[(y + first) * size.width + x + first][1]);
        })) < 0.01F);
    }
}

}
