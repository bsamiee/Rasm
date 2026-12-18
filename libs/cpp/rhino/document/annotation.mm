#include "rhino/document/annotation.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <expected>
#include <flat_map>
#include <flat_set>
#include <functional>
#include <numeric>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "rhino/document/holds.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::document {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Missing_fonts {
    unsigned int count;
    std::flat_set<std::wstring> names;
};

struct Text_glyph {
    ON__UINT32 code_point;
    const ON_FontGlyph* _Nullable rendered;
};

struct Placed_glyph {
    std::reference_wrapper<const ON_FontGlyph> rendered;
    ON__UINT32 code_point;
    double scale;
    double advance;
    ON_2dPoint pen;
};

struct Glyph_shape {
    ON_SimpleArray<ON_2dPoint> vertices;
    ON_SimpleArray<ON_3udex> triangles;
    rhino_glyph_mesh_metrics metrics;
    bool outlined;
};

struct Text_shape {
    std::vector<ON_3dPoint> vertices;
    std::vector<ON_MeshFace> faces;
    rhino_glyph_mesh_metrics metrics;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MESHES]

auto line_end(const Text_glyph& glyph) -> bool { return ON_FontGlyph::IsEndOfLineCodePoint(glyph.code_point); }

auto same_face(const Text_glyph& left, const Text_glyph& right) -> bool {
    return left.rendered != nullptr && right.rendered != nullptr && left.rendered->Font() == right.rendered->Font();
}

auto run_glyphs(std::span<const Text_glyph> run, double height) -> std::expected<std::vector<Placed_glyph>, values::Rhino_error> {
    return values::traverse(run, [](const Text_glyph& glyph) static { return values::present(glyph.rendered, values::Rhino_error::missing); })
        .and_then([&](const std::vector<std::reference_wrapper<const ON_FontGlyph>>& rendered) {
            return values::present(rendered.front().get().Font(), values::Rhino_error::missing).and_then([&](const ON_Font& face) {
                const auto outline = face.FontUnitFontMetrics().GlyphScale(height);
                const auto spacing = face.FontMetrics().GlyphScale(height);
                auto codes = rendered | std::views::transform([](const ON_FontGlyph& glyph) static { return glyph.CodePoint(); }) | std::ranges::to<std::vector>();
                ON_SimpleArray<double> offsets;
                const auto pairs = codes.size() < 2U ? 0 : ON_FontGlyph::GetGlyphListKerningOffsets(static_cast<unsigned int>(codes.size()), codes.data(), &face, offsets);
                const auto kerned = std::cmp_equal(pairs + 1, codes.size()) ? pairs : 0;
                return values::require(std::isfinite(outline) && std::isfinite(spacing) && outline > 0.0 && spacing > 0.0, values::Rhino_error::declined).transform([&] {
                    return std::views::zip_transform(
                               [&](const ON_FontGlyph& glyph, const Text_glyph& source, int index) {
                                   return Placed_glyph{
                                       .rendered = std::cref(glyph),
                                       .code_point = source.code_point,
                                       .scale = outline,
                                       .advance = (glyph.GlyphBox().m_advance.i + (index < kerned ? offsets[index] : 0.0)) * spacing,
                                       .pen = ON_2dPoint::Origin
                                   };
                               },
                               rendered,
                               run,
                               std::views::indices(static_cast<int>(rendered.size())))
                           | std::ranges::to<std::vector>();
                });
            });
        });
}

auto line_glyphs(std::span<const Text_glyph> line, double y, double height) -> std::expected<std::vector<Placed_glyph>, values::Rhino_error> {
    return values::traverse(line | std::views::chunk_by(same_face), [height](const auto& run) { return run_glyphs(std::span<const Text_glyph>{run}, height); })
        .transform([y](const std::vector<std::vector<Placed_glyph>>& runs) {
            const auto glyphs = runs | std::views::join | std::ranges::to<std::vector>();
            std::vector<double> pens(glyphs.size());
            std::transform_exclusive_scan(glyphs.begin(), glyphs.end(), pens.begin(), 0.0, std::plus{}, [](const Placed_glyph& glyph) static { return glyph.advance; });
            return std::views::zip_transform(
                       [y](const Placed_glyph& glyph, double x) {
                           return Placed_glyph{.rendered = glyph.rendered, .code_point = glyph.code_point, .scale = glyph.scale, .advance = glyph.advance, .pen = ON_2dPoint{x, y}};
                       },
                       glyphs,
                       pens)
                   | std::ranges::to<std::vector>();
        });
}

