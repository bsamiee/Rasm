#include "rhino/document/annotation.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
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
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/document/editing.hpp"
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
    std::reference_wrapper<const ON_FontGlyph> rendered;
};

struct Placed_glyph {
    Text_glyph source;
    double scale;
    ON_2dPoint pen;
};

struct Glyph_shape {
    ON_SimpleArray<ON_2dPoint> vertices;
    ON_SimpleArray<ON_3udex> triangles;
    rhino_glyph_mesh_metrics metrics;
    bool outlined;
};

struct Mesh_totals {
    std::size_t vertices;
    std::size_t faces;
    rhino_glyph_mesh_metrics metrics;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FONTS]

auto resolve_font(const rhino_typeface& stated) -> std::expected<std::reference_wrapper<const ON_Font>, values::Rhino_error> {
    return values::build_from(
        [&stated](const ON_wString& family, const ON_wString& postscript) {
            const auto found = values::borrowed(stated.managed_font_serial == 0U ? nullptr : ON_Font::GetManagedFontFromSerialNumber(stated.managed_font_serial))
                                   .or_else([&postscript] { return values::borrowed(postscript.IsEmpty() ? nullptr : ON_Font::GetManagedFontFromPostScriptName(postscript.Array())); })
                                   .or_else([&stated, &family] {
                                       return values::borrowed(family.IsEmpty() ? nullptr
                                                                                : ON_Font::GetManagedFont(family.Array(),
                                                                                      ON_Font::FontWeightFromUnsigned(stated.weight),
                                                                                      ON_Font::FontStyleFromUnsigned(stated.style),
                                                                                      ON_Font::FontStretchFromUnsigned(stated.stretch),
                                                                                      stated.underlined,
                                                                                      stated.strikeout,
                                                                                      ON_FontMetrics::DefaultLineFeedRatio,
                                                                                      ON_Font::Default.LogfontCharSet()));
                                   });
            return values::present(found, stated.managed_font_serial == 0U && postscript.IsEmpty() && family.IsEmpty() ? values::Rhino_error::invalid : values::Rhino_error::missing);
        },
        values::terminated_text(stated.family),
        values::terminated_text(stated.postscript_name));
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

auto line_end(const Text_glyph& glyph) -> bool { return ON_FontGlyph::IsEndOfLineCodePoint(glyph.code_point); }

auto same_face(const Text_glyph& left, const Text_glyph& right) -> bool { return left.rendered.get().Font() == right.rendered.get().Font(); }

auto run_glyphs(std::span<const Text_glyph> run, double y, double height, bool kerning) -> std::expected<std::vector<Placed_glyph>, values::Rhino_error> {
    return values::present(run.front().rendered.get().Font(), values::Rhino_error::missing).and_then([&](const ON_Font& face) {
        const auto outline = face.FontUnitFontMetrics().GlyphScale(height);
        const auto spacing = face.FontMetrics().GlyphScale(height);
        ON_SimpleArray<double> offsets;
        const auto adjust = [&] {
            auto codes = run | std::views::transform(&Text_glyph::rendered) | std::views::transform(&ON_FontGlyph::CodePoint) | std::ranges::to<std::vector>();
            return ON_FontGlyph::GetGlyphListKerningOffsets(static_cast<unsigned int>(codes.size()), codes.data(), &face, offsets);
        };
        const auto pairs = kerning && run.size() > 1U ? adjust() : 0;
        const auto kerned = std::cmp_equal(pairs + 1, run.size()) ? pairs : 0;
        return values::require(std::isfinite(outline) && std::isfinite(spacing) && outline > 0.0 && spacing > 0.0, values::Rhino_error::declined).transform([&] {
            const auto place = [&](const Text_glyph& glyph, int index) {
                const double advance = glyph.rendered.get().GlyphBox().m_advance.i + (index < kerned ? offsets[index] : 0.0);
                return Placed_glyph{.source = glyph, .scale = outline, .pen = ON_2dPoint{advance * spacing, y}};
            };
            return std::views::zip_transform(place, run, std::views::indices(static_cast<int>(run.size()))) | std::ranges::to<std::vector>();
        });
    });
}

auto line_glyphs(std::span<const Text_glyph> line, double y, double height, bool kerning) -> std::expected<std::vector<Placed_glyph>, values::Rhino_error> {
    return values::traverse(line | std::views::chunk_by(same_face), [=](const auto& run) {
        return run_glyphs(std::span<const Text_glyph>{run}, y, height, kerning);
    }).transform([](const std::vector<std::vector<Placed_glyph>>& runs) static {
        auto glyphs = runs | std::views::join | std::ranges::to<std::vector>();
        auto positions = glyphs | std::views::transform(&Placed_glyph::pen) | std::views::transform(&ON_2dPoint::x);
        std::exclusive_scan(positions.begin(), positions.end(), positions.begin(), 0.0);
        return glyphs;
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
    const auto entry = [](const Placed_glyph& glyph) static { return std::pair{&glyph.source.rendered.get(), glyph.scale}; };
    auto [keys, scales] = (placed | std::views::transform(entry) | std::ranges::to<std::flat_map<const ON_FontGlyph*, double>>()).extract();
    return values::traverse(std::views::zip(keys, scales), [tolerance](const auto& item) {
        const auto& [glyph, scale] = item;
        return triangulate(*glyph, scale, tolerance);
    }).transform([&keys](std::vector<Glyph_shape> shapes) { return std::flat_map{std::sorted_unique, std::move(keys), std::move(shapes)}; });
}

auto write_mesh(ON_Mesh& out, std::span<const Placed_glyph> placed, std::span<const std::reference_wrapper<const Glyph_shape>> used) -> std::expected<rhino_glyph_mesh_metrics, values::Rhino_error> {
    const auto totals = std::ranges::fold_left(used, Mesh_totals{}, [](const Mesh_totals& sum, const Glyph_shape& shape) static {
        return Mesh_totals{
            .vertices = sum.vertices + shape.vertices.UnsignedCount(),
            .faces = sum.faces + shape.triangles.UnsignedCount(),
            .metrics = {
                .boundary_area = sum.metrics.boundary_area + shape.metrics.boundary_area,
                .triangle_area = sum.metrics.triangle_area + shape.metrics.triangle_area,
                .errors = sum.metrics.errors + shape.metrics.errors,
                .warnings = sum.metrics.warnings + shape.metrics.warnings
            }
        };
    });
    return values::all(values::bounded_count<int>(totals.vertices), values::bounded_count<int>(totals.faces)).and_then([&] {
        ON_SimpleArray<ON_3dPoint> vertices{totals.vertices};
        ON_SimpleArray<ON_MeshFace> faces{totals.faces};
        return values::require(std::cmp_greater_equal(vertices.Capacity(), totals.vertices) && std::cmp_greater_equal(faces.Capacity(), totals.faces), values::Rhino_error::out_of_memory)
            .transform([&] {
                std::ranges::for_each(std::views::zip(placed, used), [&](const auto& entry) {
                    const auto& [glyph, shape] = entry;
                    const int start = vertices.Count();
                    std::ranges::for_each(
                        shape.get().vertices, [&](const ON_2dPoint& point) { vertices.Append(ON_3dPoint{glyph.pen.x + point.x * glyph.scale, glyph.pen.y + point.y * glyph.scale, 0.0}); });
                    std::ranges::for_each(shape.get().triangles, [&](const ON_3udex& triangle) {
                        const int last = start + static_cast<int>(triangle.k);
                        faces.Append(ON_MeshFace{.vi = {start + static_cast<int>(triangle.i), start + static_cast<int>(triangle.j), last, last}});
                    });
                });
                out = ON_Mesh{};
                ON_SimpleArray<ON_3dPoint>& points = out.DoublePrecisionVertices();
                points = std::move(vertices);
                out.m_F = std::move(faces);
                out.UpdateSinglePrecisionVertices();
                out.ComputeFaceNormals();
                out.ComputeVertexNormals();
                return totals.metrics;
            });
    });
}

auto text_mesh(const ON_Font& font, const ON_wString& source, double height, double tolerance, double line_space_scale, bool kerning, ON_Mesh& out)
    -> std::expected<rhino_glyph_mesh_metrics, values::Rhino_error> {
    ON_SimpleArray<const ON_FontGlyph*> glyphs;
    ON_TextBox bounds;
    ON_FontGlyph::GetGlyphList(source, &font, ON_UnicodeCodePoint::ON_LineSeparator, glyphs, bounds);
    const auto& metrics = font.FontMetrics();
    return values::traverse(glyphs, [](const ON_FontGlyph* glyph) static {
        return values::present(glyph, values::Rhino_error::missing).and_then([](const ON_FontGlyph& original) static {
            return values::present(original.IsEndOfLineCodePoint() ? &original : original.RenderGlyph(true), values::Rhino_error::missing).transform([&original](const ON_FontGlyph& rendered) {
                return Text_glyph{.code_point = original.CodePoint(), .rendered = std::cref(rendered)};
            });
        });
    }).and_then([&](const std::vector<Text_glyph>& rendered) {
          return placed_glyphs(rendered, height, metrics.LineSpace() * metrics.GlyphScale(height) * line_space_scale, kerning);
      }).and_then([tolerance, &out](const std::vector<Placed_glyph>& placed) {
        return shapes_of(placed, tolerance).and_then([&](const auto& shapes) {
            return values::traverse(placed, [&](const Placed_glyph& glyph) {
                const auto found = shapes.find(&glyph.source.rendered.get());
                return values::require(found != shapes.end() && (found->second.outlined || ON_IsUnicodeSpaceOrControlCodePoint(glyph.source.code_point) != 0), values::Rhino_error::declined)
                    .transform([&] { return std::cref(found->second); });
            }).and_then([&](const auto& used) { return write_mesh(out, placed, used); });
        });
    });
}

// --- [MISSING_FONTS]

auto text_runs_of(const ON_Annotation& annotation [[clang::lifetimebound]]) {
    const auto runs =
        values::borrowed(annotation.Text()).and_then([](const ON_TextContent& text) static { return values::borrowed(text.HasDimensionTemplate() ? text.DimensionTemplate() : text.TextRuns(true)); });
    return std::views::indices(runs ? runs->Count() : 0) | std::views::transform([runs](int index) { return values::borrowed((*runs)[index]); }) | std::views::join;
}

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
    const auto faces = std::views::transform([](const ON_TextRun& run) static {
        const auto& stack = run.m_stacked_text == nullptr ? ON_StackedText::Empty : *run.m_stacked_text;
        return std::array<const ON_TextRun*, 3>{&run, stack.m_top_run, stack.m_bottom_run};
    })
                       | std::views::join
                       | std::views::transform([](const ON_TextRun* run) static { return values::borrowed(run == nullptr ? nullptr : run->Font()).and_then(missing_face); })
                       | std::views::join;
    return std::views::concat(base, text_runs_of(annotation) | faces) | std::ranges::to<std::vector>();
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
    return values::require(annotation.GetText3dCorners(corners.data()), values::Rhino_error::declined).transform([&corners] { return std::bit_cast<rhino_text_corners>(corners); });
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
        return values::present(shape, values::Rhino_error::failed)
            .and_then([](const ON_LinetypeShape& held) static { return values::present(held.Geometry(), values::Rhino_error::failed); })
            .and_then([](const ON_Geometry& geometry) static { return values::adopt(std::unique_ptr<ON_Geometry>{geometry.Duplicate()}, values::Rhino_error::out_of_memory); });
    }).transform([&receiver, &found](std::vector<std::unique_ptr<ON_Geometry>> copies) {
        const auto row = [](const std::unique_ptr<ON_Geometry>& copy, const ON_LinetypeShape* shape) static {
            return rhino_linetype_shape{.geometry = copy.get(), .local_offset = shape->LocalOffset()};
        };
        values::deliver(receiver, std::views::zip_transform(row, copies, std::span{found}) | std::ranges::to<std::vector>());
        std::ranges::for_each(copies, &std::unique_ptr<ON_Geometry>::release);
    });
}

