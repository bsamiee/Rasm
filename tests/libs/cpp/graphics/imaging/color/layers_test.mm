#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>
#include <simd/common.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/imaging/color/layers.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/masks/chains.hxx"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/values.h"
#include "metal/bindings.hxx"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [VALUES] --------------------------------------------------------------------------

constexpr packed_float3 rec709{.x = 0.2126F, .y = 0.7152F, .z = 0.0722F};

constexpr shading_blend_settings signal{.space = shading_blend_space_signal, .white = 1, .luminance = rec709};
constexpr shading_blend_settings scene_light{.space = shading_blend_space_scene_linear, .white = 1, .grey = 0.18F, .luminance = rec709};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto laid(shading_blend_mode mode = shading_blend_mode_normal, shading_blend_settings blending = signal, float opacity = 1, shading_blend_operator alpha = shading_blend_operator_source_over)
    -> imaging_layer {
    blending.mode = mode;
    return {.picture = {.handle = 1U}, .blending = blending, .opacity = opacity, .alpha = alpha, .seed = 7U};
}

constexpr auto framed(float across, float down) -> imaging_layer {
    auto layer = laid();
    layer.placed = 1U;
    layer.frame = {.rows = {{1, 0}, {0, 1}, {across, down}}};
    layer.crop_middle = {0.5F, 0.5F};
    layer.crop_size = {1, 1};
    return layer;
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto stacked(const Operation_stage& stage, std::span<const imaging_layer> layers, id<MTLTexture> ground, std::initializer_list<id<MTLTexture>> pictures, std::span<const void* const> fields = {}) {
    const imaging_layers stack{.layers = layers.data(), .layer_count = layers.size(), .fields = fields.data(), .field_count = fields.size()};
    auto supplied = test::metal::supplied(imaging_layers_role_laid, pictures);
    supplied.push_back({.role = imaging_layers_role_ground, .object = ground});
    return stage.picture(imaging_layers_plan, stack, imaging_layers_role_picture, supplied);
}

template <typename Colors = std::initializer_list<std::array<float, 4>>>
auto with_pairs(const Colors& backdrops, const Colors& sources, auto run) -> void {
    const std::span under{backdrops};
    const std::span over{sources};
    test::metal::with_stage(static_cast<std::uint32_t>(over.size()), static_cast<std::uint32_t>(under.size()), [&](const Operation_stage& stage) {
        const auto ground = stage.plane([under](std::uint32_t, std::uint32_t y) { return under[y]; });
        const auto source = stage.plane([over](std::uint32_t x, std::uint32_t) { return over[x]; });
        run([&](const imaging_layer& layer, auto visit) {
            stage.each_pixel(stacked(stage, std::array{layer}, ground, {source}), [&](std::uint32_t x, std::uint32_t y, const auto& pixel) {
                const auto& beneath = under[y];
                const auto& above = over[x];
                CAPTURE(layer.blending.mode, layer.alpha, layer.blending.space, layer.opacity, beneath, above);
                std::invoke(visit, beneath, above, pixel);
            });
        });
    });
}

auto published(const auto& laws, auto expected) -> void {
    constexpr auto intervals = 8UZ;
    const auto levels = std::views::indices(intervals + 1UZ) | std::views::transform([](std::size_t step) static {
        const float level = static_cast<float>(step) / intervals;
        return std::array{level, level * level, 0.375F, 1.0F};
    }) | std::ranges::to<std::vector>();
    with_pairs(levels, levels, [&](const auto& blend) {
        std::ranges::for_each(laws, [&](const auto& row) {
            const auto& [mode, law] = row;
            blend(laid(mode),
                [&](const auto& under, const auto& over, const auto& pixel) { CHECK_THAT(pixel, Catch::Matchers::RangeEquals(expected(law, under, over), test::Tolerance{.absolute = 2e-6})); });
        });
    });
}

auto joined(const Operation_stage& stage, const std::array<float, 4>& under, const std::array<float, 4>& over, const imaging_layer& layer, float gain = 1.0F) -> std::array<float, 4> {
    const auto scaled = [&](const std::array<float, 4>& color) { return stage.solid({color[0] * gain, color[1] * gain, color[2] * gain, color[3]}); };
    const auto [red, green, blue, alpha] = stacked(stage, std::array{layer}, scaled(under), {scaled(over)}).front();
    return {red / gain, green / gain, blue / gain, alpha};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PUBLISHED_LAWS]

TEST_CASE("Separable blends follow the channel laws the W3C and Photoshop publish", "[gpu][color]") {
    static constexpr auto overlay = [](double under, double over) static { return under + (2 * over - 1) * std::min(under, 1 - under); };
    static constexpr auto dodge = [](double under, double over) static { return under <= 0 ? 0.0 : under + over >= 1 ? 1.0 : under / (1 - over); };
    static constexpr auto burn = [](double under, double over) static { return 1 - dodge(1 - under, 1 - over); };
    constexpr auto laws = std::to_array<std::pair<shading_blend_mode, double (*)(double, double)>>(
        {{shading_blend_mode_multiply, [](double under, double over) { return under * over; }},
            {shading_blend_mode_screen, [](double under, double over) { return 1 - (1 - under) * (1 - over); }},
            {shading_blend_mode_overlay, overlay},
            {shading_blend_mode_hard_light, [](double background, double source) { return overlay(source, background); }},
            {shading_blend_mode_soft_light,
                [](double under, double over) {
                    const double lifted = under <= 0.25 ? ((16 * under - 12) * under + 4) * under : std::sqrt(under);
                    return under + (2 * over - 1) * (over <= 0.5 ? under * (1 - under) : lifted - under);
                }},
            {shading_blend_mode_darken, [](double under, double over) { return std::min(under, over); }},
            {shading_blend_mode_lighten, [](double under, double over) { return std::max(under, over); }},
            {shading_blend_mode_color_dodge, dodge},
            {shading_blend_mode_color_burn, burn},
            {shading_blend_mode_difference, [](double under, double over) { return std::abs(over - under); }},
            {shading_blend_mode_exclusion, [](double under, double over) { return std::lerp(under, 1 - under, over); }},
            {shading_blend_mode_add, [](double under, double over) { return under + over; }},
            {shading_blend_mode_subtract, [](double under, double over) { return under - over; }},
            {shading_blend_mode_divide, [](double under, double over) { return over > 0 ? under / over : under; }},
            {shading_blend_mode_linear_light, [](double under, double over) { return under + 2 * (over - 0.5); }},
            {shading_blend_mode_linear_burn, [](double under, double over) { return under - (1 - over); }},
            {shading_blend_mode_vivid_light, [](double under, double over) { return over < 0.5 ? burn(under, 2 * over) : dodge(under, 2 * over - 1); }},
            {shading_blend_mode_pin_light, [](double under, double over) { return std::clamp(under, 2 * over - 1, 2 * over); }},
            {shading_blend_mode_hard_mix, [](double under, double over) { return under >= 1 - over ? 1.0 : 0.0; }}});
    published(laws, [](auto law, const auto& under, const auto& over) static {
        const auto channel = [&](std::size_t at) { return law(double{under[at]}, double{over[at]}); };
        return std::array{channel(0), channel(1), channel(2), 1.0};
    });
}

TEST_CASE("Component blends set hue, saturation and luminosity and clip toward gray as the W3C states", "[gpu][color]") {
    static constexpr auto luminosity = [](simd_double3 color) static { return 0.3 * color.x + 0.59 * color.y + 0.11 * color.z; };
    static constexpr auto saturation = [](simd_double3 color) static { return simd_reduce_max(color) - simd_reduce_min(color); };
    static constexpr auto saturated = [](simd_double3 color, double range) static -> simd_double3 { return (color - simd_reduce_min(color)) * range / saturation(color); };
    static constexpr auto lit = [](simd_double3 color, double level) static -> simd_double3 {
        const simd_double3 moved = color + (level - luminosity(color));
        const double low = simd_reduce_min(moved);
        const double high = simd_reduce_max(moved);
        return low < 0 ? level + (moved - level) * level / (level - low) : high > 1 ? level + (moved - level) * (1 - level) / (high - level) : moved;
    };
    constexpr auto laws = std::to_array<std::pair<shading_blend_mode, simd_double3 (*)(simd_double3, simd_double3)>>(
        {{shading_blend_mode_hue, [](simd_double3 under, simd_double3 over) { return lit(saturated(over, saturation(under)), luminosity(under)); }},
            {shading_blend_mode_saturation, [](simd_double3 under, simd_double3 over) { return lit(saturated(under, saturation(over)), luminosity(under)); }},
            {shading_blend_mode_color, [](simd_double3 under, simd_double3 over) { return lit(over, luminosity(under)); }},
            {shading_blend_mode_luminosity, [](simd_double3 under, simd_double3 over) { return lit(under, luminosity(over)); }},
            {shading_blend_mode_darker_color, [](simd_double3 under, simd_double3 over) { return simd_reduce_add(over) < simd_reduce_add(under) ? over : under; }},
            {shading_blend_mode_lighter_color, [](simd_double3 under, simd_double3 over) { return simd_reduce_add(over) > simd_reduce_add(under) ? over : under; }}});
    published(laws, [](auto law, const auto& under, const auto& over) static {
        const auto color = [](const std::array<float, 4>& held) static { return simd_double3{double{held[0]}, double{held[1]}, double{held[2]}}; };
        const auto expected = law(color(under), color(over));
        return std::array{expected.x, expected.y, expected.z, 1.0};
    });
}

TEST_CASE("Porter-Duff operators weigh each layer by the coverage of the other, after the blend and the opacity of the source", "[gpu][color]") {
    constexpr auto operators = std::to_array<std::tuple<shading_blend_operator, double, double, double, double>>(
        {{shading_blend_operator_source_over, 1, 1, 1, 0},
            {shading_blend_operator_source, 1, 1, 0, 0},
            {shading_blend_operator_source_atop, 0, 1, 1, 0},
            {shading_blend_operator_source_in, 0, 1, 0, 0},
            {shading_blend_operator_source_out, 1, 0, 0, 0},
            {shading_blend_operator_destination, 0, 0, 1, 1},
            {shading_blend_operator_destination_atop, 1, 0, 0, 1},
            {shading_blend_operator_destination_over, 1, 0, 1, 1},
            {shading_blend_operator_destination_in, 0, 0, 0, 1},
            {shading_blend_operator_destination_out, 0, 0, 1, 0},
            {shading_blend_operator_clear, 0, 0, 0, 0},
            {shading_blend_operator_xor, 1, 0, 1, 0},
            {shading_blend_operator_plus, 1, 1, 1, 1}});
    const auto [mode, opacity] = GENERATE(table<shading_blend_mode, float>({{shading_blend_mode_normal, 1}, {shading_blend_mode_multiply, 0.625F}}));
    constexpr std::array source{0.75, 0.125, 0.5};
    constexpr std::array backdrop{0.25, 0.875, 0.375};
    const auto covering = [](const std::array<double, 3>& color, double alpha) static { return std::array{float(color[0] * alpha), float(color[1] * alpha), float(color[2] * alpha), float(alpha)}; };
    with_pairs({covering(backdrop, 0), covering(backdrop, 0.625), covering(backdrop, 1)}, {covering(source, 0), covering(source, 0.375), covering(source, 1)}, [&](const auto& blend) {
        std::ranges::for_each(operators, [&](const auto& row) {
            const auto& [alpha, source_alone, source_shared, backdrop_alone, backdrop_shared] = row;
            blend(laid(mode, signal, opacity, alpha), [&](const auto& under, const auto& over, const auto& pixel) {
                const auto covered = double{under[3]};
                const double covers = double(opacity) * double(over[3]);
                const double kept = covers * std::lerp(source_alone, source_shared, covered);
                const double left = covered * std::lerp(backdrop_alone, backdrop_shared, covers);
                const auto channel = [&](std::size_t at) {
                    const double blended = mode == shading_blend_mode_multiply ? backdrop[at] * source[at] : source[at];
                    return kept * std::lerp(source[at], blended, covered) + left * backdrop[at];
                };
                CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{channel(0), channel(1), channel(2), std::min(1.0, kept + left)}, test::Tolerance{.absolute = 2e-6}));
            });
        });
    });
}