auto placed_glyphs(std::span<const Text_glyph> glyphs, double height, double line_space) -> std::expected<std::vector<Placed_glyph>, values::Rhino_error> {
    return values::traverse(glyphs | std::views::chunk_by([](const Text_glyph& left, const Text_glyph&) static { return !line_end(left); }) | std::views::enumerate,
        [height, line_space](const auto& entry) {
            const auto& [row, line] = entry;
            return line_glyphs(std::span<const Text_glyph>{std::ranges::begin(line), std::ranges::find_if(line, line_end)}, -line_space * static_cast<double>(row), height);
        })
        .transform([](const std::vector<std::vector<Placed_glyph>>& lines) { return lines | std::views::join | std::ranges::to<std::vector>(); });
}

auto triangulate(const ON_FontGlyph& glyph, double scale, double tolerance) -> std::expected<Glyph_shape, values::Rhino_error> {
    ON_Outline outline;
    ONX_ErrorCounter errors;
    ON_SimpleArray<ON_2dPoint> vertices;
    ON_SimpleArray<ON_3udex> triangles;
    double boundary_area{};
    double triangle_area{};
    const bool outlined = glyph.GetOutline(false, outline);
    const bool meshed = outline.FigureCount() == 0U || outline.GetOutlineMesh(tolerance / scale, 1.0, vertices, triangles, &boundary_area, &triangle_area, &errors) > 0U;
    const auto count = vertices.UnsignedCount();
    return values::require(meshed, values::Rhino_error::declined)
        .and_then([&] {
            return values::require(std::ranges::all_of(triangles, [count](const ON_3udex& triangle) { return std::max({triangle.i, triangle.j, triangle.k}) < count; }), values::Rhino_error::failed);
        })
        .transform([&] {
            return Glyph_shape{
                .vertices = std::move(vertices),
                .triangles = std::move(triangles),
                .metrics = {.boundary_area = boundary_area * scale * scale, .triangle_area = triangle_area * scale * scale, .errors = errors.ErrorCount(), .warnings = errors.WarningCount()},
                .outlined = outlined
            };
        });
}

auto shapes_of(std::span<const Placed_glyph> placed, double tolerance) -> std::expected<std::flat_map<const ON_FontGlyph*, Glyph_shape>, values::Rhino_error> {
    const auto distinct = placed | std::views::transform([](const Placed_glyph& glyph) static { return std::pair{&glyph.rendered.get(), glyph.scale}; })
                          | std::ranges::to<std::flat_map<const ON_FontGlyph*, double>>();
    return values::traverse(distinct,
        [tolerance](const auto& entry) {
            const auto [glyph, scale] = entry;
            return triangulate(*glyph, scale, tolerance).transform([glyph](Glyph_shape shape) { return std::pair{glyph, std::move(shape)}; });
        })
        .transform([](std::vector<std::pair<const ON_FontGlyph*, Glyph_shape>> shapes) {
            return std::move(shapes) | std::views::as_rvalue | std::ranges::to<std::flat_map<const ON_FontGlyph*, Glyph_shape>>();
        });
}

auto text_shape(std::span<const Placed_glyph> placed, const std::flat_map<const ON_FontGlyph*, Glyph_shape>& shapes) -> std::expected<Text_shape, values::Rhino_error> {
    return values::traverse(placed,
        [&shapes](const Placed_glyph& glyph) {
            const auto found = shapes.find(&glyph.rendered.get());
            return values::require(found != shapes.end(), values::Rhino_error::failed)
                .and_then([&] { return values::require(found->second.outlined || ON_IsUnicodeSpaceOrControlCodePoint(glyph.code_point) != 0, values::Rhino_error::declined); })
                .transform([&] { return std::cref(found->second); });
        })
        .and_then([&](const std::vector<std::reference_wrapper<const Glyph_shape>>& used) {
            std::vector<std::size_t> starts(used.size());
            std::transform_exclusive_scan(used.begin(), used.end(), starts.begin(), 0UZ, std::plus{}, [](const Glyph_shape& shape) static { return std::size_t{shape.vertices.UnsignedCount()}; });
            const auto total = std::ranges::fold_left(used, 0UZ, [](std::size_t sum, const Glyph_shape& shape) static { return sum + shape.vertices.UnsignedCount(); });
            return values::bounded_count<int>(total).transform([&](int) {
                return Text_shape{
                    .vertices = std::views::zip_transform(
                                    [](const Placed_glyph& glyph, const Glyph_shape& shape) {
                                        return std::span{shape.vertices} | std::views::transform([pen = glyph.pen, scale = glyph.scale](const ON_2dPoint& point) {
                                            return ON_3dPoint{pen.x + point.x * scale, pen.y + point.y * scale, 0.0};
                                        });
                                    },
                                    placed,
                                    used)
                                | std::views::join
                                | std::ranges::to<std::vector>(),
                    .faces = std::views::zip_transform(
                                 [](const Glyph_shape& shape, std::size_t start) {
                                     return std::span{shape.triangles} | std::views::transform([base = static_cast<int>(start)](const ON_3udex& triangle) {
                                         const auto last = base + static_cast<int>(triangle.k);
                                         return ON_MeshFace{.vi = {base + static_cast<int>(triangle.i), base + static_cast<int>(triangle.j), last, last}};
                                     });
                                 },
                                 used,
                                 starts)
                             | std::views::join
                             | std::ranges::to<std::vector>(),
                    .metrics = std::ranges::fold_left(used, rhino_glyph_mesh_metrics{}, [](const rhino_glyph_mesh_metrics& sum, const Glyph_shape& shape) static {
                        return rhino_glyph_mesh_metrics{
                            .boundary_area = sum.boundary_area + shape.metrics.boundary_area,
                            .triangle_area = sum.triangle_area + shape.metrics.triangle_area,
                            .errors = sum.errors + shape.metrics.errors,
                            .warnings = sum.warnings + shape.metrics.warnings
                        };
                    })
                };
            });
        });
}