// --- [TEXT_RUNS]

auto text_view(std::optional<const wchar_t&> source, values::Text_rows& texts) -> rhino_text {
    return source.transform([&texts](const wchar_t& head) { return texts.view(std::wstring_view{&head}); }).value_or(rhino_text{});
}

auto text_run_record(const ON_TextRun& run, values::Text_rows& texts) -> rhino_text_run {
    const auto color = run.Color();
    const bool has_color = color != ON_Color::UnsetColor;
    const auto face = values::borrowed(run.Font());
    const auto stack = values::borrowed(run.m_stacked_text);
    const auto from_face = [&face]<typename Read>(Read read) { return face.transform(read).value_or(std::invoke_result_t<Read&, const ON_Font&>{}); };
    const auto from_stack = [&stack, &texts](auto part) {
        return text_view(stack.and_then([part](const ON_StackedText& held) { return values::borrowed(std::invoke(part, held)); }).and_then([](const ON_TextRun& held) static {
            return values::borrowed(held.TextString());
        }),
            texts);
    };
    return {
        .text = text_view(values::borrowed(run.TextString()), texts),
        .display = text_view(values::borrowed(run.DisplayString()), texts),
        .font_family = from_face([&texts](const ON_Font& held) { return texts.view(held.FamilyName()); }),
        .postscript_name = from_face([&texts](const ON_Font& held) { return texts.view(held.PostScriptName()); }),
        .stacked_top = from_stack(&ON_StackedText::m_top_run),
        .stacked_bottom = from_stack(&ON_StackedText::m_bottom_run),
        .text_height = run.TextHeight(),
        .line_space_scale = run.LineSpaceScale(),
        .height_scale_factor = run.HeightScaleFactor(),
        .stack_height_fraction = run.StackHeightFraction(),
        .color = has_color ? rhino_color{.argb = values::argb_of(color)} : rhino_color{},
        .run_type = static_cast<std::uint32_t>(std::to_underlying(run.Type())),
        .stacked = static_cast<std::uint32_t>(std::to_underlying(run.IsStacked())),
        .managed_font_serial = from_face([](const ON_Font& held) static { return held.ManagedFontSerialNumber(); }),
        .font_weight = from_face([](const ON_Font& held) static { return static_cast<std::uint32_t>(std::to_underlying(held.FontWeight())); }),
        .font_style = from_face([](const ON_Font& held) static { return static_cast<std::uint32_t>(std::to_underlying(held.FontStyle())); }),
        .font_stretch = from_face([](const ON_Font& held) static { return static_cast<std::uint32_t>(std::to_underlying(held.FontStretch())); }),
        .stacked_separator = stack ? std::bit_cast<std::uint32_t>(stack->m_separator) : 0U,
        .list_depth = run.ListDepth(),
        .list_item_number = run.ListItemNumber(),
        .underlined = face && face->IsUnderlined(),
        .strikeout = face && face->IsStrikethrough(),
        .superscript = run.IsSuperscript(),
        .subscript = run.IsSubscript(),
        .apply_kerning = run.ApplyKerning(),
        .list_ordered = run.IsListOrdered(),
        .has_color = has_color,
        .has_font = face.has_value()
    };
}