// --- [LIGHT]

TEST_CASE("Light without coverage and a layer laid as light add to any backdrop by their opacity and leave its coverage", "[gpu][color]") {
    const auto [mode, alpha, coverage] = GENERATE(table<shading_blend_mode, shading_blend_operator, float>(
        {{shading_blend_mode_normal, shading_blend_operator_source_over, 0},
            {shading_blend_mode_multiply, shading_blend_operator_source_over, 0},
            {shading_blend_mode_screen, shading_blend_operator_source_over, 0},
            {shading_blend_mode_normal, shading_blend_operator_light, 1},
            {shading_blend_mode_add, shading_blend_operator_light, 0.5F}}));
    with_pairs({{0.5F, 0.25F, 0.125F, 0}, {0.5F, 0.25F, 0.125F, 0.5F}, {0.5F, 0.25F, 0.125F, 1}}, {{0.25F, 4, 0.75F, coverage}}, [&](const auto& blend) {
        std::ranges::for_each(std::array{0.0F, 0.25F, 1.0F}, [&](float opacity) {
            blend(laid(mode, scene_light, opacity, alpha), [opacity](const auto& under, const auto& over, const auto& pixel) {
                CHECK(pixel == std::array{under[0] + opacity * over[0], under[1] + opacity * over[1], under[2] + opacity * over[2], under[3]});
            });
        });
    });
}