auto written_mesh(const Text_shape& shape, ON_Mesh& out) -> std::expected<rhino_glyph_mesh_metrics, values::Rhino_error> {
    out = ON_Mesh{};
    return values::assign_range(out.DoublePrecisionVertices(), shape.vertices).and_then([&] { return values::assign_range(out.m_F, shape.faces); }).transform([&] {
        out.UpdateSinglePrecisionVertices();
        out.ComputeFaceNormals();
        out.ComputeVertexNormals();
        return shape.metrics;
    });
}

auto text_mesh(const ON_Font& font, const ON_wString& source, double height, double tolerance, ON_Mesh& out) -> std::expected<rhino_glyph_mesh_metrics, values::Rhino_error> {
    ON_SimpleArray<const ON_FontGlyph*> glyphs;
    ON_TextBox bounds;
    ON_FontGlyph::GetGlyphList(source, &font, ON_UnicodeCodePoint::ON_LineFeed, glyphs, bounds);
    const auto rendered = glyphs | std::views::transform([](const ON_FontGlyph* glyph) static {
        return Text_glyph{.code_point = glyph->CodePoint(), .rendered = glyph->IsEndOfLineCodePoint() ? nullptr : glyph->RenderGlyph(true)};
    }) | std::ranges::to<std::vector>();
    const auto& metrics = font.FontMetrics();
    return placed_glyphs(rendered, height, metrics.LineSpace() * metrics.GlyphScale(height))
        .and_then([tolerance](const std::vector<Placed_glyph>& placed) {
            return shapes_of(placed, tolerance).and_then([&placed](const std::flat_map<const ON_FontGlyph*, Glyph_shape>& shapes) { return text_shape(placed, shapes); });
        })
        .and_then([&out](const Text_shape& shape) { return written_mesh(shape, out); });
}

// --- [FONTS]

