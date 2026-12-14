#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <expected>
#include <flat_set>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/document/text.hpp"

namespace rasm::rhino::document {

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

struct Text_layout {
    ON_2dPoint pen;
    rasm_rhino_glyph_mesh_metrics metrics;
};

class Text_setting {
public:
    Text_setting(const ON_Font& font, double height, double tolerance)
        : height_{height}, tolerance_{tolerance}, line_space_{font.FontMetrics().LineSpace() * font.FontMetrics().GlyphScale(height)} {}

    auto place(const Text_layout& layout, std::span<const Text_glyph> run) -> std::expected<Text_layout, Refusal> {
        const auto* const first = run.front().rendered;
        return ON_FontGlyph::IsEndOfLineCodePoint(run.front().code_point)
                   ? std::expected<Text_layout, Refusal>{Text_layout{.pen = ON_2dPoint{0.0, layout.pen.y - line_space_}, .metrics = layout.metrics}}
                   : present(first == nullptr ? nullptr : first->Font(), Refusal::missing).and_then([&](const ON_Font& face) { return place(layout, run, face); });
    }

    auto write(ON_Mesh& mesh) -> void {
        mesh = ON_Mesh{};
        mesh.m_dV.ON_SimpleArray<ON_3dPoint>::operator=(std::move(vertices_));
        mesh.m_F = std::move(faces_);
        mesh.UpdateSinglePrecisionVertices();
        mesh.ComputeFaceNormals();
        mesh.ComputeVertexNormals();
    }

private:
    auto place(const Text_layout& layout, std::span<const Text_glyph> run, const ON_Font& face) -> std::expected<Text_layout, Refusal> {
        const auto outline_scale = face.FontUnitFontMetrics().GlyphScale(height_);
        const auto advance_scale = face.FontMetrics().GlyphScale(height_);
        auto codes = run | std::views::transform([](const Text_glyph& glyph) static { return glyph.rendered->CodePoint(); }) | std::ranges::to<std::vector>();
        ON_SimpleArray<double> offsets;
        const auto pairs = codes.size() < 2U ? 0 : ON_FontGlyph::GetGlyphListKerningOffsets(static_cast<unsigned int>(codes.size()), codes.data(), &face, offsets);
        const auto kerned = std::cmp_equal(pairs + 1, run.size()) ? pairs : 0;
        return require(outline_scale > 0.0 && advance_scale > 0.0, Refusal::declined).and_then([&] {
            return std::ranges::fold_left(std::views::zip(run, std::views::iota(0)), std::expected<Text_layout, Refusal>{layout}, [&](const auto& prior, const auto& entry) {
                const auto& [glyph, index] = entry;
                const auto advance = (glyph.rendered->GlyphBox().m_advance.i + (index < kerned ? offsets[index] : 0.0)) * advance_scale;
                return prior.and_then([&](const Text_layout& held) {
                    return shape_of(*glyph.rendered, outline_scale).and_then([&](const Glyph_shape& shape) {
                        return require(shape.outlined || ON_IsUnicodeSpaceOrControlCodePoint(glyph.code_point) != 0, Refusal::declined).and_then([&] { return append(shape, held, advance); });
                    });
                });
            });
        });
    }

    auto append(const Glyph_shape& shape, const Text_layout& held, double advance) -> std::expected<Text_layout, Refusal> {
        const auto& [vertices, triangles, metrics, _] = shape;
        const auto base = vertices_.Count();
        constexpr auto limit = std::numeric_limits<int>::max();
        return require(vertices.Count() <= limit - base && triangles.Count() <= limit - faces_.Count(), Refusal::out_of_range).transform([&] {
            std::ranges::for_each(vertices, [&](const ON_2dPoint& point) { vertices_.Append(ON_3dPoint{held.pen.x + point.x, held.pen.y + point.y, 0.0}); });
            std::ranges::for_each(triangles, [&](const ON_3udex& triangle) {
                const auto last = base + static_cast<int>(triangle.k);
                faces_.Append({.vi = {base + static_cast<int>(triangle.i), base + static_cast<int>(triangle.j), last, last}});
            });
            return Text_layout{
                .pen = ON_2dPoint{held.pen.x + advance, held.pen.y},
                .metrics =
                    {
                        .boundary_area = held.metrics.boundary_area + metrics.boundary_area,
                        .triangle_area = held.metrics.triangle_area + metrics.triangle_area,
                        .errors = held.metrics.errors + metrics.errors,
                        .warnings = held.metrics.warnings + metrics.warnings,
                    },
            };
        });
    }