auto optional_positive(double value) -> std::expected<double, values::Rhino_error> { return value == 0.0 ? std::expected<double, values::Rhino_error>{0.0} : values::positive(value); }

auto stacked_text(const rhino_text_run& row, wchar_t separator) -> std::expected<ON_wString, values::Rhino_error> {
    return values::build_from(
        [separator](const ON_wString& text, const ON_wString& top, const ON_wString& bottom) {
            const auto written = values::view_of(text);
            const bool evaluated = written.contains(L"%<");
            const bool parted = !top.IsEmpty() || !bottom.IsEmpty();
            return values::require(evaluated || (parted ? !values::view_of(top).contains(separator) : written.contains(separator)), values::Rhino_error::invalid).transform([&] {
                return evaluated || !parted ? text : top + separator + bottom;
            });
        },
        values::terminated_text(row.text),
        values::terminated_text(row.stacked_top),
        values::terminated_text(row.stacked_bottom));
}

auto append_run(ON_TextRunArray& runs, const rhino_text_run& row, const ON_Font& base) -> std::expected<void, values::Rhino_error> {
    const auto type = ON_TextRun::RunTypeFromUnsigned(row.run_type);
    const auto stated = ON_TextRun::StackedFromUnsigned(row.stacked);
    const auto role = row.superscript ? ON_TextRun::Stacked::kTop : row.subscript ? ON_TextRun::Stacked::kBottom : stated;
    const auto separator = row.stacked_separator == 0U ? ON_StackedText::Empty.m_separator : std::bit_cast<wchar_t>(row.stacked_separator);
    const auto append = [&](const ON_wString& text, const ON_wString& display, const ON_Font& face) {
        static_assert(sizeof(wchar_t) == sizeof(ON__UINT32));
        const auto points = values::view_of(text) | std::views::transform([](wchar_t unit) static { return std::bit_cast<ON__UINT32>(unit); }) | std::ranges::to<std::vector>();
        ON_TextRun* managed = ON_TextRun::GetManagedTextRun();
        ON_TextRun& run = *managed;
        runs.AppendRun(managed);
        run.SetType(type);
        run.SetFont(&face);
        run.SetTextHeight(row.text_height > 0.0 ? row.text_height : run.TextHeight());
        run.SetColor(row.has_color ? values::color_of(row.color) : ON_Color::UnsetColor);
        run.SetApplyKerning(row.apply_kerning);
        run.SetLineSpaceScale(row.line_space_scale > 0.0 ? row.line_space_scale : run.LineSpaceScale());
        run.SetHeightScaleFactor(row.height_scale_factor > 0.0 ? row.height_scale_factor : run.HeightScaleFactor());
        run.SetStackFractionHeight(row.stack_height_fraction > 0.0 ? row.stack_height_fraction : run.StackHeightFraction());
        run.SetListDepth(row.list_depth);
        run.SetIsListOrdered(row.list_ordered);
        run.SetListItemNumber(row.list_item_number);
        run.SetStacked(role);
        run.SetUnicodeString(points.size(), points.data());
        run.SetDisplayString(type == ON_TextRun::RunType::kField ? display.Array() : nullptr);
        return values::require(
            role != ON_TextRun::Stacked::kStacked || ON_TextContent::CreateStackedText(&run, text.Length(), points.data(), std::bit_cast<ON__UINT32>(separator)), values::Rhino_error::declined);
    };
    return values::all(values::require(std::cmp_equal(std::to_underlying(type), row.run_type) && std::cmp_equal(std::to_underlying(stated), row.stacked), values::Rhino_error::invalid),
        values::require(!(row.superscript && row.subscript) && (stated == ON_TextRun::Stacked::kNone || stated == role), values::Rhino_error::invalid),
        values::require(row.stacked_separator == 0U || ON_IsValidUnicodeCodePoint(row.stacked_separator) != 0, values::Rhino_error::invalid),
        optional_positive(row.text_height),
        optional_positive(row.line_space_scale),
        optional_positive(row.height_scale_factor),
        optional_positive(row.stack_height_fraction))
        .and_then([&] {
            return values::build_from(append,
                role == ON_TextRun::Stacked::kStacked ? stacked_text(row, separator) : values::terminated_text(row.text),
                values::terminated_text(row.display),
                row.has_font ? resolve_font(
                                   {.family = row.font_family,
                                       .postscript_name = row.postscript_name,
                                       .line_space_scale = row.line_space_scale,
                                       .managed_font_serial = row.managed_font_serial,
                                       .weight = row.font_weight,
                                       .style = row.font_style,
                                       .stretch = row.font_stretch,
                                       .underlined = row.underlined,
                                       .strikeout = row.strikeout,
                                       .kerning = row.apply_kerning,
                                       .reserved = {}})
                             : std::expected<std::reference_wrapper<const ON_Font>, values::Rhino_error>{base});
        });
}

