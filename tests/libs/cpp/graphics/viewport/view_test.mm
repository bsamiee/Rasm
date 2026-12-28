#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <string>

extern "C" {
#include "graphics/scheduling/plan.h"
#include "graphics/shading/camera.h"
#include "graphics/viewport/lines.h"
#include "graphics/viewport/marks.h"
#include "graphics/viewport/measures.h"
#include "graphics/viewport/model.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/terrain.h"
#include "graphics/viewport/textures.h"
#include "graphics/viewport/tones.h"
#include "graphics/viewport/visibility.h"
}

#include "graphics/scheduling/plan.hxx"

namespace graphics::viewport {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

auto refused(auto planner, const auto& record) -> std::string {
    const scheduling_request request{.width = 32, .height = 32, .kept = 0, .held = 0, .wanted = 0};
    scheduling_refusal refusal{};
    CHECK(planner(&record, &request, nullptr, 0, &refusal) == 0);
    return graphics::scheduling::spelled(refusal.control);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every plan that takes a surface for flat refuses a lens that bends it, by name", "[viewport]") {
    const auto lens = GENERATE(shading_camera_lens{.kind = shading_camera_projection_fisheye}, shading_camera_lens{.kind = shading_camera_projection_rectilinear, .distortion = {.k1 = 0.1F}});
    CAPTURE(lens.kind);
    const shading_camera_view camera{.camera = {.lens = lens}};
    const viewport_section section{.camera = camera};
    CHECK(refused(viewport_model_plan, viewport_model{.section = section}) == "section.camera.camera.lens");
    CHECK(refused(viewport_drawing_plan, viewport_drawing{.lines = {.section = section}}) == "lines.section.camera.camera.lens");
    CHECK(refused(viewport_measure_plan, viewport_measuring{.measure = {.camera = camera}}) == "measure.camera.camera.lens");
    CHECK(refused(viewport_normal_plan, viewport_normal_fit{.camera = camera}) == "camera.camera.lens");
    CHECK(refused(viewport_tone_plan, viewport_toning{.table = {.camera = camera}}) == "table.camera.camera.lens");
    CHECK(refused(viewport_relief_plan, viewport_relief{.camera = camera}) == "camera.camera.lens");
    CHECK(refused(viewport_mark_plan, viewport_marking{.marks = {.camera = camera}}) == "marks.camera.camera.lens");
    CHECK(refused(viewport_texture_plan, viewport_texturing{.texture = {.camera = camera}}) == "texture.camera.camera.lens");
    CHECK(refused(viewport_occlusion_plan, viewport_occlusion{.camera = camera}) == "camera.camera.lens");
    CHECK(refused(viewport_shadow_plan, viewport_shadow{.camera = camera}) == "camera.camera.lens");
    CHECK(refused(viewport_reflection_plan, viewport_reflection{.camera = camera}) == "camera.camera.lens");
}

TEST_CASE("A count of rows that were not handed over is refused by name", "[viewport]") {
    const shading_camera_view camera{.camera = {.lens = {.kind = shading_camera_projection_orthographic}}};
    CHECK(refused(viewport_drawing_plan, viewport_drawing{.lines = {.section = {.camera = camera}, .bodies = 1, .edges = 1, .vertices = 1, .pens = 1, .levels = 1}}) == "lines.levels");
    CHECK(refused(viewport_model_plan, viewport_model{.section = {.camera = camera}, .bodies = 1, .batch_count = 1}) == "batch_count");
    CHECK(refused(viewport_measure_plan, viewport_measuring{.measure = {.camera = camera, .lamps = 1}}) == "measure.lamps");
    CHECK(refused(viewport_tone_plan, viewport_toning{.table = {.camera = camera, .shininess = 1, .colors = 1}}) == "table.colors");
    CHECK(refused(viewport_terrain_plan, viewport_terrain_view{.exposure = {.suns = 1}, .columns = 1, .rows = 1}) == "exposure.suns");
}

}
