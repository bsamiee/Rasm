#include "rhino/document/annotation.h"

#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <bit>
#include <expected>
#include <flat_set>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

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
                metrics.boundary_area *= scale * scale;
                metrics.triangle_area *= scale * scale;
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

struct Font_census {
    ankerl::unordered_dense::set<const ON_Font*> used;
    ankerl::unordered_dense::set<const ON_Font*> substituted;
    ankerl::unordered_dense::set<std::wstring> dot_faces;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MESHES]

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

// --- [FONTS]

auto managed_font(const ON_wString& family, const rasm_rhino_typeface& stated) -> std::expected<std::reference_wrapper<const ON_Font>, values::Rhino_error> {
    return values::present(ON_Font::GetManagedFont(family.Array(),
                               ON_Font::FontWeightFromUnsigned(stated.weight),
                               ON_Font::FontStyleFromUnsigned(stated.style),
                               ON_Font::FontStretchFromUnsigned(stated.stretch),
                               stated.underlined,
                               stated.strikeout,
                               ON_FontMetrics::DefaultLineFeedRatio,
                               ON_Font::Default.LogfontCharSet()),
        values::Rhino_error::missing);
}

auto font_name(const ON_Font& font) -> std::wstring {
    const auto qualified = font.PostScriptName();
    const auto name = qualified.IsEmpty() ? font.FamilyName() : qualified;
    return {static_cast<const wchar_t*>(name)};
}

auto add_annotation_fonts(Font_census& census, const CRhinoDoc& doc, const ON_Annotation& annotation) -> void {
    const auto* const parent = CRhinoDimStyle::ParentDimstyle(&doc, annotation.DimensionStyleId());
    annotation.FontSubstituted(parent) ? census.substituted.insert(&annotation.FontCharacteristics(parent)) : census.used.insert(&annotation.Font(parent));
    const auto runs = values::borrowed(annotation.Text()).and_then([](const ON_TextContent& content) static { return values::borrowed(content.TextRuns(true)); });
    const auto add_run = [&](const ON_TextRun* run) { std::ranges::for_each(values::borrowed(run), [&](const ON_TextRun& held) { census.used.insert(held.Font()); }); };
    std::ranges::for_each(runs, [&](const ON_TextRunArray& held) {
        std::ranges::for_each(std::views::indices(held.Count()) | std::views::transform([&held](int index) { return values::borrowed(held[index]); }) | std::views::join, [&](const ON_TextRun& run) {
            add_run(&run);
            std::ranges::for_each(values::borrowed(run.m_stacked_text), [&](const ON_StackedText& stack) {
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
    std::ranges::for_each(values::live_rows<&CRhinoDimStyleTable::DimStyleCount>(doc.m_dimstyle_table),
        [&](const CRhinoDimStyle& style) { style.FontSubstituted() ? census.substituted.insert(&style.FontCharacteristics()) : census.used.insert(&style.Font()); });
    CRhinoObjectIterator objects{doc, CRhinoObjectIterator::undeleted_and_idef_objects, CRhinoObjectIterator::active_and_reference_objects};
    objects.SetObjectFilter(static_cast<unsigned>(ON::annotation_object) | static_cast<unsigned>(ON::text_dot));
    std::ranges::for_each(values::objects_in(objects), [&](const CRhinoObject& object) {
        std::ranges::for_each(values::borrowed(ON_Annotation::Cast(object.Geometry())), [&](const ON_Annotation& annotation) { add_annotation_fonts(census, doc, annotation); });
        std::ranges::for_each(values::borrowed(ON_TextDot::Cast(object.Geometry())).and_then([](const ON_TextDot& dot) static { return values::borrowed(dot.FontFace()); }),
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

// --- [DIMENSIONS]

auto dimension_layer_of(const CRhinoDoc& document, const ON_UUID& layer) -> std::expected<ON_UUID, values::Rhino_error> {
    const int index = document.m_layer_table.FindLayerFromId(layer, false, false, ON_UNSET_INT_INDEX);
    return index == ON_UNSET_INT_INDEX                   ? std::unexpected{values::Rhino_error::missing}
           : document.m_layer_table[index].IsReference() ? std::unexpected{values::Rhino_error::invalid}
                                                         : std::expected<ON_UUID, values::Rhino_error>{layer};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_text_mesh_create(
    const rasm_rhino_typeface* font, rasm_rhino_text text, double height, double tolerance, void* mesh, rasm_rhino_glyph_mesh_metrics* metrics) noexcept {
    return values::boundary(
        values::borrowed(metrics),
        [=](const rasm_rhino_typeface& stated, ON_Mesh& out) {
            return values::all(values::positive(height), values::positive(tolerance))
                .and_then([&] { return values::build_from(std::bind_back(managed_font, std::cref(stated)), values::wide_text(stated.family)); })
                .and_then([&](const ON_Font& face) { return values::wide_text(text).and_then([&](const ON_wString& source) { return text_mesh(face, source, height, tolerance, out); }); });
        },
        values::borrowed(font),
        values::borrowed(static_cast<ON_Mesh*>(mesh)));
}

extern "C" rasm_rhino_status rasm_rhino_missing_fonts_read(uint32_t document, uint32_t* missing, rasm_rhino_rows names) noexcept {
    return values::boundary(
        values::borrowed(missing),
        [document, names](const auto&) {
            return values::document_of(document).transform([&names](CRhinoDoc& found) {
                const auto count = found.DocumentMissingFontTest(false, 0U, 0U);
                const auto faces = missing_fonts(found);
                values::Text_rows texts;
                values::deliver(names, faces | std::views::transform([&texts](const std::wstring& face) { return texts.view(face); }) | std::ranges::to<std::vector>());
                return count;
            });
        },
        values::borrowed(names.receive));
}

extern "C" rasm_rhino_status rasm_rhino_dimension_layer_read(uint32_t document, rasm_rhino_uuid* layer) noexcept {
    return values::boundary(values::borrowed(layer), [document] {
        return values::document_of(document).transform([](const CRhinoDoc& found) {
            const CRhinoDocProperties& properties = found.Properties();
            return std::bit_cast<rasm_rhino_uuid>(properties.UseDimensionLayer() ? dimension_layer_of(found, properties.DimensionLayerId()).value_or(ON_nil_uuid) : ON_nil_uuid);
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_dimension_layer_set(uint32_t document, rasm_rhino_uuid layer) noexcept {
    return values::boundary([document, layer] {
        return values::document_of(document).and_then([decoded = std::bit_cast<ON_UUID>(layer)](CRhinoDoc& found) {
            CRhinoDocProperties& properties = found.Properties();
            const bool used = !ON_UuidIsNil(decoded);
            return (used ? dimension_layer_of(found, decoded) : std::expected<ON_UUID, values::Rhino_error>{properties.DimensionLayerId()}).transform([&properties, used](const ON_UUID& kept) {
                properties.SetUseDimensionLayer(used, kept);
            });
        });
    });
}

}