auto write_runs(ON_Annotation& target, std::span<const rhino_text_run> rows) -> std::expected<void, values::Rhino_error> {
    const auto existing = values::borrowed(target.Text());
    const ON_Font& base = existing ? existing->DefaultFont() : ON_Font::Default;
    const auto dimension = values::borrowed(ON_Dimension::Cast(&target));
    const auto clear = [&] -> std::expected<void, values::Rhino_error> {
        std::ranges::for_each(dimension, [](ON_Dimension& held) static { held.SetUserText(L""); });
        target.ClearText();
        return {};
    };
    const auto write = [&] {
        ON_TextRunArray authored;
        return values::each(rows, [&](const rhino_text_run& row) { return append_run(authored, row, base); }).and_then([&] {
            auto content = existing ? std::make_unique<ON_TextContent>(*existing) : std::make_unique<ON_TextContent>();
            return values::require(content->CreateFromRuns(authored) && content->ComposeText(base), values::Rhino_error::declined).transform([&] {
                std::ranges::for_each(dimension, [&](ON_Dimension& held) {
                    content->SetDimensionTemplate(authored);
                    content->SetDimensionTemplateBaseline(existing && existing->DimensionTemplateFont() != nullptr ? existing->DimensionTemplateFont() : &base,
                        existing && existing->DimensionTemplateTextHeight() > 0.0 ? existing->DimensionTemplateTextHeight() : held.TextHeight(nullptr));
                    held.SetUserText(content->RtfText());
                });
                auto* transfer = content.get();
                target.SetText(transfer);
                static_cast<void>(content.release());
            });
        });
    };
    return rows.empty() ? clear() : write();
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_text_mesh_create(const rhino_typeface* font, rhino_text text, double height, double tolerance, void* mesh, rhino_glyph_mesh_metrics* metrics) noexcept {
    return values::boundary(
        values::borrowed(metrics),
        [=](const rhino_typeface& stated, ON_Mesh& out) {
            return values::all(values::positive(height), values::positive(tolerance), optional_positive(stated.line_space_scale))
                .and_then([&stated] { return resolve_font(stated); })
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
                values::deliver(receiver, text_runs_of(held) | std::views::transform([&texts](const ON_TextRun& run) { return text_run_record(run, texts); }) | std::ranges::to<std::vector>());
            });
        },
        values::receiver_of(runs));
}

extern "C" rhino_status rhino_annotation_runs_write(void* annotation, const rhino_text_run* _Nullable runs, size_t count) noexcept {
    return values::boundary([annotation, runs, count] { return values::build_from(write_runs, as_mutable<ON_Annotation>(annotation), values::elements_of(runs, count)); });
}

extern "C" rhino_status rhino_dim_angular_display_lines_read(const void* dimension, const void* style, double scale, rhino_angular_display* display) noexcept {
    return values::boundary(values::borrowed(display),
        [dimension, style, scale] { return values::build_from(angular_display, values::as<ON_DimAngular>(dimension), values::as<ON_DimStyle>(style), values::positive(scale)); });
}

extern "C" rhino_status rhino_annotation_text_corners_read(const void* annotation, rhino_text_corners* corners) noexcept {
    return values::boundary(values::borrowed(corners), [annotation] { return values::as<ON_Annotation>(annotation).and_then(text_corners); });
}

}
