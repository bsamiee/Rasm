#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <cstddef>
#include <string_view>
#include <type_traits>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/viewport/model.h"
#include "graphics/viewport/plans.h"

namespace graphics::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Record>
auto refuses(std::size_t (*planner)(const Record*, const scheduling_request*, void*, std::size_t, scheduling_refusal*), const std::type_identity_t<Record>& record, std::string_view control) -> void {
    constexpr scheduling_request request{.width = 32U, .height = 32U};
    scheduling_refusal refusal{};
    CHECK(planner(&record, &request, nullptr, 0UZ, &refusal) == 0UZ);
    CHECK(graphics::scheduling::spelled(refusal.control) == control);
}

template <typename... Records>
auto refuse_camera(const shading_camera_view& camera, std::size_t (*... planners)(const Records*, const scheduling_request*, void*, std::size_t, scheduling_refusal*)) -> void {
    (refuses(planners, {.camera = camera}, "camera.camera.lens"), ...);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every plan that takes a surface for flat refuses a lens that bends it, by name", "[viewport]") {
    const auto lens = GENERATE(shading_camera_lens{.kind = shading_camera_projection_fisheye}, shading_camera_lens{.kind = shading_camera_projection_rectilinear, .distortion = {.k1 = 0.1F}});
    CAPTURE(lens.kind);
    const shading_camera_view camera{.camera = {.lens = lens}};
    const viewport_section section{.camera = camera};
    refuses(viewport_model_plan, {.section = section}, "section.camera.camera.lens");
    refuses(viewport_drawing_plan, {.lines = {.section = section}}, "lines.section.camera.camera.lens");
    refuses(viewport_measure_plan, {.measure = {.camera = camera}}, "measure.camera.camera.lens");
    refuses(viewport_tone_plan, {.table = {.camera = camera}}, "table.camera.camera.lens");
    refuses(viewport_mark_plan, {.marks = {.camera = camera}}, "marks.camera.camera.lens");
    refuses(viewport_texture_plan, {.texture = {.camera = camera}}, "texture.camera.camera.lens");
    refuse_camera(camera, viewport_normal_plan, viewport_relief_plan, viewport_occlusion_plan, viewport_shadow_plan, viewport_reflection_plan);
}

TEST_CASE("A count of rows that were not handed over is refused by name", "[viewport]") {
    const shading_camera_view camera{.camera = {.lens = {.kind = shading_camera_projection_orthographic}}};
    refuses(viewport_drawing_plan, {.lines = {.section = {.camera = camera}, .bodies = 1U, .edges = 1U, .vertices = 1U, .pens = 1U, .levels = 1U}}, "lines.levels");
    refuses(viewport_model_plan, {.section = {.camera = camera}, .bodies = 1U, .batch_count = 1U}, "batch_count");
    refuses(viewport_measure_plan, {.measure = {.camera = camera, .lamps = 1U}}, "measure.lamps");
    refuses(viewport_tone_plan, {.table = {.camera = camera, .shininess = 1U, .colors = 1U}}, "table.colors");
    refuses(viewport_terrain_plan, {.exposure = {.suns = 1U}, .columns = 1U, .rows = 1U}, "exposure.suns");
}

}
