#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <expected>
#include <flat_set>
#include <functional>
#include <iterator>
#include <numeric>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/document/objects.hpp"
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

struct Extent {
    double pen;
    std::size_t lines;
    std::size_t vertices;
    std::size_t triangles;
    rasm_rhino_glyph_mesh_metrics metrics;

    friend auto operator+(const Extent& left, const Extent& right) noexcept -> Extent {
        return {
            .pen = right.lines == 0U ? left.pen + right.pen : right.pen,
            .lines = left.lines + right.lines,
            .vertices = left.vertices + right.vertices,
            .triangles = left.triangles + right.triangles,
            .metrics =
                {
                    .boundary_area = left.metrics.boundary_area + right.metrics.boundary_area,
                    .triangle_area = left.metrics.triangle_area + right.metrics.triangle_area,
                    .errors = left.metrics.errors + right.metrics.errors,
                    .warnings = left.metrics.warnings + right.metrics.warnings,
                },
        };
    }
};

struct Placed_shape {
    std::reference_wrapper<const Glyph_shape> shape;
    double advance;
    std::size_t lines;

    auto extent() const noexcept -> Extent {
        const auto& [vertices, triangles, metrics, _] = shape.get();
        return {.pen = advance, .lines = lines, .vertices = vertices.UnsignedCount(), .triangles = triangles.UnsignedCount(), .metrics = metrics};
    }
};

class Text_setting {
public:
    Text_setting(double height, double tolerance, std::size_t glyphs)
        : height_{height}, tolerance_{tolerance} {
        placed_.reserve(glyphs);
    }

    auto place(std::span<const Text_glyph> run) -> std::expected<void, Refusal> {
        const auto* const first = run.front().rendered;
        return ON_FontGlyph::IsEndOfLineCodePoint(run.front().code_point)
                   ? std::expected<void, Refusal>{}.transform([&] { placed_.push_back({.shape = line_break_, .advance = 0.0, .lines = 1U}); })
                   : present(first == nullptr ? nullptr : first->Font(), Refusal::missing).and_then([&](const ON_Font& face) { return place(run, face); });
    }

    auto write(ON_Mesh& mesh, double line_space) const -> std::expected<rasm_rhino_glyph_mesh_metrics, Refusal> {
        std::vector<Extent> starts(placed_.size() + 1U);
        std::transform_inclusive_scan(placed_.begin(), placed_.end(), std::next(starts.begin()), std::plus{}, std::mem_fn(&Placed_shape::extent), Extent{});
        const auto& total = starts.back();
        return require(std::in_range<int>(total.vertices) && std::in_range<int>(total.triangles), Refusal::out_of_range)
            .and_then([&] {
                mesh = ON_Mesh{};
                return require(
                    (total.vertices == 0U || mesh.m_dV.Reserve(total.vertices) != nullptr) && (total.triangles == 0U || mesh.m_F.Reserve(total.triangles) != nullptr), Refusal::out_of_memory);
            })
            .transform([&] {
                mesh.m_dV.SetCount(static_cast<int>(total.vertices));
                mesh.m_F.SetCount(static_cast<int>(total.triangles));
                std::ranges::for_each(std::views::zip(placed_, starts), [&](const auto& entry) {
                    const auto& [placed, start] = entry;
                    const auto& [vertices, triangles, metrics, outlined] = placed.shape.get();
                    const auto base = static_cast<int>(start.vertices);
                    std::ranges::transform(vertices, mesh.m_dV.Array() + start.vertices, [x = start.pen, y = -line_space * static_cast<double>(start.lines)](const ON_2dPoint& point) {
                        return std::bit_cast<ON_3dPoint>(std::array{x + point.x, y + point.y, 0.0});
                    });
                    std::ranges::transform(triangles, mesh.m_F.Array() + start.triangles, [base](const ON_3udex& triangle) {
                        const auto last = base + static_cast<int>(triangle.k);
                        return ON_MeshFace{.vi = {base + static_cast<int>(triangle.i), base + static_cast<int>(triangle.j), last, last}};
                    });
                });
                mesh.UpdateSinglePrecisionVertices();
                mesh.ComputeFaceNormals();
                mesh.ComputeVertexNormals();
                return total.metrics;
            });
    }

private:
    auto place(std::span<const Text_glyph> run, const ON_Font& face) -> std::expected<void, Refusal> {
        const auto outline_scale = face.FontUnitFontMetrics().GlyphScale(height_);
        const auto advance_scale = face.FontMetrics().GlyphScale(height_);
        auto codes = run | std::views::transform([](const Text_glyph& glyph) static { return glyph.rendered->CodePoint(); }) | std::ranges::to<std::vector>();
        ON_SimpleArray<double> offsets;
        const auto pairs = codes.size() < 2U ? 0 : ON_FontGlyph::GetGlyphListKerningOffsets(static_cast<unsigned int>(codes.size()), codes.data(), &face, offsets);
        const auto kerned = std::cmp_equal(pairs + 1, run.size()) ? pairs : 0;
        return require(outline_scale > 0.0 && advance_scale > 0.0, Refusal::declined).and_then([&] {
            return try_for_each(std::views::zip(run, std::views::iota(0)), [&](const auto& entry) {
                const auto& [glyph, index] = entry;
                return shape_of(*glyph.rendered, outline_scale).and_then([&](const Glyph_shape& shape) {
                    return require(shape.outlined || ON_IsUnicodeSpaceOrControlCodePoint(glyph.code_point) != 0, Refusal::declined).transform([&] {
                        placed_.push_back({.shape = shape, .advance = (glyph.rendered->GlyphBox().m_advance.i + (index < kerned ? offsets[index] : 0.0)) * advance_scale, .lines = 0U});
                    });
                });
            });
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
        return require(
            outline.FigureCount() == 0U || outline.GetOutlineMesh(tolerance_ / scale, scale, vertices, triangles, &metrics.boundary_area, &metrics.triangle_area, &errors) > 0U, Refusal::declined)
            .and_then([&] {
                const auto count = vertices.UnsignedCount();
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
    Glyph_shape line_break_{};
    ankerl::unordered_dense::segmented_map<const ON_FontGlyph*, Glyph_shape> shapes_;
    std::vector<Placed_shape> placed_;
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
    const auto& metrics = font.FontMetrics();
    Text_setting setting{height, tolerance, rendered.size()};
    return try_for_each(rendered | std::views::chunk_by([](const Text_glyph& left, const Text_glyph& right) static {
        return left.rendered != nullptr && right.rendered != nullptr && left.rendered->Font() == right.rendered->Font();
    }),
        [&](auto run) { return setting.place(std::span<const Text_glyph>{run}); })
        .and_then([&] { return setting.write(out, metrics.LineSpace() * metrics.GlyphScale(height)); });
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
                Text_pool pool;
                const auto slices = names | std::views::transform([&pool](const std::wstring& name) { return pool.add(name); }) | std::ranges::to<std::vector>();
                const auto rows = slices | std::views::transform(std::bind_front(&Text_pool::text_of, &pool)) | std::ranges::to<std::vector>();
                deliver(context, rows.data(), rows.size(), count);
            });
        },
        borrowed(receive));
}

}
