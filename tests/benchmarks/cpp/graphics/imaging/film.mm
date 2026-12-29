#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <format>
#include <functional>
#include <span>
#include <string_view>

#include "data/parameters/vectors.h"
#include "graphics/imaging/film/damage.h"
#include "graphics/imaging/film/photograph.h"
#include "graphics/imaging/presets.h"
#include "metal/runner.hxx"
#include "workloads.hxx"

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 3> moments{4, 11, 20};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto photographed(const benchmark::State&, float wear, std::span<const imaging_film_marks> marks, std::span<const imaging_film_marks> dirt) -> Work {
    auto damage = imaging_film_damage_print;
    damage.marking.amount = wear;
    return {
        .plan =
            {imaging_film_plan,
                damage,
                [marks, dirt](const imaging_film_damage& held) {
                    constexpr packed_float3 grain{.x = 1.0F, .y = 1.0F, .z = 1.0F};
                    const bool worn = held.marking.amount > 0.0F;
                    return imaging_film_photograph{
                        .process = imaging_film_process_daylight,
                        .gauge = imaging_film_gauge_super35,
                        .camera = {.grain = grain},
                        .print = {.grain = grain, .damage = worn ? &held : nullptr, .wear = {.marks = marks.data(), .mark_count = marks.size()}},
                        .showing = worn ? imaging_film_passage{.gate = &imaging_film_gate_projector, .wear = {.marks = dirt.data(), .mark_count = dirt.size()}} : imaging_film_passage{},
                        .leaks = &imaging_light_leak_camera_back,
                        .leak_count = worn
                    };
                }},
        .given = {{.role = imaging_film_role_scene, .content = evenly(0.18F)}},
        .wanted = imaging_film_role_picture,
        .expected = [](std::span<const Texel> texels) static {
            const auto light = mean_of(texels);
            return light > 0.04 && light < 0.8 && varied(texels);
        }
    };
}

auto burnt(const benchmark::State& state) -> Work {
    const auto [width, height] = extent_of(state);
    const auto lit = [](std::uint32_t x, std::uint32_t y) static { return x / 160U % 3U == 1U && y / 160U % 3U == 1U ? Texel::of(0.6F, 0.55F, 0.4F) : Texel::of(0.004F, 0.003F, 0.006F); };
    return {
        .plan = {imaging_film_burn_plan, imaging_film_burning_shown(imaging_film_burn_stuck_frame, {}, imaging_film_gauge_super8, width, height, static_cast<double>(state.range(2)))},
        .given = {{.role = imaging_film_burn_role_picture, .content = lit}},
        .wanted = imaging_film_burn_role_transmitted,
        .expected = [](std::span<const Texel> texels) static { return varied(texels) && std::ranges::any_of(texels, [](const Texel& texel) static { return texel.lanes[0] > _Float16{0.3F}; }); }
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_film() -> void {
    const std::array scattered{imaging_film_marks_dust, imaging_film_marks_lint, imaging_film_marks_scratches, imaging_film_marks_abrasion};
    const auto add = [](std::string_view name, float wear, const auto& marks) static {
        register_plan(std::format("imaging/film/{}", name), std::bind_back(photographed, wear, marks, std::array{imaging_film_marks_gate_hair, imaging_film_marks_gate_dust}), frame);
    };
    add("clean", 0.0F, std::array<imaging_film_marks, 0>{});
    add("worn", 1.0F, scattered);
    add("crowded", 10.0F, scattered);
    add("moldy", 4.0F, std::array{imaging_film_marks_mold});
    register_plan("imaging/film/burn", burnt, frame, Parameter{.name = "seconds", .values = moments});
}

}
