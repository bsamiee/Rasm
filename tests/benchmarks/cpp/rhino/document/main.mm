#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <flat_map>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "rhino/document/annotation.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/host.hpp"

namespace bench::document {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t document_seed = 0x243F6A88U;
constexpr std::u16string_view corpus{u"Sphinx of black quartz, judge my vow\n0123456789 Ångström été\n"};
constexpr double text_height = 10.0;
constexpr double micrometres_per_unit = 1000.0;

// --- [MODELS] --------------------------------------------------------------------------

struct Glyph_face {
    std::reference_wrapper<const ON_FontGlyph> glyph;
    std::reference_wrapper<const ON_Font> face;
};

struct Glyph_totals {
    int vertices{};
    int faces{};
    double boundary_area{};
    double triangle_area{};
    std::uint32_t errors{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto text_of(std::size_t characters, Deterministic_lcg& lcg) -> std::vector<std::uint16_t> {
    const std::size_t start = lcg.next_index(corpus.size());
    return std::views::indices(characters) | std::views::transform([start](std::size_t index) { return std::uint16_t{corpus[(start + index) % corpus.size()]}; }) | std::ranges::to<std::vector>();
}

auto triangulate(Glyph_face entry, double height, double tolerance) -> Glyph_totals {
    const double scale = entry.face.get().FontUnitFontMetrics().GlyphScale(height);
    ON_Outline outline;
    ON_SimpleArray<ON_2dPoint> vertices;
    ON_SimpleArray<ON_3udex> triangles;
    ONX_ErrorCounter errors;
    Glyph_totals shape{};
    const bool outlined = entry.glyph.get().GetOutline(false, outline);
    const bool meshed = outlined && (outline.FigureCount() == 0U || outline.GetOutlineMesh(tolerance / scale, scale, vertices, triangles, &shape.boundary_area, &shape.triangle_area, &errors) > 0U);
    shape.vertices = meshed ? vertices.Count() : -1;
    shape.faces = meshed ? triangles.Count() : -1;
    shape.boundary_area *= scale * scale;
    shape.triangle_area *= scale * scale;
    shape.errors = errors.ErrorCount();
    return shape;
}

auto expected_mesh(const ON_Font& font, std::span<const std::uint16_t> units, double height, double tolerance) -> Glyph_totals {
    const auto wide = units | std::views::transform([](std::uint16_t unit) static { return static_cast<wchar_t>(unit); }) | std::ranges::to<std::wstring>();
    const ON_wString source{wide.c_str(), static_cast<int>(wide.size())};
    ON_SimpleArray<const ON_FontGlyph*> glyphs;
    ON_TextBox bounds;
    ON_FontGlyph::GetGlyphList(source, &font, ON_UnicodeCodePoint::ON_LineFeed, glyphs, bounds);
    auto rendered = std::views::indices(glyphs.Count()) | std::views::transform([&glyphs](int index) -> std::optional<Glyph_face> {
        const auto* const glyph = glyphs[index];
        const auto* const placed = glyph != nullptr && !glyph->IsEndOfLineCodePoint() ? glyph->RenderGlyph(true) : nullptr;
        const auto* const owner = placed == nullptr ? nullptr : placed->Font();
        return owner != nullptr ? std::optional{Glyph_face{.glyph = *placed, .face = *owner}} : std::nullopt;
    }) | std::views::join;
    std::flat_map<const ON_FontGlyph*, Glyph_totals> outlines;
    Glyph_totals totals{};
    std::ranges::for_each(rendered, [&](Glyph_face entry) {
        const auto found = outlines.find(&entry.glyph.get());
        const Glyph_totals shape = found != outlines.end() ? found->second : outlines.emplace(&entry.glyph.get(), triangulate(entry, height, tolerance)).first->second;
        totals.vertices += shape.vertices;
        totals.faces += shape.faces;
        totals.boundary_area += shape.boundary_area;
        totals.triangle_area += shape.triangle_area;
        totals.errors += shape.errors;
    });
    return totals;
}

auto area_of(const ON_Mesh& mesh) -> double {
    return std::ranges::fold_left(std::views::indices(mesh.FaceCount()), 0.0, [&mesh](double area, int face) {
        const auto& corners = mesh.m_F[face].vi;
        const ON_3dPoint origin = mesh.Vertex(corners[0]);
        return area + (0.5 * ON_CrossProduct(mesh.Vertex(corners[1]) - origin, mesh.Vertex(corners[2]) - origin).Length());
    });
}

auto is_multiline(std::span<const std::uint16_t> units) -> bool {
    const auto newline = std::ranges::find(units, std::uint16_t{u'\n'});
    return newline != units.end() && std::ranges::any_of(std::ranges::subrange{std::ranges::next(newline), units.end()}, [](std::uint16_t unit) static {
        return unit != std::uint16_t{u' '} && unit != std::uint16_t{u'\n'};
    });
}

[[gnu::aligned(128)]] auto text_mesh_create(benchmark::State& state) -> void {
    const auto characters = static_cast<std::size_t>(state.range(0));
    const double tolerance = static_cast<double>(state.range(1)) / micrometres_per_unit;
    Deterministic_lcg lcg{document_seed ^ static_cast<std::uint32_t>(characters)};
    const auto units = text_of(characters, lcg);
    ON_Mesh mesh;
    rhino_glyph_mesh_metrics metrics{};
    rhino::values::Text_rows texts;
    const rhino_typeface font{
        .family = texts.view(ON_Font::Default.FamilyName()),
        .weight = static_cast<std::uint32_t>(ON_Font::Default.FontWeight()),
        .style = static_cast<std::uint32_t>(ON_Font::Default.FontStyle()),
        .stretch = static_cast<std::uint32_t>(ON_Font::Default.FontStretch()),
        .underlined = ON_Font::Default.IsUnderlined(),
        .strikeout = ON_Font::Default.IsStrikethrough(),
        .reserved = {}
    };
    const rhino_text text{.units = units.data(), .count = units.size()};
    const auto warmed = rhino_text_mesh_create(&font, text, text_height, tolerance, &mesh, &metrics);
    verify_oracle(state, rhino_status_done, warmed);
    metrics = {};
    std::ranges::for_each(std::views::counted(mesh.m_dV.Array(), std::min(mesh.m_dV.Count(), 1)), [](ON_3dPoint& vertex) static { vertex = ON_3dPoint::UnsetPoint; });
    const auto last = measure(state, [&] { return rhino_text_mesh_create(&font, text, text_height, tolerance, &mesh, &metrics); });
    const Glyph_totals expected = expected_mesh(ON_Font::Default, units, text_height, tolerance);
    const ON_BoundingBox box = mesh.BoundingBox();
    verify_oracle(state,
        last == rhino_status_done && metrics.errors == 0U && expected.errors == 0U && expected.faces > 0 && box.IsValid()
            && std::fabs(area_of(mesh) - expected.triangle_area) <= 1.0e-4 * expected.triangle_area && std::fabs(metrics.triangle_area - expected.triangle_area) <= 1.0e-6 * expected.triangle_area
            && std::fabs(metrics.boundary_area - expected.boundary_area) <= 1.0e-6 * expected.boundary_area && (!is_multiline(units) || box.m_min.y < -0.5 * text_height),
        "rhino_text_mesh_create disagrees with independent outline triangulation");
    verify_oracle(state, digest(std::array{expected.vertices, expected.faces}), digest(std::array{mesh.VertexCount(), mesh.FaceCount()}));
    processed(state, static_cast<std::int64_t>(characters), characters * sizeof(std::uint16_t));
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("document/text_mesh_create", document::text_mesh_create)->ArgNames({"characters", "tolerance_um"})->ArgsProduct({{8, 64, 512}, {10, 100}});
}
