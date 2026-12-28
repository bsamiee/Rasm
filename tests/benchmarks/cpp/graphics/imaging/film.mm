#import <Metal/Metal.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <utility>

#include "graphics/scheduling/plan.hpp"
#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "plans.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/film/burn.h"
#include "graphics/imaging/film/damage.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/light_leaks.h"
#include "graphics/imaging/film/presets.h"
#include "graphics/imaging/film/stocks.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Record, std::size_t Count>
struct Marked {
    Record record;
    std::array<Film_marks, Count> marks;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto shown_frame(const Extent& extent) -> Film_frame { return film_frame_shown(film_gauge_super35, extent.width, extent.height, 1.0); }

template <typename Record, std::size_t Count>
auto marked_pass(const Compute_harness& harness, const benchmark::State& state, std::string entry, Record record, const std::array<Film_marks, Count>& marks)
    -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    record.marking.frame = shown_frame(extent);
    record.marking.marks = Count;
    return harness.upload(std::views::single(Marked{record, marks})).and_then([&](id<MTLBuffer> bytes) {
        return filter_of(harness, extent, {.entry = std::move(entry), .buffers = {{.index = 0, .buffer = bytes}}}, {.alpha = metal_pixel_alpha_premultiplied});
    });
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto worn_print(float amount) {
    return [amount](const Compute_harness& harness, const benchmark::State& state) {
        const Film_damage damage{
            .marking = {.amount = amount, .lamp = {0.6F, 0.4F}, .defocus = 0.3F}, .unevenness = 0.02F, .unevenness_size = 9000.0F, .depths = film_dye_depths(film_stock_vision_2383), .pictured = 1U
        };
        return marked_pass(harness, state, "imaging_film_damage", damage, std::array{film_marks_dust, film_marks_lint, film_marks_scratches, film_marks_abrasion});
    };
}

auto moldy_print(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Film_damage damage{.marking = {.amount = 4.0F, .defocus = 0.3F}, .depths = film_dye_depths(film_stock_vision_2383), .pictured = 1U};
    return marked_pass(harness, state, "imaging_film_damage", damage, std::array{film_marks_mold});
}

auto projector_gate(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    return marked_pass(harness, state, "imaging_film_gate", film_gate_projector, std::array{film_marks_gate_hair, film_marks_gate_dust});
}

auto light_leak(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    auto leak = light_leak_camera_back;
    leak.frame = shown_frame(extent);
    return lift(
        [&](id<MTLBuffer> leaks, id<MTLBuffer> count) {
            return filter_of(harness, extent, {.entry = "imaging_light_leak", .buffers = {{.index = 0, .buffer = leaks}, {.index = 1, .buffer = count}}}, {.alpha = metal_pixel_alpha_premultiplied});
        },
        harness.upload(std::views::single(leak)),
        harness.upload(std::views::single(std::uint32_t{1})));
}

auto sought_burn(double seconds) {
    return [seconds](const benchmark::State& state) {
        const auto lit = [](std::uint32_t x, std::uint32_t y) static { return x / 160U % 3U == 1U && y / 160U % 3U == 1U ? texel_of(0.6F, 0.55F, 0.4F) : texel_of(0.004F, 0.003F, 0.006F); };
        const auto extent = extent_of(state);
        return Work{
            .planner = graphics::scheduling::planner_of<imaging_film_burn_plan>,
            .record = std::make_shared<Imaging_film_burning>(imaging_film_burning_shown(imaging_film_burn_stuck_frame, {}, film_gauge_super8, extent.width, extent.height, seconds)),
            .picture = imaging_film_burn_role_transmitted,
            .given = {{.role = imaging_film_burn_role_picture, .texel = lit}},
            .holds = [](std::span<const Texel> texels) static { return std::ranges::any_of(texels, [](const Texel& texel) static { return texel.lanes[0] > _Float16{0.3F}; }); }
        };
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_film(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    register_workload(context, "imaging/film/damage", worn_print(1.0F));
    register_workload(context, "imaging/film/damage/crowded", worn_print(10.0F));
    register_workload(context, "imaging/film/mold", moldy_print);
    register_workload(context, "imaging/film/gate", projector_gate);
    register_workload(context, "imaging/film/light_leak", light_leak);
    sized(register_plan("imaging/film/burn/glowing", sought_burn(4.0)), resolutions);
    sized(register_plan("imaging/film/burn/blistered", sought_burn(11.0)), resolutions);
    sized(register_plan("imaging/film/burn/open", sought_burn(20.0)), resolutions);
}

}
