#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <cstddef>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <optional>
#include <ranges>
#include <set>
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

struct Text_layout {
    ON_2dPoint pen;
    rasm_rhino_glyph_mesh_metrics metrics;
};

class Object_cursor {
public:
    using difference_type = std::ptrdiff_t;
    using value_type = CRhinoObject;

    explicit Object_cursor(CRhinoObjectIterator& source [[clang::lifetimebound]])
        : source_{source}, current_{borrowed(source.First())} {}

    auto operator*() const noexcept -> const CRhinoObject& { return *current_; }

    auto operator++() -> Object_cursor& {
        (*this)++;
        return *this;
    }

    auto operator++(int) -> void { current_ = borrowed(source_.get().Next()); }

    friend auto operator==(const Object_cursor& cursor, std::default_sentinel_t) noexcept -> bool { return !cursor.current_; }

private:
    std::reference_wrapper<CRhinoObjectIterator> source_;
    std::optional<CRhinoObject&> current_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto append_outline(ON_Mesh& result, const ON_Outline& outline, ON_2dPoint origin, double scale, double tolerance) -> std::expected<rasm_rhino_glyph_mesh_metrics, Refusal> {
    ON_SimpleArray<ON_2dPoint> vertices;
    ON_SimpleArray<ON_3udex> triangles;
    ONX_ErrorCounter errors;
    rasm_rhino_glyph_mesh_metrics metrics{};
    return require(outline.GetOutlineMesh(tolerance / scale, scale, vertices, triangles, &metrics.boundary_area, &metrics.triangle_area, &errors) > 0U, Refusal::declined).and_then([&] {
        const auto first = result.VertexCount();
        const auto face = result.FaceCount();
        const bool fits = vertices.Count() <= std::numeric_limits<int>::max() - first && triangles.Count() <= std::numeric_limits<int>::max() - face;
        return require(fits, Refusal::out_of_range).and_then([&] {
            const bool copied = std::ranges::all_of(std::views::iota(0, vertices.Count()), [&](int index) {
                const auto& point = vertices[index];
                return result.SetVertex(first + index, ON_3dPoint{origin.x + point.x, origin.y + point.y, 0.0});
            });
            const bool triangulated = copied && std::ranges::all_of(std::views::iota(0, triangles.Count()), [&](int index) {
                const auto& triangle = triangles[index];
                const auto count = vertices.UnsignedCount();
                return triangle.i < count && triangle.j < count && triangle.k < count
                       && result.SetTriangle(face + index, first + static_cast<int>(triangle.i), first + static_cast<int>(triangle.j), first + static_cast<int>(triangle.k));
            });
            return require(triangulated, Refusal::failed).transform([&] {
                metrics.errors = errors.ErrorCount();
                metrics.warnings = errors.WarningCount();
                return metrics;
            });
        });
    });
}

auto append_glyph(ON_Mesh& result, Text_layout previous, const ON_FontGlyph& glyph, const ON_FontGlyph& shape, double height, double tolerance, double kerning) -> std::expected<Text_layout, Refusal> {
    return present(shape.Font(), Refusal::missing).and_then([&](const ON_Font& face) {
        const auto scale = face.FontUnitFontMetrics().GlyphScale(height);
        const auto step_scale = face.FontMetrics().GlyphScale(height);
        const ON_2dPoint origin{previous.pen.x + kerning * step_scale, previous.pen.y};
        const ON_2dPoint pen{origin.x + glyph.GlyphBox().m_advance.i * step_scale, origin.y};
        ON_Outline outline;
        const bool made = shape.GetOutline(false, outline);
        const bool spacing = ON_IsUnicodeSpaceOrControlCodePoint(glyph.CodePoint()) != 0;
        return require(scale > 0.0 && (made || spacing), Refusal::declined).and_then([&] {
            return outline.FigureCount() == 0U ? std::expected<Text_layout, Refusal>{Text_layout{.pen = pen, .metrics = previous.metrics}}
                                               : append_outline(result, outline, origin, scale, tolerance).transform([&](rasm_rhino_glyph_mesh_metrics metrics) {
                                                     return Text_layout{
                                                         .pen = pen,
                                                         .metrics =
                                                             {
                                                                 .boundary_area = previous.metrics.boundary_area + metrics.boundary_area,
                                                                 .triangle_area = previous.metrics.triangle_area + metrics.triangle_area,
                                                                 .errors = previous.metrics.errors + metrics.errors,
                                                                 .warnings = previous.metrics.warnings + metrics.warnings,
                                                             },
                                                     };
                                                 });
        });
    });
}

auto text_mesh(const ON_Font& font, const ON_wString& source, double height, double tolerance, ON_Mesh& out) -> std::expected<rasm_rhino_glyph_mesh_metrics, Refusal> {
    ON_SimpleArray<const ON_FontGlyph*> glyphs;
    ON_TextBox bounds;
    ON_FontGlyph::GetGlyphList(source, &font, ON_UnicodeCodePoint::ON_LineFeed, glyphs, bounds);
    auto codes = glyphs | std::views::transform([](const ON_FontGlyph* glyph) static { return glyph->CodePoint(); }) | std::ranges::to<std::vector>();
    ON_SimpleArray<double> kerning;
    const auto kerned = codes.size() > 1U ? ON_FontGlyph::GetGlyphListKerningOffsets(static_cast<unsigned int>(codes.size()), codes.data(), &font, kerning) : 0;
    const auto& metrics = font.FontMetrics();
    const auto line_space = metrics.LineSpace() * metrics.GlyphScale(height);
    ON_Mesh result;
    const auto place = [&](Text_layout prior, int index) {
        const auto& glyph = *glyphs[index];
        const auto end_of_line = Text_layout{.pen = ON_2dPoint{0.0, prior.pen.y - line_space}, .metrics = prior.metrics};
        const auto offset = index < std::min(kerned, kerning.Count()) ? kerning[index] : 0.0;
        return glyph.IsEndOfLineCodePoint()
                   ? std::expected<Text_layout, Refusal>{end_of_line}
                   : present(glyph.RenderGlyph(true), Refusal::missing).and_then([&](const ON_FontGlyph& shape) { return append_glyph(result, prior, glyph, shape, height, tolerance, offset); });
    };
    const std::expected<Text_layout, Refusal> initial{Text_layout{.pen = ON_2dPoint::Origin, .metrics = {}}};
    return std::ranges::fold_left(std::views::iota(0, glyphs.Count()), initial, [&](auto prior, int index) {
        return prior.and_then([&](Text_layout layout) { return place(layout, index); });
    }).transform([&](const Text_layout& placed) {
        result.ComputeFaceNormals();
        result.ComputeVertexNormals();
        out = result;
        return placed.metrics;
    });
}

auto font_name(const ON_Font& font) -> std::wstring {
    const auto qualified = font.PostScriptName();
    const auto name = qualified.IsEmpty() ? font.FamilyName() : qualified;
    return {static_cast<const wchar_t*>(name)};
}

auto add_missing_font(std::set<std::wstring>& missing, std::optional<const ON_Font&> font, bool substituted = false) -> void {
    const auto unavailable =
        font.and_then([substituted](const ON_Font& held) -> std::optional<std::wstring> { return substituted || !held.IsInstalledFont() ? std::optional{font_name(held)} : std::nullopt; });
    std::ranges::for_each(unavailable | std::views::filter([](const std::wstring& name) static { return !name.empty(); }), [&missing](const std::wstring& name) { missing.insert(name); });
}

auto missing_annotation_fonts(std::set<std::wstring>& missing, const CRhinoDoc& doc, const ON_Annotation& annotation) -> void {
    const auto* const parent = CRhinoDimStyle::ParentDimstyle(&doc, annotation.DimensionStyleId());
    const bool substituted = annotation.FontSubstituted(parent);
    add_missing_font(missing, substituted ? annotation.FontCharacteristics(parent) : annotation.Font(parent), substituted);
    const auto runs = borrowed(annotation.Text()).and_then([](const ON_TextContent& content) static { return borrowed(content.TextRuns(true)); });
    constexpr auto run_font = [](const ON_TextRun& run) static { return borrowed(run.Font()); };
    std::ranges::for_each(runs, [&](const ON_TextRunArray& held) {
        auto text = std::views::iota(0, held.Count()) | std::views::transform([&held](int index) { return borrowed(held[index]); }) | std::views::join;
        std::ranges::for_each(text, [&](const ON_TextRun& item) {
            add_missing_font(missing, borrowed(item.Font()));
            std::ranges::for_each(borrowed(item.m_stacked_text), [&](const ON_StackedText& stack) {
                add_missing_font(missing, borrowed(stack.m_top_run).and_then(run_font));
                add_missing_font(missing, borrowed(stack.m_bottom_run).and_then(run_font));
            });
        });
    });
}

auto missing_dot_font(const ON_TextDot& dot) -> std::optional<std::wstring> {
    const auto* const face = dot.FontFace();
    const auto& fonts = ON_Font::InstalledFontList();
    const bool absent =
        face != nullptr && *face != L'\0' && fonts.FromFamilyName(face, nullptr) == nullptr && fonts.FromWindowsLogfontName(face) == nullptr && fonts.FromPostScriptName(face) == nullptr;
    return absent ? std::optional{std::wstring{face}} : std::nullopt;
}

auto missing_fonts(CRhinoDoc& doc) -> std::set<std::wstring> {
    std::set<std::wstring> missing;
    const auto& styles = doc.m_dimstyle_table;
    auto live = std::views::iota(0, styles.DimStyleCount())
                | std::views::transform([&styles](int index) -> const CRhinoDimStyle& { return styles[index]; })
                | std::views::filter([](const CRhinoDimStyle& style) static { return !style.IsDeleted(); });
    std::ranges::for_each(live, [&](const CRhinoDimStyle& style) {
        const bool substituted = style.FontSubstituted();
        add_missing_font(missing, substituted ? style.FontCharacteristics() : style.Font(), substituted);
    });
    CRhinoObjectIterator objects{doc, CRhinoObjectIterator::undeleted_and_idef_objects, CRhinoObjectIterator::active_and_reference_objects};
    objects.SetObjectFilter(static_cast<unsigned>(ON::annotation_object) | static_cast<unsigned>(ON::text_dot));
    std::ranges::for_each(std::ranges::subrange{Object_cursor{objects}, std::default_sentinel}, [&](const CRhinoObject& object) {
        std::ranges::for_each(borrowed(ON_Annotation::Cast(object.Geometry())), [&](const ON_Annotation& typed) { missing_annotation_fonts(missing, doc, typed); });
        const auto face = borrowed(ON_TextDot::Cast(object.Geometry())).and_then(missing_dot_font);
        std::ranges::for_each(face, [&](const std::wstring& name) { missing.insert(name); });
    });
    return missing;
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
    return boundary([=] {
        return document_of(document).transform([=](CRhinoDoc& found) {
            const auto count = found.DocumentMissingFontTest(false, 0U, 0U);
            const auto missing = missing_fonts(found);
            const auto storage = missing | std::views::transform([](const std::wstring& name) static { return utf16_of(ON_wString{name.c_str()}); }) | std::ranges::to<std::vector>();
            const auto rows = storage | std::views::transform([](const auto& name) static { return text_of(name); }) | std::ranges::to<std::vector>();
            receive(context, rows.data(), rows.size(), count);
        });
    });
}

}