    auto shape_of(const ON_FontGlyph& glyph, double scale) -> std::expected<std::reference_wrapper<const Glyph_shape>, Refusal> {
        const auto held = shapes_.find(&glyph);
        return held != shapes_.end() ? std::expected<std::reference_wrapper<const Glyph_shape>, Refusal>{held->second}
                                     : triangulate(glyph, scale).transform([&](Glyph_shape shape) { return std::cref(shapes_.emplace(&glyph, std::move(shape)).first->second); });
    }

    auto triangulate(const ON_FontGlyph& glyph, double scale) const -> std::expected<Glyph_shape, Refusal> {
        ON_Outline outline;
        ONX_ErrorCounter errors;
        Glyph_shape shape{.vertices = {}, .triangles = {}, .metrics = {}, .outlined = glyph.GetOutline(false, outline)};
        auto& [vertices, triangles, metrics, _] = shape;
        const bool meshed = outline.FigureCount() == 0U || outline.GetOutlineMesh(tolerance_ / scale, scale, vertices, triangles, &metrics.boundary_area, &metrics.triangle_area, &errors) > 0U;
        return require(meshed, Refusal::declined)
            .and_then([&, count = vertices.UnsignedCount()] {
                return require(std::ranges::all_of(triangles, [count](const ON_3udex& triangle) { return std::max({triangle.i, triangle.j, triangle.k}) < count; }), Refusal::failed);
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
    ankerl::unordered_dense::segmented_map<const ON_FontGlyph*, Glyph_shape> shapes_;
    ON_SimpleArray<ON_3dPoint> vertices_;
    ON_SimpleArray<ON_MeshFace> faces_;
};

struct Font_census {
    ankerl::unordered_dense::set<const ON_Font*> used;
    ankerl::unordered_dense::set<const ON_Font*> substituted;
    ankerl::unordered_dense::set<std::wstring> dot_faces;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto text_mesh(const ON_Font& font, const ON_wString& source, double height, double tolerance, ON_Mesh& out) -> std::expected<rasm_rhino_glyph_mesh_metrics, Refusal> {
    ON_SimpleArray<const ON_FontGlyph*> glyphs;
    ON_TextBox bounds;
    ON_FontGlyph::GetGlyphList(source, &font, ON_UnicodeCodePoint::ON_LineFeed, glyphs, bounds);
    const auto rendered = glyphs | std::views::transform([](const ON_FontGlyph* glyph) static {
        return Text_glyph{.code_point = glyph->CodePoint(), .rendered = glyph->IsEndOfLineCodePoint() ? nullptr : glyph->RenderGlyph(true)};
    }) | std::ranges::to<std::vector>();
    Text_setting setting{font, height, tolerance};
    return std::ranges::fold_left(rendered | std::views::chunk_by([](const Text_glyph& left, const Text_glyph& right) static {
        return left.rendered != nullptr && right.rendered != nullptr && left.rendered->Font() == right.rendered->Font();
    }),
        std::expected<Text_layout, Refusal>{Text_layout{.pen = ON_2dPoint::Origin, .metrics = {}}},
        [&](const auto& prior, auto run) { return prior.and_then([&](const Text_layout& layout) { return setting.place(layout, std::span<const Text_glyph>{run}); }); })
        .transform([&](const Text_layout& placed) {
            setting.write(out);
            return placed.metrics;
        });
}

auto font_name(const ON_Font& font) -> std::wstring {
    const auto qualified = font.PostScriptName();
    const auto name = qualified.IsEmpty() ? font.FamilyName() : qualified;
    return {static_cast<const wchar_t*>(name)};
}

auto add_annotation_fonts(Font_census& census, const CRhinoDoc& doc, const ON_Annotation& annotation) -> void {
    const auto* const parent = CRhinoDimStyle::ParentDimstyle(&doc, annotation.DimensionStyleId());
    annotation.FontSubstituted(parent) ? census.substituted.insert(&annotation.FontCharacteristics(parent)) : census.used.insert(&annotation.Font(parent));
    const auto runs = borrowed(annotation.Text()).and_then([](const ON_TextContent& content) static { return borrowed(content.TextRuns(true)); });
    const auto add_run = [&](const ON_TextRun* run) { std::ranges::for_each(borrowed(run), [&](const ON_TextRun& held) { census.used.insert(held.Font()); }); };
    std::ranges::for_each(runs, [&](const ON_TextRunArray& held) {
        std::ranges::for_each(std::views::indices(held.Count()) | std::views::transform([&held](int index) { return borrowed(held[index]); }) | std::views::join, [&](const ON_TextRun& run) {
            add_run(&run);
            std::ranges::for_each(borrowed(run.m_stacked_text), [&](const ON_StackedText& stack) {
                add_run(stack.m_top_run);
                add_run(stack.m_bottom_run);
            });
        });
    });
}

auto installed_face(const std::wstring& face) -> bool {
    const auto& fonts = ON_Font::InstalledFontList();
    ON_Font description;
    return fonts.FromFamilyName(face.c_str(), nullptr) != nullptr || fonts.FromWindowsLogfontName(face.c_str()) != nullptr || fonts.FromPostScriptName(face.c_str()) != nullptr
           || (description.SetFromFontDescription(face.c_str()) && description.InstalledFont(false) != nullptr);
}

auto font_census(const CRhinoDoc& doc) -> Font_census {
    Font_census census;
    const auto& styles = doc.m_dimstyle_table;
    std::ranges::for_each(std::views::indices(styles.DimStyleCount()) | std::views::transform([&styles](int index) -> const CRhinoDimStyle& {
        return styles[index];
    }) | std::views::filter([](const CRhinoDimStyle& style) static { return !style.IsDeleted(); }),
        [&](const CRhinoDimStyle& style) { style.FontSubstituted() ? census.substituted.insert(&style.FontCharacteristics()) : census.used.insert(&style.Font()); });
    CRhinoObjectIterator objects{doc, CRhinoObjectIterator::undeleted_and_idef_objects, CRhinoObjectIterator::active_and_reference_objects};
    objects.SetObjectFilter(static_cast<unsigned>(ON::annotation_object) | static_cast<unsigned>(ON::text_dot));
    std::ranges::for_each(objects_in(objects), [&](const CRhinoObject& object) {
        std::ranges::for_each(borrowed(ON_Annotation::Cast(object.Geometry())), [&](const ON_Annotation& annotation) { add_annotation_fonts(census, doc, annotation); });
        std::ranges::for_each(borrowed(ON_TextDot::Cast(object.Geometry())).and_then([](const ON_TextDot& dot) static { return borrowed(dot.FontFace()); }),
            [&](const wchar_t& face) { census.dot_faces.emplace(&face); });
    });
    return census;
}

auto missing_fonts(const CRhinoDoc& doc) -> std::flat_set<std::wstring> {
    const auto [used, substituted, dot_faces] = font_census(doc);
    auto names = substituted | std::views::transform([](const ON_Font* font) static { return font_name(*font); }) | std::ranges::to<std::vector>();
    names.append_range(used | std::views::filter([](const ON_Font* font) static { return font != nullptr && !font->IsInstalledFont(); }) | std::views::transform([](const ON_Font* font) static {
        return font_name(*font);
    }));
    names.append_range(dot_faces | std::views::filter(std::not_fn(installed_face)));
    std::erase_if(names, std::mem_fn(&std::wstring::empty));
    return std::flat_set<std::wstring>{std::move(names)};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_text_meshes_read(const void* font, const void* text, double height, double tolerance, void* mesh, rasm_rhino_glyph_mesh_metrics* metrics) noexcept {
    return boundary(
        borrowed(metrics),
        [=](const ON_Font& face, const ON_wString& source, ON_Mesh& out) {
            return all(positive(height), positive(tolerance)).and_then([&] { return text_mesh(face, source, height, tolerance, out); });
        },
        borrowed(static_cast<const ON_Font*>(font)),
        borrowed(static_cast<const ON_wString*>(text)),
        borrowed(static_cast<ON_Mesh*>(mesh)));
}

extern "C" rasm_rhino_status rasm_rhino_document_fonts_missing_read(uint32_t document, void* context, void (*receive)(void*, const rasm_rhino_document_text* _Nullable, size_t, uint32_t)) noexcept {
    return boundary(
        [=](auto& deliver) {
            return document_of(document).transform([&](CRhinoDoc& found) {
                const auto count = found.DocumentMissingFontTest(false, 0U, 0U);
                const auto names = missing_fonts(found);
                Text_arena arena;
                const auto rows = names | std::views::transform([&arena](const std::wstring& name) { return arena.text_of(name); }) | std::ranges::to<std::vector>();
                deliver(context, rows.data(), rows.size(), count);
            });
        },
        borrowed(receive));
}

}
