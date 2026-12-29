#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <functional>
#include <memory>
#include <span>
#include <vector>

#include "graphics/imaging/film/burn.h"
#include "graphics/imaging/film/damage.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/light_leaks.h"
#include "graphics/imaging/film/photograph.h"
#include "graphics/imaging/presets.h"
#include "metal/runner.hxx"
#include "workloads.hxx"

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 3> moments{4, 11, 20};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto photographed(const benchmark::State&, float wear, const std::vector<imaging_film_marks>& marks) -> Work {
    struct Shot {
        std::vector<imaging_film_marks> marks;
        std::array<imaging_film_marks, 2> dirt{imaging_film_marks_gate_hair, imaging_film_marks_gate_dust};
        imaging_film_damage damage{imaging_film_damage_print};
        imaging_film_gate gate{imaging_film_gate_projector};
        imaging_light_leak leak{imaging_light_leak_camera_back};
        imaging_film_photograph photograph{
            .process = imaging_film_process_daylight, .gauge = imaging_film_gauge_super35, .camera = {.grain = {.x = 1.0F, .y = 1.0F, .z = 1.0F}}, .print = {.grain = {.x = 1.0F, .y = 1.0F, .z = 1.0F}}
        };
    };

    const auto shot = std::make_shared<Shot>(Shot{.marks = marks});
    const bool old = wear > 0.0F;
    auto& photograph = shot->photograph;
    shot->damage.marking.amount = wear;
    photograph.print.damage = old ? &shot->damage : nullptr;
    photograph.print.wear = {.marks = shot->marks.data(), .mark_count = shot->marks.size()};
    photograph.showing = old ? imaging_film_passage{.gate = &shot->gate, .wear = {.marks = shot->dirt.data(), .mark_count = shot->dirt.size()}} : imaging_film_passage{};
    photograph.leaks = &shot->leak;
    photograph.leak_count = old ? 1U : 0U;
    return {
        .plan = {imaging_film_plan, std::shared_ptr<const imaging_film_photograph>{shot, &shot->photograph}},
        .given = {{.role = imaging_film_role_scene, .content = evenly(Texel::of(0.18F, 0.18F, 0.18F))}},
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
    const auto frame = std::span{frames}.first(1U);
    const std::vector scattered{imaging_film_marks_dust, imaging_film_marks_lint, imaging_film_marks_scratches, imaging_film_marks_abrasion};
    const auto add = [frame](const char* name, float wear, const std::vector<imaging_film_marks>& marks) { register_plan(name, std::bind_back(photographed, wear, marks), frame); };
    add("imaging/film/clean", 0.0F, {});
    add("imaging/film/worn", 1.0F, scattered);
    add("imaging/film/crowded", 10.0F, scattered);
    add("imaging/film/moldy", 4.0F, {imaging_film_marks_mold});
    register_plan("imaging/film/burn", burnt, frame, Parameter{.name = "seconds", .values = moments});
}

}
