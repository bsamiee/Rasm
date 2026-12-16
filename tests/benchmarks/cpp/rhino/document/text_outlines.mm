#include <benchmark/state.h>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <string_view>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/document/annotation.h"
#include "rhino/values/errors.h"
#include "rhino/values/interop.hpp"
#include "rhino/values/records.h"

namespace rasm::bench::document {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::u16string_view corpus{u"Sphinx of black quartz, judge my vow 0123456789 Ångström été "};
constexpr double text_height = 10.0;
constexpr double micrometres_per_unit = 1000.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto text_of(std::size_t characters, Deterministic_lcg& lcg) -> std::vector<std::uint16_t> {
    const std::size_t start = lcg.next_index(corpus.size());
    return std::views::indices(characters) | std::views::transform([start](std::size_t index) { return std::uint16_t{corpus[(start + index) % corpus.size()]}; }) | std::ranges::to<std::vector>();
}

auto area_of(const ON_Mesh& mesh) -> double {
    return std::ranges::fold_left(std::views::indices(mesh.FaceCount()), 0.0, [&mesh](double area, int face) {
        const auto& corners = mesh.m_F[face].vi;
        const ON_3dPoint origin = mesh.Vertex(corners[0]);
        return area + (0.5 * ON_CrossProduct(mesh.Vertex(corners[1]) - origin, mesh.Vertex(corners[2]) - origin).Length());
    });
}

auto expected_glyphs(const ON_Mesh& mesh, const rasm_rhino_glyph_mesh_metrics& metrics, std::size_t characters) -> bool {
    const ON_BoundingBox box = mesh.BoundingBox();
    return mesh.FaceCount() > 0 && metrics.errors == 0U && std::fabs(area_of(mesh) - metrics.triangle_area) <= 1.0e-4 * metrics.triangle_area
           && std::fabs(metrics.triangle_area - metrics.boundary_area) <= 0.1 * metrics.boundary_area && box.m_min.y >= -text_height && box.m_max.y <= 1.5 * text_height
           && box.m_max.x >= 0.25 * text_height * static_cast<double>(characters);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto text_mesh_create(benchmark::State& state) -> void {
    const auto characters = static_cast<std::size_t>(state.range(0));
    const double tolerance = static_cast<double>(state.range(1)) / micrometres_per_unit;
    Deterministic_lcg lcg{document_seed ^ static_cast<std::uint32_t>(characters)};
    const auto units = text_of(characters, lcg);
    ON_Mesh mesh;
    rasm_rhino_glyph_mesh_metrics metrics{};
    rhino::values::Text_rows texts;
    const auto& face = ON_Font::Default;
    const rasm_rhino_typeface font{
        .family = texts.view(face.FamilyName()),
        .weight = static_cast<std::uint32_t>(face.FontWeight()),
        .style = static_cast<std::uint32_t>(face.FontStyle()),
        .stretch = static_cast<std::uint32_t>(face.FontStretch()),
        .underlined = face.IsUnderlined(),
        .strikeout = face.IsStrikethrough(),
        .reserved = {}
    };
    const auto last = measure(state, [&] { return rasm_rhino_text_mesh_create(&font, rasm_rhino_text{.units = units.data(), .count = units.size()}, text_height, tolerance, &mesh, &metrics); });
    verify_oracle(state, last == rasm_rhino_status_done && expected_glyphs(mesh, metrics, characters), "rasm_rhino_text_mesh_create mesh disagrees with its area metrics or text extent");
    processed(state, static_cast<std::int64_t>(characters), characters * sizeof(std::uint16_t));
}

}
