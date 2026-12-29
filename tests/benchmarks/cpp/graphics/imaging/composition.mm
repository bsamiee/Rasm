#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

#include "graphics/imaging/color/layers.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/fields/values.h"
#include "metal/runner.hxx"
#include "workloads.hxx"

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> stack_heights{1, 8};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto picture_at(std::string_view path = {}) -> field_picture {
    return {
        .picture = {.texture = nullptr, .path = path.data(), .content = field_picture_content_data, .form = field_picture_form_single, .slot = 0U},
        .sides = {shading_texture_wrap_clamp, shading_texture_wrap_clamp, shading_texture_wrap_clamp},
        .fit = shading_picture_fit_stretched,
        .sampling = field_sampling_nearest
    };
}

constexpr auto key(std::uint32_t source, imaging_measure measure, float low, float high, shading_color_alpha alpha) -> imaging_key {
    return {
        .source = source, .measure = measure, .alpha = alpha, .light = {.rgb = {.x = 0.25F, .y = 0.5F, .z = 0.25F}}, .answer = imaging_key_answer_window, .low = low, .high = high, .softness = 0.02F
    };
}

constexpr auto both(std::uint32_t first, std::uint32_t second) -> field_combination {
    return {.operation = field_operation_product, .first = first, .second = second, .first_lane = field_lane_x, .second_lane = field_lane_x, .mask_lane = field_lane_x, .share = 1.0F};
}

auto face_nearby() -> std::vector<std::byte> {
    constexpr auto canvas = picture_at();
    constexpr auto hue = key(1U, imaging_measure_hue, -0.05F, 0.15F, shading_color_alpha_straight);
    constexpr auto level = key(1U, imaging_measure_light, 0.1F, 0.9F, shading_color_alpha_straight);
    constexpr auto colored = both(2U, 3U);
    constexpr auto meters = picture_at("depth");
    constexpr auto near = key(5U, imaging_measure_distance, 1.0F, 4.0F, shading_color_alpha_opaque);
    constexpr auto held = both(4U, 6U);
    const std::array nodes{
        field_node{.type = field_kind_picture, .record = &canvas},
        field_node{.type = field_kind_added, .record = &hue},
        field_node{.type = field_kind_added, .record = &level},
        field_node{.type = field_kind_combination, .record = &colored},
        field_node{.type = field_kind_picture, .record = &meters},
        field_node{.type = field_kind_added, .record = &near},
        field_node{.type = field_kind_combination, .record = &held}
    };
    constexpr auto result = std::uint32_t{nodes.size()};
    const field_graph graph{.fields = nodes.data(), .field_count = nodes.size(), .results = &result, .result_count = 1U, .added = imaging_key_type(), .added_count = 1U};
    const auto lower = [&](std::span<std::byte> room) {
        const field_storage storage{.bytes = room.data(), .capacity = room.size()};
        return field_graph_lower(&graph, &storage).bytes;
    };
    std::vector<std::byte> chain(lower({}));
    chain.resize(lower(chain));
    return chain;
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto selected(const benchmark::State& state) -> Work {
    struct Selection {
        std::vector<std::byte> chain;
        imaging_selection selection;
    };

    const auto width = extent_of(state).width;
    const auto made = std::make_shared<Selection>(Selection{.chain = face_nearby()});
    made->selection.fields = made->chain.data();
    return {
        .plan = {imaging_selection_plan, std::shared_ptr<const imaging_selection>{made, &made->selection}},
        .given =
            {{.role = imaging_selection_role_picture, .content = evenly(Texel::of(0.6F, 0.35F, 0.25F))},
                {.role = imaging_selection_role_followed, .content = [width](std::uint32_t x, std::uint32_t) { return Texel::of(x < width / 2U ? 2.0F : 9.0F, 0.0F, 0.0F); }}},
        .wanted = imaging_selection_role_matte,
        .expected = [width](std::span<const Texel> texels) {
            return std::ranges::all_of(std::views::enumerate(texels), [width](const auto& row) {
                const auto& [at, texel] = row;
                return std::equal_to{}(texel.lanes[0], static_cast<std::size_t>(at) % width < width / 2U ? _Float16{1} : _Float16{0});
            });
        }
    };
}

auto titled(const benchmark::State& state) -> Work {
    struct Stack {
        std::vector<imaging_layer> panes;
        imaging_layers layers;
    };

    constexpr auto columns = 8U;
    constexpr auto reduction = 4.0F;
    constexpr auto ground = 0.2F;
    constexpr auto title = 0.8F;
    const auto [width, height] = extent_of(state);
    const auto pane = [width, height](std::uint32_t index) {
        const auto across = (static_cast<float>(index % columns) + 0.5F) / static_cast<float>(columns);
        const auto row = index / columns;
        const auto down = (static_cast<float>(row) + 0.5F) / static_cast<float>(columns);
        return imaging_layer{
            .picture = {.handle = 1U},
            .mask = {.handle = 2U},
            .blending = {.mode = shading_blend_mode_normal, .space = shading_blend_space_scene_linear, .white = 1.0F, .grey = 0.18F, .luminance = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}},
            .opacity = 0.78F,
            .alpha = shading_blend_operator_source_over,
            .placed = 1U,
            .corner = 24.0F,
            .frame = {.rows = {{reduction, 0.0F}, {0.0F, reduction}, {-reduction * across * static_cast<float>(width), -reduction * down * static_cast<float>(height)}}},
            .crop_middle = {0.5F, 0.5F},
            .crop_size = {1.0F, 1.0F}
        };
    };
    const auto stack = std::make_shared<Stack>(Stack{.panes = std::views::indices(40U) | std::views::transform(pane) | std::ranges::to<std::vector>()});
    stack->layers = {.layers = stack->panes.data(), .layer_count = stack->panes.size()};
    return {
        .plan = {imaging_layers_plan, std::shared_ptr<const imaging_layers>{stack, &stack->layers}},
        .given =
            {{.role = imaging_layers_role_ground, .content = evenly(Texel::of(ground, ground, ground))},
                {.role = imaging_layers_role_laid, .content = evenly(Texel::of(title, title, title))},
                {.role = imaging_layers_role_laid + 1U, .content = evenly(Texel::of(1.0F, 1.0F, 1.0F))}},
        .wanted = imaging_layers_role_picture,
        .expected = [](std::span<const Texel> texels) static {
            const auto [least, most] = std::ranges::minmax(texels | std::views::transform([](const Texel& texel) static { return float{texel.lanes[1]}; }));
            return least >= ground - 0.01F && least <= ground + 0.01F && most > 0.6F && most <= title + 0.01F;
        }
    };
}

