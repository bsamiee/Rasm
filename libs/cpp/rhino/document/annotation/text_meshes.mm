#include "rhino/document/annotation/text_meshes.h"

#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/text.h"
#include "rhino/values/text.hpp"

namespace rhino::document {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Text_glyph {
    ON__UINT32 code_point;
    const ON_FontGlyph* _Nullable rendered;
};

struct Glyph_shape {
    ON_SimpleArray<ON_2dPoint> vertices;
    ON_SimpleArray<ON_3udex> triangles;
    rasm_rhino_glyph_mesh_metrics metrics;
    bool outlined;
};

class Text_setting {
public:
    Text_setting(const ON_Font& font, double height, double tolerance)
        : height_{height}, tolerance_{tolerance}, line_space_{font.FontMetrics().LineSpace() * font.FontMetrics().GlyphScale(height)} {}

    auto place(std::span<const Text_glyph> run) -> std::expected<void, values::Rhino_error> {
        const auto* const first = run.front().rendered;
        const auto next_line = [this] -> std::expected<void, values::Rhino_error> {
            pen_ = ON_2dPoint{0.0, pen_.y - line_space_};
            return {};
        };
        return ON_FontGlyph::IsEndOfLineCodePoint(run.front().code_point)
                   ? next_line()
                   : values::present(first == nullptr ? nullptr : first->Font(), values::Rhino_error::missing).and_then([&](const ON_Font& face) { return place(run, face); });
    }

    auto write(ON_Mesh& mesh) -> rasm_rhino_glyph_mesh_metrics {
        mesh = ON_Mesh{};
        mesh.m_dV.ON_SimpleArray<ON_3dPoint>::operator=(std::move(vertices_));
        mesh.m_F = std::move(faces_);
        mesh.UpdateSinglePrecisionVertices();
        mesh.ComputeFaceNormals();
        mesh.ComputeVertexNormals();
        return metrics_;
    }

private:
    auto place(std::span<const Text_glyph> run, const ON_Font& face) -> std::expected<void, values::Rhino_error> {
        const auto outline_scale = face.FontUnitFontMetrics().GlyphScale(height_);
        const auto advance_scale = face.FontMetrics().GlyphScale(height_);
        auto codes = run | std::views::transform([](const Text_glyph& glyph) static { return glyph.rendered->CodePoint(); }) | std::ranges::to<std::vector>();
        ON_SimpleArray<double> offsets;
        const auto pairs = codes.size() < 2U ? 0 : ON_FontGlyph::GetGlyphListKerningOffsets(static_cast<unsigned int>(codes.size()), codes.data(), &face, offsets);
        const auto kerned = std::cmp_equal(pairs + 1, run.size()) ? pairs : 0;
        return values::require(outline_scale > 0.0 && advance_scale > 0.0, values::Rhino_error::declined).and_then([&] {
            return values::each(std::views::zip(run, std::views::iota(0)), [&](const auto& entry) {
                const auto& [glyph, index] = entry;
                const auto advance = (glyph.rendered->GlyphBox().m_advance.i + (index < kerned ? offsets[index] : 0.0)) * advance_scale;
                return shape_of(*glyph.rendered, outline_scale).and_then([&](const Glyph_shape& shape) {
                    return values::require(shape.outlined || ON_IsUnicodeSpaceOrControlCodePoint(glyph.code_point) != 0, values::Rhino_error::declined).and_then([&] {
                        return append(shape, advance);
                    });
                });
            });
        });
    }

    auto append(const Glyph_shape& shape, double advance) -> std::expected<void, values::Rhino_error> {
        const auto& [vertices, triangles, metrics, _] = shape;
        const auto base = vertices_.Count();
        constexpr auto limit = std::numeric_limits<int>::max();
        return values::require(vertices.Count() <= limit - base && triangles.Count() <= limit - faces_.Count(), values::Rhino_error::out_of_range).transform([&] {
            std::ranges::for_each(vertices, [&](const ON_2dPoint& point) { vertices_.Append(ON_3dPoint{pen_.x + point.x, pen_.y + point.y, 0.0}); });
            std::ranges::for_each(triangles, [&](const ON_3udex& triangle) {
                const auto last = base + static_cast<int>(triangle.k);
                faces_.Append({.vi = {base + static_cast<int>(triangle.i), base + static_cast<int>(triangle.j), last, last}});
            });
            pen_.x += advance;
            metrics_.boundary_area += metrics.boundary_area;
            metrics_.triangle_area += metrics.triangle_area;
            metrics_.errors += metrics.errors;
            metrics_.warnings += metrics.warnings;
        });
    }