TEST_CASE("Infinite light leaves every blend a number and vanishes at zero opacity", "[gpu][color]") {
    const auto alpha = GENERATE(shading_blend_operator_source_over, shading_blend_operator_light);
    constexpr auto levels = std::to_array<std::array<float, 4>>({{0, 0, 0, 1}, {0.18F, 0.18F, 0.18F, 1}, {INFINITY, INFINITY, INFINITY, 1}});
    with_pairs(levels, levels, [&](const auto& blend) {
        std::ranges::for_each(magic_enum::enum_values<shading_blend_mode>(), [&](shading_blend_mode mode) {
            blend(laid(mode, scene_light, 1, alpha), [](const auto&, const auto&, const auto& pixel) static { CHECK_FALSE(std::isnan(pixel[0])); });
            blend(laid(mode, scene_light, 0, alpha), [](const auto& under, const auto&, const auto& pixel) static { CHECK(pixel == under); });
        });
    });
}

TEST_CASE("Blends of unbounded light rise with both layers and without a step across twenty stops", "[gpu][color]") {
    const auto mode = GENERATE(shading_blend_mode_screen,
        shading_blend_mode_overlay,
        shading_blend_mode_hard_light,
        shading_blend_mode_soft_light,
        shading_blend_mode_color_dodge,
        shading_blend_mode_color_burn,
        shading_blend_mode_vivid_light);
    CAPTURE(mode);
    constexpr std::size_t per_stop = 16UZ;
    constexpr std::size_t steps = 20UZ * per_stop + 1UZ;
    const auto levels = std::views::indices(steps) | std::views::transform([](std::size_t step) static {
        const auto level = static_cast<float>(0.18 * std::exp2((static_cast<double>(step) - (steps - 1UZ) * 0.5) / per_stop));
        return std::array{level, level, level, 1.0F};
    }) | std::ranges::to<std::vector>();
    test::metal::with_stage(steps, steps, [&](const Operation_stage& stage) {
        const auto ground = stage.plane([&](std::uint32_t, std::uint32_t y) { return levels[y]; });
        const auto source = stage.plane([&](std::uint32_t x, std::uint32_t) { return levels[x]; });
        const auto drawn = stacked(stage, std::array{laid(mode, scene_light)}, ground, {source});
        const auto smooth = [&](std::size_t at, std::size_t next, std::size_t step) {
            const auto level = double{drawn[at][0]};
            const double rise = double(drawn[next][0]) - level;
            const double added = double(levels[step + 1][0]) - double(levels[step][0]);
            return level >= 0 && rise >= level * -1e-5 && rise <= level * (std::exp2(2.5 / per_stop) - 1) + added;
        };
        CHECK(std::ranges::all_of(std::views::indices(steps * (steps - 1)), [&](std::size_t at) { return smooth(at, at + steps, at / steps); }));
        CHECK(std::ranges::all_of(std::views::indices(steps * steps), [&](std::size_t at) { return at % steps == steps - 1 || smooth(at, at + 1, at % steps); }));
    });
}

