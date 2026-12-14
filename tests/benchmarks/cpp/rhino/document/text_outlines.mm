#include <benchmark/state.h>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <string>
#include <string_view>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/core/runtime.h"
#include "rhino/document/document.h"

namespace rasm::bench::document {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::wstring_view corpus{L"Sphinx of black quartz, judge my vow 0123456789 Ångström été "};
constexpr double text_height = 10.0;
constexpr double micrometres_per_unit = 1000.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto text_of(std::size_t characters, Deterministic_lcg& lcg) -> ON_wString {
    const std::size_t start = lcg.next_index(corpus.size());
    const auto text = std::views::indices(characters) | std::views::transform([start](std::size_t index) { return corpus[(start + index) % corpus.size()]; }) | std::ranges::to<std::wstring>();
    return ON_wString{text.c_str(), static_cast<int>(text.size())};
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

[[gnu::aligned(128)]] auto text_meshes_read(benchmark::State& state) -> void {
    const auto characters = static_cast<std::size_t>(state.range(0));
    const double tolerance = static_cast<double>(state.range(1)) / micrometres_per_unit;
    Deterministic_lcg lcg{document_seed ^ static_cast<std::uint32_t>(characters)};
    const ON_wString text = text_of(characters, lcg);
    ON_Mesh mesh;
    rasm_rhino_glyph_mesh_metrics metrics{};
    const auto last = measure(state, [&] { return rasm_rhino_document_text_meshes_read(&ON_Font::Default, &text, text_height, tolerance, &mesh, &metrics); });
    verify_oracle(state, last == rasm_rhino_status_done && expected_glyphs(mesh, metrics, characters), "rasm_rhino_document_text_meshes_read mesh disagrees with its area metrics or text extent");
    processed(state, static_cast<std::int64_t>(characters), static_cast<std::int64_t>(characters * sizeof(wchar_t)));
}

}