    auto shape_of(const ON_FontGlyph& glyph, double scale) -> std::expected<std::reference_wrapper<const Glyph_shape>, values::Rhino_error> {
        const auto held = shapes_.find(&glyph);
        return held != shapes_.end() ? std::expected<std::reference_wrapper<const Glyph_shape>, values::Rhino_error>{held->second}
                                     : triangulate(glyph, scale).transform([&](Glyph_shape shape) { return std::cref(shapes_.emplace(&glyph, std::move(shape)).first->second); });
    }

    auto triangulate(const ON_FontGlyph& glyph, double scale) const -> std::expected<Glyph_shape, values::Rhino_error> {
        ON_Outline outline;
        ONX_ErrorCounter errors;
        Glyph_shape shape{.vertices = {}, .triangles = {}, .metrics = {}, .outlined = glyph.GetOutline(false, outline)};
        auto& [vertices, triangles, metrics, _] = shape;
        const bool meshed = outline.FigureCount() == 0U || outline.GetOutlineMesh(tolerance_ / scale, scale, vertices, triangles, &metrics.boundary_area, &metrics.triangle_area, &errors) > 0U;
        return values::require(meshed, values::Rhino_error::declined)
            .and_then([&, count = vertices.UnsignedCount()] {
                return values::require(
                    std::ranges::all_of(triangles, [count](const ON_3udex& triangle) { return std::max({triangle.i, triangle.j, triangle.k}) < count; }), values::Rhino_error::failed);
            })
            .transform([&] {
                metrics.errors = errors.ErrorCount();
                metrics.warnings = errors.WarningCount();
                return std::move(shape);
            });
    }

    double height_;
    double tolerance_;
    double line_space_;
    ON_2dPoint pen_{ON_2dPoint::Origin};
    rasm_rhino_glyph_mesh_metrics metrics_{};
    ankerl::unordered_dense::segmented_map<const ON_FontGlyph*, Glyph_shape> shapes_;
    ON_SimpleArray<ON_3dPoint> vertices_;
    ON_SimpleArray<ON_MeshFace> faces_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto text_mesh(const ON_Font& font, const ON_wString& source, double height, double tolerance, ON_Mesh& out) -> std::expected<rasm_rhino_glyph_mesh_metrics, values::Rhino_error> {
    ON_SimpleArray<const ON_FontGlyph*> glyphs;
    ON_TextBox bounds;
    ON_FontGlyph::GetGlyphList(source, &font, ON_UnicodeCodePoint::ON_LineFeed, glyphs, bounds);
    const auto rendered = glyphs | std::views::transform([](const ON_FontGlyph* glyph) static {
        return Text_glyph{.code_point = glyph->CodePoint(), .rendered = glyph->IsEndOfLineCodePoint() ? nullptr : glyph->RenderGlyph(true)};
    }) | std::ranges::to<std::vector>();
    Text_setting setting{font, height, tolerance};
    const auto same_face = [](const Text_glyph& left, const Text_glyph& right) static {
        return left.rendered != nullptr && right.rendered != nullptr && left.rendered->Font() == right.rendered->Font();
    };
    return values::each(rendered | std::views::chunk_by(same_face), [&](auto run) { return setting.place(std::span<const Text_glyph>{run}); }).transform([&] { return setting.write(out); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_text_mesh_create(const void* font, rasm_rhino_text text, double height, double tolerance, void* mesh, rasm_rhino_glyph_mesh_metrics* metrics) noexcept {
    return values::boundary(
        values::borrowed(metrics),
        [=](const ON_Font& face, ON_Mesh& out) {
            return values::all(values::positive(height), values::positive(tolerance)).and_then([&] { return values::wide_text(text); }).and_then([&](const ON_wString& source) {
                return text_mesh(face, source, height, tolerance, out);
            });
        },
        values::borrowed(static_cast<const ON_Font*>(font)),
        values::borrowed(static_cast<ON_Mesh*>(mesh)));
}

}