TEST_CASE("Component blends of light take luminance from the working primaries at any exposure", "[gpu][color]") {
    static constexpr auto level = [](const std::array<float, 4>& color) static {
        return double(rec709.x) * double(color[0]) + double(rec709.y) * double(color[1]) + double(rec709.z) * double(color[2]);
    };
    with_pairs({{0.0025F, 0.005F, 0.00375F, 1}, {0.25F, 0.5F, 0.375F, 1}, {50, 100, 75, 1}}, {{6, 0.375F, 0.75F, 1}}, [](const auto& blend) static {
        std::ranges::for_each(std::array{shading_blend_mode_hue, shading_blend_mode_saturation, shading_blend_mode_color, shading_blend_mode_luminosity}, [&](shading_blend_mode mode) {
            blend(laid(mode, scene_light), [mode](const auto& under, const auto& over, const auto& pixel) {
                CHECK_THAT(level(pixel), Catch::Matchers::WithinRel(level(mode == shading_blend_mode_luminosity ? over : under), 1e-5));
                CHECK(double(std::ranges::min(pixel)) >= -1e-6 * level(pixel));
            });
        });
    });
}

TEST_CASE("A dissolve shows whole colors, those of the layer in every small square by its opacity and coverage to within a pixel", "[gpu][color]") {
    constexpr std::size_t side = 32;
    constexpr std::size_t block = 4;
    constexpr std::array page{0.25F, 0.875F, 0.375F, 1.0F};
    constexpr std::array ink{0.75F, 0.125F, 0.5F, 1.0F};
    const auto [opacity, coverage] = GENERATE(table<float, float>({{1, 0.25F}, {0.75F, 0.5F}, {0.6875F, 1}, {1, 1}, {0, 1}}));
    CAPTURE(opacity, coverage);
    test::metal::with_stage(side, side, [&](const Operation_stage& stage) {
        const auto paint = stage.solid({ink[0] * coverage, ink[1] * coverage, ink[2] * coverage, coverage});
        const auto drawn = stacked(stage, std::array{laid(shading_blend_mode_dissolve, signal, opacity)}, stage.solid(page), {paint});
        CHECK(std::ranges::all_of(drawn, [&](const auto& pixel) { return pixel == page || pixel == ink; }));
        std::ranges::for_each(std::views::indices(side * side / (block * block)), [&](std::size_t at) {
            const auto corner = at / (side / block) * block * side + at % (side / block) * block;
            const auto shown = std::ranges::count_if(std::views::indices(block * block), [&](std::size_t cell) { return drawn[corner + cell / block * side + cell % block] == ink; });
            CAPTURE(at);
            CHECK(std::abs(static_cast<double>(shown) - double{opacity} * double{coverage} * static_cast<double>(block * block)) <= 1.0);
        });
    });
}