auto managed_font(const ON_wString& family, const rhino_typeface& stated) -> std::expected<std::reference_wrapper<const ON_Font>, values::Rhino_error> {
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

auto installed_face(const std::wstring& face) -> bool {
    const auto& fonts = ON_Font::InstalledFontList();
    ON_Font description;
    return fonts.FromFamilyName(face.c_str(), nullptr) != nullptr || fonts.FromWindowsLogfontName(face.c_str()) != nullptr || fonts.FromPostScriptName(face.c_str()) != nullptr
           || (description.SetFromFontDescription(face.c_str()) && description.InstalledFont(false) != nullptr);
}

auto missing_face(const ON_Font& font) -> std::optional<std::wstring> {
    return font.IsInstalledFont() ? std::nullopt : std::optional{font_name(font)};
}

auto missing_faces(const CRhinoDoc& doc, const ON_Annotation& annotation) -> std::vector<std::wstring> {
    const auto* const parent = CRhinoDimStyle::ParentDimstyle(&doc, annotation.DimensionStyleId());
    const auto base = annotation.FontSubstituted(parent) ? std::optional{font_name(annotation.FontCharacteristics(parent))} : missing_face(annotation.Font(parent));
    const auto runs = values::borrowed(annotation.Text()).and_then([](const ON_TextContent& text) static { return values::borrowed(text.TextRuns(true)); });
    const auto parts = std::views::transform([](const ON_TextRun& run) static {
        const auto* const stack = run.m_stacked_text;
        return std::array<const ON_TextRun*, 3>{&run, stack ? stack->m_top_run : nullptr, stack ? stack->m_bottom_run : nullptr};
    });
    const auto faces = std::views::transform([](const ON_TextRun* run) static {
        return values::borrowed(run).and_then([](const ON_TextRun& part) static { return values::borrowed(part.Font()); }).and_then(missing_face);
    });
    const auto lines = std::views::indices(runs ? runs->Count() : 0) | std::views::transform([&runs](int index) { return values::borrowed((*runs)[index]); });
    return std::views::concat(base, lines | std::views::join | parts | std::views::join | faces | std::views::join) | std::ranges::to<std::vector>();
}

auto missing_census(CRhinoDoc& doc) -> Missing_fonts {
    const auto style_faces = std::views::transform([](const CRhinoDimStyle& style) static {
        return style.FontSubstituted() ? std::optional{font_name(style.FontCharacteristics())} : missing_face(style.Font());
    }) | std::views::join;
    CRhinoObjectIterator objects{doc, CRhinoObjectIterator::undeleted_and_idef_objects, CRhinoObjectIterator::active_and_reference_objects};
    objects.SetObjectFilter(static_cast<unsigned>(ON::annotation_object) | static_cast<unsigned>(ON::text_dot));
    const auto object_faces = std::views::transform([&doc](const CRhinoObject& object) {
        const auto annotation = values::borrowed(ON_Annotation::Cast(object.Geometry()));
        return annotation ? missing_faces(doc, *annotation)
                          : values::borrowed(ON_TextDot::Cast(object.Geometry()))
                                .and_then([](const ON_TextDot& dot) static { return values::borrowed(dot.FontFace()); })
                                .transform([](const wchar_t& face) static { return std::wstring{&face}; })
                                | std::views::filter(std::not_fn(installed_face)) | std::ranges::to<std::vector>();
    }) | std::views::join;
    return Missing_fonts{
        .count = doc.DocumentMissingFontTest(false, 0U, 0U),
        .names = std::views::concat(values::live_rows<&CRhinoDimStyleTable::DimStyleCount>(doc.m_dimstyle_table) | style_faces, values::objects_in(objects) | object_faces)
                 | std::views::filter([](const std::wstring& name) static { return !name.empty(); })
                 | std::ranges::to<std::flat_set<std::wstring>>()
    };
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

extern "C" rhino_status rhino_text_mesh_create(const rhino_typeface* font, rhino_text text, double height, double tolerance, void* mesh, rhino_glyph_mesh_metrics* metrics) noexcept {
    return values::boundary(
        values::borrowed(metrics),
        [=](const rhino_typeface& stated, ON_Mesh& out) {
            return values::all(values::positive(height), values::positive(tolerance))
                .and_then([&] { return values::build_from(std::bind_back(managed_font, std::cref(stated)), values::terminated_text(stated.family)); })
                .and_then([&](const ON_Font& face) { return values::terminated_text(text).and_then([&](const ON_wString& source) { return text_mesh(face, source, height, tolerance, out); }); });
        },
        values::borrowed(font),
        values::borrowed(static_cast<ON_Mesh*>(mesh)));
}

extern "C" rhino_status rhino_missing_fonts_read(uint32_t document, uint32_t* missing, rhino_rows names) noexcept {
    return values::boundary(
        values::borrowed(missing),
        [document](const rhino_rows& receiver) {
            return document_at(document).transform([&receiver](CRhinoDoc& found) {
                const auto census = missing_census(found);
                values::Text_rows texts;
                values::deliver(receiver, census.names | std::views::transform([&texts](const std::wstring& name) { return texts.view(name); }) | std::ranges::to<std::vector>());
                return census.count;
            });
        },
        values::receiver_of(names));
}

extern "C" rhino_status rhino_dimension_layer_read(uint32_t document, rhino_uuid* layer) noexcept {
    return values::boundary(values::borrowed(layer), [document] {
        return document_at(document).transform([](const CRhinoDoc& found) {
            const CRhinoDocProperties& properties = found.Properties();
            return std::bit_cast<rhino_uuid>(properties.UseDimensionLayer() ? dimension_layer_of(found, properties.DimensionLayerId()).value_or(ON_nil_uuid) : ON_nil_uuid);
        });
    });
}

extern "C" rhino_status rhino_dimension_layer_set(uint32_t document, rhino_uuid layer) noexcept {
    return values::boundary([document, layer] {
        return document_at(document).and_then([decoded = std::bit_cast<ON_UUID>(layer)](CRhinoDoc& found) {
            CRhinoDocProperties& properties = found.Properties();
            const bool used = !ON_UuidIsNil(decoded);
            return (used ? dimension_layer_of(found, decoded) : std::expected<ON_UUID, values::Rhino_error>{properties.DimensionLayerId()}).transform([&properties, used](const ON_UUID& kept) {
                properties.SetUseDimensionLayer(used, kept);
            });
        });
    });
}

}