auto stacked(const benchmark::State& state, shading_blend_mode mode) -> Work {
    struct Stack {
        std::vector<imaging_layer> pictures;
        imaging_layers layers;
    };

    constexpr auto opacity = 0.75F;
    constexpr auto ground = 0.2F;
    constexpr auto light = 0.8F;
    const auto count = static_cast<std::size_t>(state.range(2));
    const auto stack = std::make_shared<Stack>(Stack{
        .pictures = std::vector(count,
            imaging_layer{
                .picture = {.handle = 1U},
                .blending = {.mode = mode, .space = shading_blend_space_scene_linear, .white = 1.0F, .grey = 0.18F, .luminance = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}},
                .opacity = opacity,
                .alpha = shading_blend_operator_source_over,
                .crop_middle = {0.5F, 0.5F},
                .crop_size = {1.0F, 1.0F}
            })
    });
    stack->layers = {.layers = stack->pictures.data(), .layer_count = stack->pictures.size()};
    const auto left = (light - ground) * std::pow(1.0F - opacity, static_cast<float>(count));
    return {
        .plan = {imaging_layers_plan, std::shared_ptr<const imaging_layers>{stack, &stack->layers}},
        .given = {{.role = imaging_layers_role_ground, .content = evenly(Texel::of(ground, ground, ground))}, {.role = imaging_layers_role_laid, .content = evenly(Texel::of(light, light, light))}},
        .wanted = imaging_layers_role_picture,
        .expected = unchanged(Texel::of(light - left, light - left, light - left))
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_composition() -> void {
    const auto frame = std::span{frames}.first(1U);
    register_plan("imaging/masks/selection", selected, frame);
    register_plan("imaging/color/titles", titled, frame);
    const Parameter pictures{.name = "pictures", .values = stack_heights};
    register_plan("imaging/color/layers/normal", std::bind_back(stacked, shading_blend_mode_normal), frame, pictures);
    register_plan("imaging/color/layers/luminosity", std::bind_back(stacked, shading_blend_mode_luminosity), frame, pictures);
}

}