TEST_CASE("Screened light stays between its brighter input and the sum, excluded light between the soft difference and the sum", "[gpu][color]") {
    const auto [mode, least] = GENERATE(table<shading_blend_mode, double (*)(double, double)>(
        {{shading_blend_mode_screen, [](double under, double over) { return std::max(under, over); }},
            {shading_blend_mode_exclusion, [](double under, double over) { return under + over > 0 ? (under - over) * (under - over) / (under + over) : 0.0; }}}));
    constexpr auto levels = std::to_array<std::array<float, 4>>({{0, 0.05F, 0.18F, 1}, {1, 2, 400, 1}, {5000, 0.5F, 30, 1}});
    with_pairs(levels, levels, [&](const auto& blend) {
        blend(laid(mode, scene_light), [least](const auto& under, const auto& over, const auto& pixel) {
            std::ranges::for_each(std::views::indices(3UZ), [&](std::size_t channel) {
                const auto beneath = double{under[channel]};
                const auto above = double{over[channel]};
                CAPTURE(channel);
                CHECK(double{pixel[channel]} >= least(beneath, above) * (1 - 1e-5) - 1e-6);
                CHECK(double{pixel[channel]} <= (beneath + above) * (1 + 1e-5));
            });
        });
    });
}

TEST_CASE("Every blending space returns a layer it leaves unchanged and scales with its reference white", "[gpu][color]") {
    const auto space = GENERATE(shading_blend_space_scene_linear, shading_blend_space_logarithmic, shading_blend_space_display);
    const auto mode = GENERATE(shading_blend_mode_lighten, shading_blend_mode_screen, shading_blend_mode_overlay);
    CAPTURE(space, mode);
    constexpr std::array under{0.02F, 0.18F, 0.75F, 1.0F};
    constexpr std::array over{0.01F, 0.4F, 0.3F, 1.0F};
    constexpr float nits = 203;
    test::metal::with_stage(1U, 1U, [&](const Operation_stage& stage) {
        const auto shown = [&](float white, const std::array<float, 4>& source, shading_blend_mode applied) {
            return joined(stage, under, source, laid(applied, {.space = space, .white = white, .grey = 0.18F, .latitude = 10, .luminance = rec709}), white);
        };
        CHECK_THAT(shown(nits, over, mode), Catch::Matchers::RangeEquals(shown(1, over, mode), test::Tolerance{.absolute = 1e-6, .relative = 2e-5}));
        CHECK_THAT(shown(1, {0, 0, 0, 1}, shading_blend_mode_screen), Catch::Matchers::RangeEquals(under, test::Tolerance{.absolute = 1e-6, .relative = 2e-5}));
    });
}

