#include "rhino/document/annotation.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <flat_set>
#include <functional>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "rhino/document/holds.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

namespace rhino::document {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(values::Same_layout<rhino_point2d, ON_2dPoint> && offsetof(rhino_point2d, y) == offsetof(ON_2dPoint, y));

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

struct Shape_entry {
    std::unique_ptr<ON_Geometry> geometry;
    double local_offset;
};

struct Managed_run_deleter {
    static auto operator()(ON_TextRun* _Nullable run) noexcept -> void { static_cast<void>(ON_TextRun::ReturnManagedTextRun(run)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CASTS]

template <std::derived_from<ON_Object> Derived>
auto as_mutable(void* _Nullable lent [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<Derived>, values::Rhino_error> {
    return values::present(static_cast<ON_Object*>(lent), values::Rhino_error::invalid).and_then([](ON_Object& object) static {
        return values::present(Derived::Cast(&object), values::Rhino_error::mismatched);
    });
}

// --- [FONTS]

auto resolve_font(std::uint32_t serial, const ON_wString& postscript, const ON_wString& family, std::uint32_t weight, std::uint32_t style, std::uint32_t stretch, bool underlined, bool strikeout)
    -> std::expected<std::reference_wrapper<const ON_Font>, values::Rhino_error> {
    const auto* const from_serial = serial != 0U ? ON_Font::GetManagedFontFromSerialNumber(serial) : nullptr;
    const auto* const from_postscript = from_serial == nullptr && !postscript.IsEmpty() ? ON_Font::GetManagedFontFromPostScriptName(postscript.Array()) : nullptr;
    const auto* const from_family = from_serial == nullptr && from_postscript == nullptr && !family.IsEmpty() ? ON_Font::GetManagedFont(family.Array(),
                                                                                                                    ON_Font::FontWeightFromUnsigned(weight),
                                                                                                                    ON_Font::FontStyleFromUnsigned(style),
                                                                                                                    ON_Font::FontStretchFromUnsigned(stretch),
                                                                                                                    underlined,
                                                                                                                    strikeout,
                                                                                                                    ON_FontMetrics::DefaultLineFeedRatio,
                                                                                                                    ON_Font::Default.LogfontCharSet())
                                                                                                              : nullptr;
    const auto* const found = from_serial != nullptr ? from_serial : from_postscript != nullptr ? from_postscript : from_family;
    return values::present(found, serial == 0U && postscript.IsEmpty() && family.IsEmpty() ? values::Rhino_error::invalid : values::Rhino_error::missing);
}

auto font_name(const ON_Font& font) -> std::wstring {
    const auto qualified = font.PostScriptName();
    const auto name = qualified.IsEmpty() ? font.FamilyName() : qualified;
    return {static_cast<const wchar_t*>(name)};
}

auto font_metrics_of(const ON_Font& face, values::Text_rows& texts) -> rhino_font_metrics {
    const auto& normalized = face.FontMetrics();
    const auto& units = face.FontUnitFontMetrics();
    const bool substituted = face.IsManagedSubstitutedFont();
    const auto* const substitute = substituted ? face.SubstituteFont() : nullptr;
    const int upm = units.UPM();
    return {
        .ascent = static_cast<double>(normalized.Ascent()),
        .descent = static_cast<double>(normalized.Descent()),
        .ascent_of_capital = static_cast<double>(normalized.AscentOfCapital()),
        .line_space = static_cast<double>(normalized.LineSpace()),
        .glyph_scale = normalized.GlyphScale(1.0),
        .substitute_name = substitute == nullptr ? rhino_text{} : texts.view(font_name(*substitute)),
        .units_per_em = upm > 0 ? upm : normalized.UPM(),
        .managed_font_serial = face.ManagedFontSerialNumber(),
        .is_substituted = substituted,
        .reserved = {}
    };
}

// --- [MESHES]

auto normalize_newlines(std::wstring_view source) -> ON_wString {
    const auto normalized = std::views::indices(source.size())
                            | std::views::filter([source](std::size_t index) { return source[index] != L'\n' || index == 0UZ || source[index - 1UZ] != L'\r'; })
                            | std::views::transform([source](std::size_t index) { return source[index] == L'\r' ? L'\n' : source[index]; })
                            | std::ranges::to<std::wstring>();
    return ON_wString{normalized.c_str()};
}

auto line_end(const Text_glyph& glyph) -> bool { return ON_FontGlyph::IsEndOfLineCodePoint(glyph.code_point); }

auto same_face(const Text_glyph& left, const Text_glyph& right) -> bool { return left.rendered != nullptr && right.rendered != nullptr && left.rendered->Font() == right.rendered->Font(); }

auto run_glyphs(std::span<const Text_glyph> run, double height, bool kerning) -> std::expected<std::vector<Placed_glyph>, values::Rhino_error> {
    return values::traverse(run, [](const Text_glyph& glyph) static {
        return values::present(glyph.rendered, values::Rhino_error::missing);
    }).and_then([&](const std::vector<std::reference_wrapper<const ON_FontGlyph>>& rendered) {
        return values::present(rendered.front().get().Font(), values::Rhino_error::missing).and_then([&](const ON_Font& face) {
            const auto outline = face.FontUnitFontMetrics().GlyphScale(height);
            const auto spacing = face.FontMetrics().GlyphScale(height);
            auto codes = rendered | std::views::transform([](const ON_FontGlyph& glyph) static { return glyph.CodePoint(); }) | std::ranges::to<std::vector>();
            ON_SimpleArray<double> offsets;
            const auto pairs = !kerning || codes.size() < 2U ? 0 : ON_FontGlyph::GetGlyphListKerningOffsets(static_cast<unsigned int>(codes.size()), codes.data(), &face, offsets);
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

auto line_glyphs(std::span<const Text_glyph> line, double y, double height, bool kerning) -> std::expected<std::vector<Placed_glyph>, values::Rhino_error> {
    return values::traverse(line | std::views::chunk_by(same_face), [height, kerning](const auto& run) {
        return run_glyphs(std::span<const Text_glyph>{run}, height, kerning);
    }).transform([y](const std::vector<std::vector<Placed_glyph>>& runs) {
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

auto placed_glyphs(std::span<const Text_glyph> glyphs, double height, double line_space, bool kerning) -> std::expected<std::vector<Placed_glyph>, values::Rhino_error> {
    return values::traverse(glyphs | std::views::chunk_by([](const Text_glyph& left, const Text_glyph&) static { return !line_end(left); }) | std::views::enumerate,
        [height, line_space, kerning](const auto& entry) {
            const auto& [row, line] = entry;
            return line_glyphs(std::span<const Text_glyph>{std::ranges::begin(line), std::ranges::find_if(line, line_end)}, -line_space * static_cast<double>(row), height, kerning);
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
    const auto distinct =
        placed | std::views::transform([](const Placed_glyph& glyph) static { return std::pair{&glyph.rendered.get(), glyph.scale}; }) | std::ranges::to<std::flat_map<const ON_FontGlyph*, double>>();
    return values::traverse(distinct, [tolerance](const auto& entry) {
        const auto [glyph, scale] = entry;
        return triangulate(*glyph, scale, tolerance).transform([glyph](Glyph_shape shape) { return std::pair{glyph, std::move(shape)}; });
    }).transform([](std::vector<std::pair<const ON_FontGlyph*, Glyph_shape>> shapes) {
        return std::move(shapes) | std::views::as_rvalue | std::ranges::to<std::flat_map<const ON_FontGlyph*, Glyph_shape>>();
    });
}

auto text_shape(std::span<const Placed_glyph> placed, const std::flat_map<const ON_FontGlyph*, Glyph_shape>& shapes) -> std::expected<Text_shape, values::Rhino_error> {
    return values::traverse(placed, [&shapes](const Placed_glyph& glyph) {
        const auto found = shapes.find(&glyph.rendered.get());
        return values::require(found != shapes.end(), values::Rhino_error::failed)
            .and_then([&] { return values::require(found->second.outlined || ON_IsUnicodeSpaceOrControlCodePoint(glyph.code_point) != 0, values::Rhino_error::declined); })
            .transform([&] { return std::cref(found->second); });
    }).and_then([&](const std::vector<std::reference_wrapper<const Glyph_shape>>& used) {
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

auto text_mesh(const ON_Font& font, const ON_wString& source, double height, double tolerance, double line_space_scale, bool kerning, ON_Mesh& out)
    -> std::expected<rhino_glyph_mesh_metrics, values::Rhino_error> {
    const auto normalized = normalize_newlines(values::view_of(source));
    ON_SimpleArray<const ON_FontGlyph*> glyphs;
    ON_TextBox bounds;
    ON_FontGlyph::GetGlyphList(normalized, &font, ON_UnicodeCodePoint::ON_LineFeed, glyphs, bounds);
    const auto rendered = glyphs | std::views::transform([](const ON_FontGlyph* glyph) static {
        return Text_glyph{.code_point = glyph->CodePoint(), .rendered = glyph->IsEndOfLineCodePoint() ? nullptr : glyph->RenderGlyph(true)};
    }) | std::ranges::to<std::vector>();
    const auto& metrics = font.FontMetrics();
    return placed_glyphs(rendered, height, metrics.LineSpace() * metrics.GlyphScale(height) * line_space_scale, kerning)
        .and_then([tolerance](const std::vector<Placed_glyph>& placed) {
            return shapes_of(placed, tolerance).and_then([&placed](const std::flat_map<const ON_FontGlyph*, Glyph_shape>& shapes) { return text_shape(placed, shapes); });
        })
        .and_then([&out](const Text_shape& shape) { return written_mesh(shape, out); });
}

// --- [MISSING_FONTS]

auto installed_face(const std::wstring& face) -> bool {
    const auto& fonts = ON_Font::InstalledFontList();
    ON_Font description;
    return fonts.FromFamilyName(face.c_str(), nullptr) != nullptr || fonts.FromWindowsLogfontName(face.c_str()) != nullptr || fonts.FromPostScriptName(face.c_str()) != nullptr
           || (description.SetFromFontDescription(face.c_str()) && description.InstalledFont(false) != nullptr);
}

auto missing_face(const ON_Font& font) -> std::optional<std::wstring> { return font.IsInstalledFont() ? std::nullopt : std::optional{font_name(font)}; }

auto missing_faces(const CRhinoDoc& doc, const ON_Annotation& annotation) -> std::vector<std::wstring> {
    const auto* const parent = CRhinoDimStyle::ParentDimstyle(&doc, annotation.DimensionStyleId());
    const auto base = annotation.FontSubstituted(parent) ? std::optional{font_name(annotation.FontCharacteristics(parent))} : missing_face(annotation.Font(parent));
    const auto runs = values::borrowed(annotation.Text()).and_then([](const ON_TextContent& text) static { return values::borrowed(text.TextRuns(true)); });
    const auto parts = std::views::transform([](const ON_TextRun& run) static {
        const auto* const stack = run.m_stacked_text;
        return std::array<const ON_TextRun*, 3>{&run, stack ? stack->m_top_run : nullptr, stack ? stack->m_bottom_run : nullptr};
    });
    const auto faces = std::views::transform(
        [](const ON_TextRun* run) static { return values::borrowed(run).and_then([](const ON_TextRun& part) static { return values::borrowed(part.Font()); }).and_then(missing_face); });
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
                                | std::views::filter(std::not_fn(installed_face))
                                | std::ranges::to<std::vector>();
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

auto line_record(const ON_Line& line) -> rhino_line { return {.from = std::bit_cast<rhino_point>(line.from), .to = std::bit_cast<rhino_point>(line.to)}; }

auto arc_record(const ON_Arc& arc) -> rhino_arc { return {.plane = values::plane_record(arc.plane), .radius = arc.radius, .angle = std::bit_cast<rhino_interval>(arc.DomainRadians())}; }

auto angular_display(const ON_DimAngular& dimension, const ON_DimStyle& style, double scale) -> std::expected<rhino_angular_display, values::Rhino_error> {
    std::array<ON_3dPoint, 4> rect{};
    static_cast<void>(dimension.GetTextRect(rect.data()));
    std::array<ON_Line, 2> lines{};
    std::array<bool, 2> has_line{};
    std::array<ON_Arc, 2> arcs{};
    std::array<bool, 2> has_arc{};
    return values::require(dimension.GetDisplayLines(nullptr, &style, scale, rect.data(), lines.data(), has_line.data(), arcs.data(), has_arc.data(), 2, 2), values::Rhino_error::declined)
        .transform([&] {
            return rhino_angular_display{
                .lines = {line_record(lines[0]), line_record(lines[1])},
                .arcs = {arc_record(arcs[0]), arc_record(arcs[1])},
                .has_line = {has_line[0], has_line[1]},
                .has_arc = {has_arc[0], has_arc[1]},
                .reserved = {}
            };
        });
}

auto text_corners(const ON_Annotation& annotation) -> std::expected<rhino_text_corners, values::Rhino_error> {
    std::array<ON_3dPoint, 4> corners{};
    return values::require(annotation.GetText3dCorners(corners.data()), values::Rhino_error::declined).transform([&corners] {
        return rhino_text_corners{
            .corners = {std::bit_cast<rhino_point>(corners[0]), std::bit_cast<rhino_point>(corners[1]), std::bit_cast<rhino_point>(corners[2]), std::bit_cast<rhino_point>(corners[3])}
        };
    });
}

// --- [LINETYPES]

auto set_linetype_taper(ON_Linetype& target, std::span<const rhino_point2d> points) -> std::expected<void, values::Rhino_error> {
    const auto remove = [&target] -> std::expected<void, values::Rhino_error> {
        target.RemoveTaper();
        return {};
    };
    const auto apply = [&target, points] {
        return values::each(points, [](const rhino_point2d& point) static {
            return values::all(values::valid(point.x), values::valid(point.y));
        }).and_then([points] {
              return values::simple_array_of(points, [](const rhino_point2d& point) static { return ON_2dPoint{point.x, point.y}; });
          }).and_then([&target](const ON_SimpleArray<ON_2dPoint>& taper) { return values::require(target.SetTaper(taper), values::Rhino_error::declined); });
    };
    return points.empty() ? remove() : apply();
}

auto read_linetype_shapes(const ON_Linetype& target, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<const ON_LinetypeShape*> found;
    static_cast<void>(target.GetLinetypeShapes(found));
    return values::traverse(std::span{found}, [](const ON_LinetypeShape* shape) static {
        return values::present(shape, values::Rhino_error::failed).and_then([](const ON_LinetypeShape& held) static {
            return values::present(held.Geometry(), values::Rhino_error::failed)
                .and_then([](const ON_Geometry& geometry) static { return values::adopt(std::unique_ptr<ON_Geometry>{geometry.Duplicate()}, values::Rhino_error::out_of_memory); })
                .transform([offset = held.LocalOffset()](std::unique_ptr<ON_Geometry> copy) { return Shape_entry{.geometry = std::move(copy), .local_offset = offset}; });
        });
    }).transform([&receiver](std::vector<Shape_entry> entries) {
        const auto rows = entries
                          | std::views::transform([](const Shape_entry& entry) static { return rhino_linetype_shape{.geometry = entry.geometry.get(), .local_offset = entry.local_offset}; })
                          | std::ranges::to<std::vector>();
        values::deliver(receiver, rows);
        std::ranges::for_each(entries, [](Shape_entry& entry) static { static_cast<void>(entry.geometry.release()); });
    });
}

// --- [TEXT_RUNS]

auto text_view(std::optional<const wchar_t&> source, values::Text_rows& texts) -> rhino_text {
    return source.transform([&texts](const wchar_t& head) { return texts.view(std::wstring_view{&head}); }).value_or(rhino_text{});
}

auto text_run_record(const ON_TextRun& run, values::Text_rows& texts) -> rhino_text_run {
    const auto* const face = run.Font();
    const auto* const stack = run.m_stacked_text;
    const auto color = run.Color();
    const bool has_color = color != ON_Color::UnsetColor;
    const auto stacked_text = [&texts](
                                  std::optional<const ON_TextRun&> part) { return text_view(part.and_then([](const ON_TextRun& held) static { return values::borrowed(held.TextString()); }), texts); };
    return {
        .text = text_view(values::borrowed(run.TextString()), texts),
        .display = text_view(values::borrowed(run.DisplayString()), texts),
        .font_family = face != nullptr ? texts.view(face->FamilyName()) : rhino_text{},
        .postscript_name = face != nullptr ? texts.view(face->PostScriptName()) : rhino_text{},
        .stacked_top = stacked_text(values::borrowed(stack).and_then([](const ON_StackedText& held) static { return values::borrowed(held.m_top_run); })),
        .stacked_bottom = stacked_text(values::borrowed(stack).and_then([](const ON_StackedText& held) static { return values::borrowed(held.m_bottom_run); })),
        .text_height = run.TextHeight(),
        .line_space_scale = run.LineSpaceScale(),
        .height_scale_factor = run.HeightScaleFactor(),
        .stack_height_fraction = run.StackHeightFraction(),
        .color = has_color ? rhino_color{.argb = values::argb_of(color)} : rhino_color{},
        .run_type = static_cast<std::uint32_t>(std::to_underlying(run.Type())),
        .stacked = static_cast<std::uint32_t>(std::to_underlying(run.IsStacked())),
        .managed_font_serial = face != nullptr ? face->ManagedFontSerialNumber() : 0U,
        .font_weight = face != nullptr ? static_cast<std::uint32_t>(std::to_underlying(face->FontWeight())) : 0U,
        .font_style = face != nullptr ? static_cast<std::uint32_t>(std::to_underlying(face->FontStyle())) : 0U,
        .font_stretch = face != nullptr ? static_cast<std::uint32_t>(std::to_underlying(face->FontStretch())) : 0U,
        .stacked_separator = stack != nullptr ? std::bit_cast<std::uint32_t>(stack->m_separator) : 0U,
        .list_depth = run.ListDepth(),
        .list_item_number = run.ListItemNumber(),
        .underlined = face != nullptr && face->IsUnderlined(),
        .strikeout = face != nullptr && face->IsStrikethrough(),
        .superscript = run.IsSuperscript(),
        .subscript = run.IsSubscript(),
        .apply_kerning = run.ApplyKerning(),
        .list_ordered = run.IsListOrdered(),
        .has_color = has_color,
        .has_font = face != nullptr
    };
}

auto set_unicode_string(ON_TextRun& run, const ON_wString& text) -> void {
    static_assert(sizeof(wchar_t) == sizeof(ON__UINT32));
    const auto points = values::view_of(text) | std::views::transform([](wchar_t unit) static { return std::bit_cast<ON__UINT32>(unit); }) | std::ranges::to<std::vector>();
    run.SetUnicodeString(points.size(), points.data());
}

auto optional_positive(double value) -> std::expected<double, values::Rhino_error> { return value == 0.0 ? std::expected<double, values::Rhino_error>{0.0} : values::positive(value); }

auto allocate_managed_run() -> std::expected<std::unique_ptr<ON_TextRun, Managed_run_deleter>, values::Rhino_error> {
    return values::present(ON_TextRun::GetManagedTextRun(), values::Rhino_error::out_of_memory).transform([](ON_TextRun& run) static {
        return std::unique_ptr<ON_TextRun, Managed_run_deleter>{&run};
    });
}

auto build_stacked_part(const ON_TextRun& parent, const ON_wString& text, ON_TextRun::Stacked role) -> std::expected<std::unique_ptr<ON_TextRun, Managed_run_deleter>, values::Rhino_error> {
    return allocate_managed_run().transform([&parent, &text, role](std::unique_ptr<ON_TextRun, Managed_run_deleter> child) {
        child->SetType(ON_TextRun::RunType::kText);
        child->SetFont(parent.Font());
        child->SetTextHeight(parent.TextHeight());
        child->SetColor(parent.Color());
        child->SetApplyKerning(parent.ApplyKerning());
        child->SetLineSpaceScale(parent.LineSpaceScale());
        child->SetHeightScaleFactor(parent.HeightScaleFactor());
        child->SetStackFractionHeight(parent.StackHeightFraction());
        child->SetStacked(role);
        set_unicode_string(*child, text);
        return child;
    });
}

auto build_text_run(const rhino_text_run& row) -> std::expected<std::unique_ptr<ON_TextRun, Managed_run_deleter>, values::Rhino_error> {
    const auto run_type = ON_TextRun::RunTypeFromUnsigned(row.run_type);
    const auto stacked = ON_TextRun::StackedFromUnsigned(row.stacked);
    return values::all(values::require(std::cmp_equal(std::to_underlying(run_type), row.run_type), values::Rhino_error::invalid),
        values::require(std::cmp_equal(std::to_underlying(stacked), row.stacked), values::Rhino_error::invalid),
        values::require(!(row.superscript && row.subscript), values::Rhino_error::invalid),
        values::require(row.stacked_separator == 0U || ON_IsValidUnicodeCodePoint(row.stacked_separator) != 0, values::Rhino_error::invalid),
        optional_positive(row.text_height),
        optional_positive(row.line_space_scale),
        optional_positive(row.height_scale_factor),
        optional_positive(row.stack_height_fraction))
        .and_then([&] {
            return values::build_from(
                [&](const ON_wString& text, const ON_wString& family, const ON_wString& postscript, const ON_wString& top_text, const ON_wString& bottom_text)
                    -> std::expected<std::unique_ptr<ON_TextRun, Managed_run_deleter>, values::Rhino_error> {
                    const auto face = row.has_font ? resolve_font(row.managed_font_serial, postscript, family, row.font_weight, row.font_style, row.font_stretch, row.underlined, row.strikeout)
                                                         .transform([](const ON_Font& held) static -> const ON_Font* { return &held; })
                                                   : std::expected<const ON_Font*, values::Rhino_error>{nullptr};
                    return face.and_then([&](const ON_Font* resolved_font) {
                        return allocate_managed_run().and_then(
                            [&](std::unique_ptr<ON_TextRun, Managed_run_deleter> run) -> std::expected<std::unique_ptr<ON_TextRun, Managed_run_deleter>, values::Rhino_error> {
                                run->SetType(run_type);
                                run->SetFont(resolved_font);
                                run->SetTextHeight(row.text_height > 0.0 ? row.text_height : run->TextHeight());
                                run->SetColor(row.has_color ? values::color_of(row.color) : ON_Color::UnsetColor);
                                run->SetApplyKerning(row.apply_kerning);
                                run->SetLineSpaceScale(row.line_space_scale > 0.0 ? row.line_space_scale : run->LineSpaceScale());
                                run->SetHeightScaleFactor(row.height_scale_factor > 0.0 ? row.height_scale_factor : run->HeightScaleFactor());
                                run->SetStackFractionHeight(row.stack_height_fraction > 0.0 ? row.stack_height_fraction : run->StackHeightFraction());
                                run->SetListDepth(row.list_depth);
                                run->SetIsListOrdered(row.list_ordered);
                                run->SetListItemNumber(row.list_item_number);
                                const auto apply_script = row.superscript ? +[](ON_TextRun& target) static { target.SetSuperscript(); }
                                                          : row.subscript ? +[](ON_TextRun& target) static { target.SetSubscript(); }
                                                                          : +[](ON_TextRun&) static {};
                                apply_script(*run);
                                run->SetStacked(stacked);
                                set_unicode_string(*run, text);
                                const auto attach_stack = [&] {
                                    return values::build_from(
                                        [&](std::unique_ptr<ON_TextRun, Managed_run_deleter> top, std::unique_ptr<ON_TextRun, Managed_run_deleter> bottom) {
                                            auto stack = std::make_unique<ON_StackedText>();
                                            stack->m_top_run = top.release();
                                            stack->m_bottom_run = bottom.release();
                                            stack->m_parent_run = run.get();
                                            stack->m_separator = row.stacked_separator != 0U ? static_cast<wchar_t>(row.stacked_separator) : static_cast<wchar_t>(ON_UnicodeCodePoint::ON_Slash);
                                            run->m_stacked_text = stack.release();
                                            return std::move(run);
                                        },
                                        build_stacked_part(*run, top_text, ON_TextRun::Stacked::kTop),
                                        build_stacked_part(*run, bottom_text, ON_TextRun::Stacked::kBottom));
                                };
                                return stacked == ON_TextRun::Stacked::kStacked ? attach_stack() : std::expected<std::unique_ptr<ON_TextRun, Managed_run_deleter>, values::Rhino_error>{std::move(run)};
                            });
                    });
                },
                values::terminated_text(row.text),
                values::terminated_text(row.font_family),
                values::terminated_text(row.postscript_name),
                values::terminated_text(row.stacked_top),
                values::terminated_text(row.stacked_bottom));
        });
}

auto clear_annotation_runs(const ON_Annotation& target) -> std::expected<void, values::Rhino_error> {
    ON_TextContent* empty = nullptr;
    target.SetText(empty);
    return {};
}

auto write_nonempty_runs(ON_Annotation& target, std::span<const rhino_text_run> rows) -> std::expected<void, values::Rhino_error> {
    ON_TextRunArray built;
    return values::each(rows, [&built](const rhino_text_run& row) {
        return build_text_run(row).transform([&built](std::unique_ptr<ON_TextRun, Managed_run_deleter> run) {
            ON_TextRun* raw = run.release();
            built.AppendRun(raw);
        });
    }).and_then([&] {
        auto content = target.Text() != nullptr ? std::make_unique<ON_TextContent>(*target.Text()) : std::make_unique<ON_TextContent>();
        const ON_Font& default_font = target.Text() != nullptr ? target.Text()->DefaultFont() : ON_Font::Default;
        return values::require(content->CreateFromRuns(built), values::Rhino_error::declined).transform([&] {
            static_cast<void>(content->ComposeText(default_font));
            ON_TextContent* raw = content.release();
            target.SetText(raw);
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_text_mesh_create(const rhino_typeface* font, rhino_text text, double height, double tolerance, void* mesh, rhino_glyph_mesh_metrics* metrics) noexcept {
    return values::boundary(
        values::borrowed(metrics),
        [=](const rhino_typeface& stated, ON_Mesh& out) {
            return values::all(values::positive(height), values::positive(tolerance), optional_positive(stated.line_space_scale))
                .and_then([&] {
                    return values::build_from(
                        [&stated](const ON_wString& family, const ON_wString& postscript) {
                            return resolve_font(stated.managed_font_serial, postscript, family, stated.weight, stated.style, stated.stretch, stated.underlined, stated.strikeout);
                        },
                        values::terminated_text(stated.family),
                        values::terminated_text(stated.postscript_name));
                })
                .and_then([&](const ON_Font& face) {
                    const double line_scale = stated.line_space_scale == 0.0 ? 1.0 : stated.line_space_scale;
                    return values::terminated_text(text).and_then([&](const ON_wString& source) { return text_mesh(face, source, height, tolerance, line_scale, stated.kerning, out); });
                });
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

extern "C" rhino_status rhino_font_metrics_read(const void* font, rhino_rows metrics) noexcept {
    return values::boundary(
        [font](const rhino_rows& receiver) {
            return values::present(static_cast<const ON_Font*>(font), values::Rhino_error::invalid).transform([&receiver](const ON_Font& face) {
                values::Text_rows texts;
                const auto row = font_metrics_of(face, texts);
                values::deliver(receiver, std::views::single(row));
            });
        },
        values::receiver_of(metrics));
}

extern "C" rhino_status rhino_linetype_taper_set(void* linetype, const rhino_point2d* _Nullable points, size_t count) noexcept {
    return values::boundary([linetype, points, count] { return values::build_from(set_linetype_taper, as_mutable<ON_Linetype>(linetype), values::elements_of(points, count)); });
}

extern "C" rhino_status rhino_linetype_shapes_read(const void* linetype, rhino_rows shapes) noexcept {
    return values::boundary(
        [linetype](const rhino_rows& receiver) { return values::as<ON_Linetype>(linetype).and_then([&receiver](const ON_Linetype& target) { return read_linetype_shapes(target, receiver); }); },
        values::receiver_of(shapes));
}

extern "C" rhino_status rhino_annotation_runs_read(const void* annotation, rhino_rows runs) noexcept {
    return values::boundary(
        [annotation](const rhino_rows& receiver) {
            return values::as<ON_Annotation>(annotation).transform([&receiver](const ON_Annotation& held) {
                values::Text_rows texts;
                const auto* const text = held.Text();
                const auto* const source = text == nullptr ? nullptr : text->TextRuns(true);
                const auto rows = std::views::indices(source == nullptr ? 0 : source->Count())
                                  | std::views::transform([source](int index) { return values::borrowed((*source)[index]); })
                                  | std::views::join
                                  | std::views::transform([&texts](const ON_TextRun& run) { return text_run_record(run, texts); })
                                  | std::ranges::to<std::vector>();
                values::deliver(receiver, rows);
            });
        },
        values::receiver_of(runs));
}

extern "C" rhino_status rhino_annotation_runs_write(void* annotation, const rhino_text_run* _Nullable runs, size_t count) noexcept {
    return values::boundary([annotation, runs, count] {
        return values::build_from([](ON_Annotation& target, std::span<const rhino_text_run> rows) static { return rows.empty() ? clear_annotation_runs(target) : write_nonempty_runs(target, rows); },
            as_mutable<ON_Annotation>(annotation),
            values::elements_of(runs, count));
    });
}

extern "C" rhino_status rhino_dim_angular_display_lines_read(const void* dimension, const void* style, double scale, rhino_angular_display* display) noexcept {
    return values::boundary(values::borrowed(display),
        [dimension, style, scale] { return values::build_from(angular_display, values::as<ON_DimAngular>(dimension), values::as<ON_DimStyle>(style), values::positive(scale)); });
}

extern "C" rhino_status rhino_annotation_text_corners_read(const void* annotation, rhino_text_corners* corners) noexcept {
    return values::boundary(values::borrowed(corners), [annotation] { return values::as<ON_Annotation>(annotation).and_then(text_corners); });
}

}