TEST_CASE("Modes pivoting on grey keep their result when grey and both lights share an exposure", "[gpu][color]") {
    const auto mode = GENERATE(shading_blend_mode_overlay, shading_blend_mode_hard_light, shading_blend_mode_exclusion, shading_blend_mode_linear_light, shading_blend_mode_pin_light);
    const auto exposure = GENERATE(0.0625F, 64.0F);
    const auto over = GENERATE(std::array{0.02F, 0.1F, 0.17F, 1.0F}, std::array{0.2F, 3.0F, 40.0F, 1.0F});
    CAPTURE(mode, exposure, over);
    constexpr std::array under{0.03F, 0.5F, 9.0F, 1.0F};
    test::metal::with_stage(1U, 1U, [&](const Operation_stage& stage) {
        const auto shown = [&](float gain) {
            auto stated = scene_light;
            stated.grey *= gain;
            return joined(stage, under, over, laid(mode, stated), gain);
        };
        CHECK_THAT(shown(exposure), Catch::Matchers::RangeEquals(shown(1), test::Tolerance{.absolute = 1e-6, .relative = 1e-5}));
    });
}

// --- [STACKS]

TEST_CASE("Layers drawn at once match the same layers written to a texture between draws", "[gpu][color]") {
    constexpr std::array ground{std::array{0.5F, 2.0F, 0.25F, 1.0F}, std::array{0.125F, 0.25F, 0.0625F, 0.5F}};
    const auto faint = [](shading_blend_mode mode, std::uint32_t picture) static {
        auto layer = laid(mode, scene_light, 0.75F);
        layer.picture.handle = picture;
        return layer;
    };
    test::metal::with_stage(ground.size(), 1U, [&](const Operation_stage& stage) {
        const auto page = stage.plane(ground);
        const auto stain = stage.solid({0.125F, 0.25F, 0.375F, 0.5F});
        const auto glow = stage.solid({4.0F, 0.5F, 0.25F, 0.0F});
        const auto between = stacked(stage, std::array{faint(shading_blend_mode_multiply, 1U)}, page, {stain});
        const auto apart = stacked(stage, std::array{faint(shading_blend_mode_normal, 1U)}, stage.plane(between), {glow});
        CHECK(stacked(stage, std::array{faint(shading_blend_mode_multiply, 1U), faint(shading_blend_mode_normal, 2U)}, page, {stain, glow}) == apart);
    });
}

TEST_CASE("Stacks of light, of filters and of screens join in any grouping", "[gpu][color]") {
    const auto [mode, alpha] =
        GENERATE(table<shading_blend_mode, float>({{shading_blend_mode_normal, 0.5F}, {shading_blend_mode_add, 1}, {shading_blend_mode_multiply, 1}, {shading_blend_mode_screen, 1}}));
    CAPTURE(mode);
    const std::array first{0.25F * alpha, 6.0F * alpha, 0.125F * alpha, alpha};
    const std::array second{40.0F * alpha, 0.5F * alpha, 0.75F * alpha, alpha};
    const std::array third{0.0625F * alpha, 2.0F * alpha, 300.0F * alpha, alpha};
    const auto by = laid(mode, scene_light);
    test::metal::with_stage(1U, 1U, [&](const Operation_stage& stage) {
        CHECK_THAT(joined(stage, joined(stage, first, second, by), third, by),
            Catch::Matchers::RangeEquals(joined(stage, first, joined(stage, second, third, by), by), test::Tolerance{.absolute = 0, .relative = 4e-6}));
    });
}

// --- [PLACES]

TEST_CASE("Colored glass tints what lies within its own extent, by its frame or pixel for pixel, on a finished picture or a clear one", "[gpu][color]") {
    constexpr std::array page{0.5F, 0.25F, 0.125F, 1.0F};
    constexpr std::array glow{0.125F, 0.25F, 0.5F, 1.0F};
    constexpr std::array dye{0.25F, 0.5F, 1.0F, 1.0F};
    constexpr float passed = rec709.x * dye[0] + rec709.y * dye[1] + rec709.z * dye[2];
    const auto placed = GENERATE(false, true);
    const auto onto = GENERATE(0U, 1U);
    CAPTURE(placed, onto);
    const auto beneath = onto != 0U ? page : std::array<float, 4>{};
    const std::array tinted{glow[0] + dye[0] * beneath[0], glow[1] + dye[1] * beneath[1], glow[2] + dye[2] * beneath[2], 1 - passed + passed * beneath[3]};
    test::metal::with_stage(4U, 1U, [&](const Operation_stage& stage) {
        const auto finished = stage.solid(page);
        auto glass = placed ? framed(-3, -0.5F) : laid();
        glass.transmission.handle = 2U;
        const imaging_layers stack{.layers = &glass, .layer_count = 1U, .onto = onto};
        stage.run(imaging_layers_plan,
            stack,
            {.role = imaging_layers_role_picture, .object = finished},
            test::metal::supplied(imaging_layers_role_laid, std::array{stage.solid({.width = 2U, .height = 1U}, glow), stage.solid({.width = 2U, .height = 1U}, dye)}));
        stage.each_pixel(test::metal::texels(finished), [&](std::uint32_t x, std::uint32_t, const std::array<float, 4>& pixel) {
            CAPTURE(x);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals((x >= 2U) == placed ? tinted : beneath, test::Tolerance{.absolute = 1e-6}));
        });
    });
}

TEST_CASE("A key on the canvas sees what the layers below laid, and a ramp on a title stays with the title", "[gpu][color]") {
    constexpr std::array dark{0.1F, 0.1F, 0.1F, 1.0F};
    constexpr std::array lamp{0.9F, 0.9F, 0.9F, 1.0F};
    constexpr std::array ink{1.0F, 0.0F, 0.0F, 1.0F};
    constexpr std::array shown{lamp, lamp, lamp, ink, dark, dark, dark, ink};
    const auto lit = chained(picture_field(nil), window_key(1U, imaging_measure_light, 0.5F, INFINITY));
    const auto right = chained(field_ramp{.shape = field_ramp_shape_linear, .past = field_repeat_continued, .basis = field_basis_piece, .start = {}, .end = {.x = 1, .y = 0, .z = 0}},
        window_key(1U, imaging_measure_red, 0, INFINITY, 0, shading_color_alpha_opaque));
    const auto title = [](float across, std::uint32_t chain) static {
        auto layer = framed(across, -0.5F);
        layer.picture.handle = 2U;
        layer.fields = chain;
        return layer;
    };
    test::metal::with_stage(shown.size(), 1U, [&](const Operation_stage& stage) {
        const auto drawn = stacked(stage,
            std::array{laid(), title(-4, 1U), title(-7, 2U)},
            stage.solid(dark),
            {stage.solid({.width = 4U, .height = 1U}, lamp), stage.solid({.width = 2U, .height = 1U}, ink)},
            std::array<const void*, 2>{lit.data(), right.data()});
        CHECK_THAT(drawn | std::views::join, Catch::Matchers::RangeEquals(shown | std::views::join, test::Tolerance{.absolute = 1e-6}));
    });
}

}
