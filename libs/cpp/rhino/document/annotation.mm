#include "annotation.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <iterator>
#include <list>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <unordered_map>
#include <utility>
#include <vector>

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSString.h>
#import <Foundation/NSValue.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/pixels.h"
#include "rhino/pixels.hxx"
#include "rhino/text.hxx"

#include "annotation.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::each;
using data::outcomes::filled;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::document {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Text_glyph {
    ON__UINT32 code_point;
    std::reference_wrapper<const ON_FontGlyph> rendered;
};

struct Glyph_shape {
    ON_SimpleArray<ON_2dPoint> vertices;
    ON_SimpleArray<ON_3udex> triangles;
    rhino_glyph_mesh_metrics metrics{};
    bool outlined{};
};

struct Placed_glyph {
    std::reference_wrapper<const Glyph_shape> shape;
    ON_2dPoint origin;
};

struct Glyph_run_font {
    std::unique_ptr<const __CTFont, std::constant_wrapper<CFRelease>> font;
    std::unique_ptr<const __CFDictionary, std::constant_wrapper<CFRelease>> variation;
    CGAffineTransform matrix;
    std::unordered_map<CGGlyph, Glyph_shape> shapes;
};

struct Shaped_glyphs {
    std::list<Glyph_run_font> fonts;
    std::vector<Placed_glyph> placed;
    std::vector<CGGlyph> indices;
    std::vector<CGPoint> positions;
};

struct Mesh_totals {
    std::size_t vertices;
    std::size_t faces;
    rhino_glyph_mesh_metrics metrics;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FONTS]

namespace {

auto font_name(const ON_Font& font) -> std::wstring {
    const auto qualified = font.PostScriptName();
    const auto name = qualified.IsEmpty() ? font.FamilyName() : qualified;
    return {static_cast<const wchar_t*>(name)};
}

auto font_metrics_of(values::Text_rows& texts, const ON_Font& face) -> std::expected<rhino_font_metrics, values::Rhino_error> {
    const auto& normalized = face.FontMetrics();
    const int upm = face.FontUnitFontMetrics().UPM();
    return texts.try_view(borrowed(face.SubstituteFont()), font_name).transform([&](rhino_text name) {
        return rhino_font_metrics{
            .ascent = static_cast<double>(normalized.Ascent()),
            .descent = static_cast<double>(normalized.Descent()),
            .ascent_of_capital = static_cast<double>(normalized.AscentOfCapital()),
            .line_space = static_cast<double>(normalized.LineSpace()),
            .glyph_scale = normalized.GlyphScale(1.0),
            .substitute_name = name,
            .units_per_em = upm > 0 ? upm : normalized.UPM(),
            .managed_font_serial = face.ManagedFontSerialNumber(),
            .is_substituted = face.IsManagedSubstitutedFont(),
            .reserved = {}
        };
    });
}

}

extern "C" rhino_status rhino_font_metrics_read(const ON_Font* font, rhino_rows metrics) noexcept { return values::boundary(metrics, font_metrics_of, borrowed(font)); }

// --- [SHAPING]

namespace {

template <typename Reference>
    requires std::is_pointer_v<Reference>
auto owned_cf(Reference resource) {
    return std::unique_ptr<std::remove_pointer_t<Reference>, std::constant_wrapper<CFRelease>>{resource};
}

auto text_string(std::span<const std::byte> bytes, NSStringEncoding encoding) {
    NSString* const string = bytes.empty() ? @"" : [[NSString alloc] initWithBytes:bytes.data() length:bytes.size() encoding:encoding];
    return require(string != nil, values::Rhino_error::invalid).transform([&] { return owned_cf((__bridge_retained CFStringRef)string); });
}

auto core_font(const ON_Font& font, double em_size, bool tabular) {
    bool substituted{};
    auto face = owned_cf(font.AppleCTFont(em_size, substituted));
    const auto numbered = [&] {
        const auto descriptor = owned_cf(CTFontCopyFontDescriptor(face.get()));
        const auto selected = owned_cf(CTFontDescriptorCreateCopyWithFeature(descriptor.get(), (__bridge CFNumberRef) @(kNumberSpacingType), (__bridge CFNumberRef) @(kMonospacedNumbersSelector)));
        return owned_cf(CTFontCreateCopyWithAttributes(face.get(), 0.0, nullptr, selected.get()));
    };
    return filled(tabular && face ? numbered() : std::move(face), values::Rhino_error::missing, [](const auto& held) static { return static_cast<bool>(held); });
}

auto attributed_text(CFStringRef text, CTFontRef font, bool kerning, double tracking) {
    NSMutableDictionary<NSString*, id>* const attributes = [NSMutableDictionary dictionary];
    attributes[(__bridge NSString*)kCTFontAttributeName] = (__bridge id)font;
    attributes[(__bridge NSString*)kCTForegroundColorFromContextAttributeName] = @YES;
    attributes[(__bridge NSString*)kCTKernAttributeName] = kerning ? nil : @0.0;
    attributes[(__bridge NSString*)kCTTrackingAttributeName] = std::fpclassify(tracking) == FP_ZERO ? nil : @(tracking);
    return owned_cf(CFAttributedStringCreate(kCFAllocatorDefault, text, (__bridge CFDictionaryRef)attributes));
}

}

auto shape_line(const ON_Font& font, std::wstring_view text, double em_size, bool kerning, double tracking, bool tabular) -> std::expected<std::shared_ptr<const __CTLine>, values::Rhino_error> {
    return all(values::positive(em_size), values::valid(tracking)).and_then([&] {
        return build_from(
            [&](const auto& string, const auto& face) {
                const auto attributed = attributed_text(string.get(), face.get(), kerning, tracking);
                auto line = owned_cf(CTLineCreateWithAttributedString(attributed.get()));
                return require(static_cast<bool>(line), values::Rhino_error::declined).transform([&] { return std::shared_ptr<const __CTLine>{std::move(line)}; });
            },
            text_string(std::as_bytes(std::span{text}), NSUTF32LittleEndianStringEncoding),
            core_font(font, em_size, tabular));
    });
}

// --- [MESHES]

namespace {

auto triangulate(const ON_Outline& outline, double scale, double tolerance, bool outlined, unsigned int outline_errors = 0U) -> std::expected<Glyph_shape, values::Rhino_error> {
    Glyph_shape shape;
    ONX_ErrorCounter errors;
    const bool meshed =
        outline.FigureCount() == 0U || outline.GetOutlineMesh(tolerance / scale, 1.0, shape.vertices, shape.triangles, &shape.metrics.boundary_area, &shape.metrics.triangle_area, &errors) > 0U;
    const auto indexed = [&] {
        const auto count = shape.vertices.UnsignedCount();
        return std::ranges::all_of(shape.triangles, [count](const ON_3udex& triangle) { return std::max({triangle.i, triangle.j, triangle.k}) < count; });
    };
    return require(meshed, values::Rhino_error::declined).and_then([&] { return require(indexed(), values::Rhino_error::failed); }).transform([&] {
        std::ranges::for_each(shape.vertices, [scale](ON_2dPoint& point) { point *= scale; });
        shape.metrics.boundary_area = shape.metrics.boundary_area * scale * scale;
        shape.metrics.triangle_area = shape.metrics.triangle_area * scale * scale;
        shape.metrics.errors = outline_errors + errors.ErrorCount();
        shape.metrics.warnings = errors.WarningCount();
        shape.outlined = outlined;
        return std::move(shape);
    });
}

template <typename Key>
auto glyph_shape(std::unordered_map<Key, Glyph_shape>& shapes, Key key, std::invocable auto build) -> std::expected<std::reference_wrapper<const Glyph_shape>, values::Rhino_error> {
    return present(data::outcomes::find(std::as_const(shapes), key),
        [&] { return std::invoke(build).transform([&](Glyph_shape shape) { return std::cref(shapes.emplace(key, std::move(shape)).first->second); }); });
}

auto glyph_mesh(std::span<const Placed_glyph> placed) -> std::expected<values::Geometry_row<rhino_glyph_mesh_metrics, ON_Mesh>, values::Rhino_error> {
    const auto totals = std::ranges::fold_left(placed, Mesh_totals{}, [](const Mesh_totals& sum, const Placed_glyph& glyph) static {
        const auto& shape = glyph.shape.get();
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
    return all(values::bounded_count<int>(totals.vertices), values::bounded_count<int>(totals.faces)).and_then([&] {
        auto mesh = std::make_unique<ON_Mesh>();
        auto& vertices = mesh->DoublePrecisionVertices();
        auto& faces = mesh->m_F;
        vertices.Reserve(totals.vertices);
        faces.Reserve(totals.faces);
        return require(std::cmp_greater_equal(vertices.Capacity(), totals.vertices) && std::cmp_greater_equal(faces.Capacity(), totals.faces), values::Rhino_error::out_of_memory).transform([&] {
            std::ranges::for_each(placed, [&](const Placed_glyph& glyph) {
                const int start = vertices.Count();
                std::ranges::for_each(glyph.shape.get().vertices, [&](const ON_2dPoint& point) { vertices.Append(ON_3dPoint{glyph.origin.x + point.x, glyph.origin.y + point.y, 0.0}); });
                std::ranges::for_each(glyph.shape.get().triangles, [&](const ON_3udex& triangle) {
                    const int last = start + static_cast<int>(triangle.k);
                    faces.Append(ON_MeshFace{.vi = {start + static_cast<int>(triangle.i), start + static_cast<int>(triangle.j), last, last}});
                });
            });
            mesh->UpdateSinglePrecisionVertices();
            mesh->ComputeFaceNormals();
            mesh->ComputeVertexNormals();
            return values::Geometry_row<rhino_glyph_mesh_metrics, ON_Mesh>{.row = totals.metrics, .geometry = std::move(mesh)};
        });
    });
}

auto pair_adjustments(std::span<const Text_glyph> run, const ON_Font& font, bool kerning) -> ON_SimpleArray<double> {
    const auto offsets = [&] {
        auto codes = run | std::views::transform([](const Text_glyph& glyph) static { return glyph.rendered.get().CodePoint(); }) | std::ranges::to<std::vector>();
        ON_SimpleArray<double> adjustments;
        const int count = ON_FontGlyph::GetGlyphListKerningOffsets(static_cast<unsigned int>(codes.size()), codes.data(), &font, adjustments);
        return std::cmp_equal(count + 1, codes.size()) ? std::move(adjustments) : ON_SimpleArray<double>{};
    };
    return kerning && run.size() > 1U ? offsets() : ON_SimpleArray<double>{};
}

auto code_point_run(
    std::span<const Text_glyph> run, ON_2dPoint& pen, const rhino_text_mesh_parameters& parameters, std::unordered_map<const ON_FontGlyph*, Glyph_shape>& cache, std::vector<Placed_glyph>& placed)
    -> std::expected<void, values::Rhino_error> {
    return present(run.front().rendered.get().Font(), values::Rhino_error::missing).and_then([&](const ON_Font& font) {
        const auto scale = font.FontUnitFontMetrics().GlyphScale(parameters.height);
        const auto spacing = font.FontMetrics().GlyphScale(parameters.height);
        return all(values::positive(scale), values::positive(spacing)).and_then([&] {
            const auto offsets = pair_adjustments(run, font, parameters.kerning);
            return each(run | std::views::enumerate, [&](const auto& entry) {
                const auto& [index, glyph] = entry;
                const ON_FontGlyph& rendered = glyph.rendered;
                return glyph_shape(cache, &rendered, [&] {
                    ON_Outline outline;
                    const bool outlined = rendered.GetOutline(false, outline);
                    return triangulate(outline, scale, parameters.tolerance, outlined);
                }).and_then([&](const Glyph_shape& shape) {
                    const double shift = index < offsets.Count() ? offsets[static_cast<int>(index)] : 0.0;
                    const double advance = spacing * (rendered.GlyphBox().m_advance.i + shift);
                    return require(shape.outlined || ON_IsUnicodeSpaceOrControlCodePoint(glyph.code_point) != 0, values::Rhino_error::declined).transform([&] {
                        placed.push_back({.shape = shape, .origin = pen});
                        pen.x += advance + parameters.tracking;
                    });
                });
            });
        });
    });
}

auto code_point_mesh(const ON_Font& font, const ON_wString& source, const rhino_text_mesh_parameters& parameters, double line_space) {
    ON_SimpleArray<const ON_FontGlyph*> glyphs;
    ON_TextBox bounds;
    ON_FontGlyph::GetGlyphList(source, &font, ON_UnicodeCodePoint::ON_LineSeparator, glyphs, bounds);
    std::unordered_map<const ON_FontGlyph*, Glyph_shape> cache;
    std::vector<Placed_glyph> placed;
    placed.reserve(glyphs.UnsignedCount());
    const auto render = [](const ON_FontGlyph* original) static {
        const auto* const drawn = original == nullptr || original->IsEndOfLineCodePoint() ? original : original->RenderGlyph(true);
        return present(drawn, values::Rhino_error::missing).transform([&](const ON_FontGlyph& rendered) { return Text_glyph{.code_point = original->CodePoint(), .rendered = rendered}; });
    };
    return traverse(glyphs, render)
        .and_then([&](const std::vector<Text_glyph>& rendered) {
            const auto same_face = [](const Text_glyph& left, const Text_glyph& right) static { return left.rendered.get().Font() == right.rendered.get().Font(); };
            const auto ends = [](const Text_glyph& glyph) static { return ON_FontGlyph::IsEndOfLineCodePoint(glyph.code_point); };
            const auto same_line = [ends](const Text_glyph& left, const Text_glyph&) { return !ends(left); };
            return each(rendered | std::views::chunk_by(same_line) | std::views::enumerate, [&](const auto& entry) {
                const auto& [row, glyph_line] = entry;
                const auto line = std::span{glyph_line.begin(), glyph_line.end() - (ends(glyph_line.back()) ? 1 : 0)};
                ON_2dPoint pen{0.0, -line_space * static_cast<double>(row)};
                return each(line | std::views::chunk_by(same_face), [&](const auto& run) { return code_point_run(std::span<const Text_glyph>{run}, pen, parameters, cache, placed); });
            });
        })
        .and_then([&placed] { return glyph_mesh(placed); });
}

auto append_element(ON_OutlineAccumulator& accumulator, const CGPathElement& element) -> bool {
    const auto point = [](CGPoint value) static { return ON_2fPoint{static_cast<float>(value.x), static_cast<float>(value.y)}; };
    switch (element.type) {
    case kCGPathElementMoveToPoint:
        return accumulator.BeginFigure(ON_OutlineFigurePoint::Type::BeginFigureUnknown, point(*element.points));
    case kCGPathElementAddLineToPoint:
        return accumulator.AppendLine(point(*element.points));
    case kCGPathElementAddQuadCurveToPoint: {
        const auto points = std::views::counted(element.points, 2);
        return accumulator.AppendQuadraticBezier(point(points[0]), point(points[1]));
    }
    case kCGPathElementAddCurveToPoint: {
        const auto points = std::views::counted(element.points, 3);
        return accumulator.AppendCubicBezier(point(points[0]), point(points[1]), point(points[2]));
    }
    case kCGPathElementCloseSubpath:
        return accumulator.EndFigure(ON_OutlineFigurePoint::Type::EndFigureClosed);
    }
    return false;
}

auto path_mesh(CGPathRef path, unsigned int units, double scale, double tolerance) -> std::expected<Glyph_shape, values::Rhino_error> {
    ON_Outline outline;
    ON_OutlineAccumulator accumulator;
    return require(accumulator.BeginGlyphOutline(units, ON_OutlineFigure::Type::Perimeter, &outline), values::Rhino_error::declined)
        .and_then([&] {
            auto* const builder = &accumulator;
            __block rhino_status status = rhino_status_done;
            CGPathApplyWithBlock(path, ^(const CGPathElement* element) {
                status = status == rhino_status_done ? values::unpooled_catch(std::identity{},
                                                           [builder, element] {
                                                               const auto prior = builder->ErrorCount();
                                                               return append_element(*builder, *element) || builder->ErrorCount() == prior ? rhino_status_done : rhino_status_declined;
                                                           })
                                                     : status;
            });
            return values::outcome_of(status).and_then([&] { return require(accumulator.EndOutline(), values::Rhino_error::declined); });
        })
        .and_then([&] { return triangulate(outline, scale, tolerance, true, accumulator.ErrorCount()); });
}

auto run_font(std::list<Glyph_run_font>& cached, CTFontRef font, CGAffineTransform matrix) -> Glyph_run_font& {
    const auto same_matrix = [matrix](const Glyph_run_font& held) { return CGAffineTransformEqualToTransform(held.matrix, matrix); };
    const auto direct = data::outcomes::find(cached, [&](const Glyph_run_font& held) { return held.font.get() == font && same_matrix(held); });
    const auto resolve = [&] -> Glyph_run_font& {
        auto variation = owned_cf(CTFontCopyVariation(font));
        const auto matching = data::outcomes::find(cached, [&](const Glyph_run_font& held) {
            return same_matrix(held) && CFEqual(held.font.get(), font) && (held.variation.get() == variation.get() || (held.variation && variation && CFEqual(held.variation.get(), variation.get())));
        });
        return matching ? *matching : cached.emplace_back(owned_cf(static_cast<CTFontRef>(CFRetain(font))), std::move(variation), matrix, std::unordered_map<CGGlyph, Glyph_shape>{});
    };
    return direct ? *direct : resolve();
}

template <auto Direct, auto Copy, typename Value>
auto run_values(CTRunRef run [[clang::lifetimebound]], CFIndex count, std::vector<Value>& storage [[clang::lifetimebound]]) -> std::span<const Value> {
    const auto fill = [&] {
        storage.resize(static_cast<std::size_t>(count));
        Copy(run, CFRangeMake(0, count), storage.data());
        return std::span<const Value>{storage};
    };
    const auto* const direct = Direct(run);
    return direct == nullptr ? fill() : std::views::counted(direct, count);
}

auto pathless_glyph(CTRunRef run, CFStringRef source, CFIndex index, bool color) -> bool {
    const auto range = CFRangeMake(index, 1);
    const auto blank = [&] {
        CFIndex offset{};
        CTRunGetStringIndices(run, range, &offset);
        return offset >= 0 && offset < CFStringGetLength(source) && ON_IsUnicodeSpaceOrControlCodePoint(CFStringGetCharacterAtIndex(source, offset)) != 0;
    };
    return color ? blank() : CGRectIsEmpty(CTRunGetImageBounds(run, nullptr, range));
}

auto shaped_run(CTRunRef run, CFIndex count, CFStringRef source, double baseline, double layout_scale, double tolerance, Shaped_glyphs& shaped) -> std::expected<void, values::Rhino_error> {
    const auto attributes = CTRunGetAttributes(run);
    const auto font = attributes == nullptr ? nullptr : static_cast<CTFontRef>(CFDictionaryGetValue(attributes, kCTFontAttributeName));
    return require(font != nullptr, values::Rhino_error::missing).and_then([&] {
        const auto text_matrix = CTRunGetTextMatrix(run);
        const auto matrix = CGAffineTransformMake(text_matrix.a, text_matrix.b, text_matrix.c, text_matrix.d, 0.0, 0.0);
        auto& cached = run_font(shaped.fonts, font, matrix);
        const auto units = CTFontGetUnitsPerEm(font);
        const double units_per_point = static_cast<double>(units) / CTFontGetSize(font);
        const bool color = (CTFontGetSymbolicTraits(font) & kCTFontTraitColorGlyphs) != 0;
        const auto glyphs = run_values<CTRunGetGlyphsPtr, CTRunGetGlyphs>(run, count, shaped.indices);
        const auto positions = run_values<CTRunGetPositionsPtr, CTRunGetPositions>(run, count, shaped.positions);
        return values::positive(units_per_point).and_then([&](double factor) {
            const auto path_matrix = CGAffineTransformScale(matrix, factor, factor);
            const double scale = layout_scale / factor;
            return each(std::views::zip(glyphs, positions, std::views::indices(count)), [&](const auto& entry) {
                const auto& [glyph, position, index] = entry;
                return glyph_shape(cached.shapes, glyph, [&] {
                    const auto path = owned_cf(CTFontCreatePathForGlyph(font, glyph, &path_matrix));
                    return path && !CGPathIsEmpty(path.get()) ? path_mesh(path.get(), units, scale, tolerance) : std::expected<Glyph_shape, values::Rhino_error>{std::in_place};
                }).and_then([&](const Glyph_shape& shape) {
                    return require(shape.outlined || pathless_glyph(run, source, index, color), values::Rhino_error::unsupported).transform([&] {
                        shaped.placed.push_back({.shape = shape, .origin = ON_2dPoint{layout_scale * position.x, baseline + (layout_scale * position.y)}});
                    });
                });
            });
        });
    });
}

auto shaped_mesh(const ON_Font& font, rhino_text source, const rhino_text_mesh_parameters& parameters, double line_space) {
    return build_from(
        [&](const auto& text, const auto& face) {
            const auto& design = font.FontUnitFontMetrics();
            const auto& metrics = design.UPM() > 0 ? design : font.FontMetrics();
            const double scale = static_cast<double>(metrics.UPM()) * metrics.GlyphScale(parameters.height) / CTFontGetSize(face.get());
            const auto typesetter = values::positive(scale).and_then([&](double factor) { return values::valid(parameters.tracking / factor); }).and_then([&](double tracking) {
                const auto attributed = attributed_text(text.get(), face.get(), parameters.kerning, tracking);
                return filled(owned_cf(CTTypesetterCreateWithAttributedString(attributed.get())), values::Rhino_error::declined, [](const auto& held) static { return static_cast<bool>(held); });
            });
            Shaped_glyphs shaped;
            const auto shape = [&](CFRange range, double baseline) {
                const auto line = owned_cf(CTTypesetterCreateLine(typesetter->get(), range));
                return require(static_cast<bool>(line), values::Rhino_error::declined).and_then([&] {
                    const CFArrayRef runs = CTLineGetGlyphRuns(line.get());
                    return each(std::views::indices(CFArrayGetCount(runs)), [&](CFIndex index) {
                        const auto run = static_cast<CTRunRef>(CFArrayGetValueAtIndex(runs, index));
                        const auto count = CTRunGetGlyphCount(run);
                        return count == 0 ? std::expected<void, values::Rhino_error>{} : shaped_run(run, count, text.get(), baseline, scale, parameters.tolerance, shaped);
                    });
                });
            };
            const auto next = [&](const std::pair<CFIndex, double>& row) {
                const auto [start, baseline] = row;
                CFIndex end{};
                CFIndex contents{};
                CFStringGetLineBounds(text.get(), CFRangeMake(start, 0), nullptr, &end, &contents);
                const auto drawn = start == contents ? std::expected<void, values::Rhino_error>{} : shape(CFRangeMake(start, contents - start), baseline);
                return drawn.transform([&] { return end < CFStringGetLength(text.get()) ? std::optional{std::pair{end, baseline - line_space}} : std::nullopt; });
            };
            return typesetter.and_then([&](const auto&) { return data::outcomes::iterate(std::pair{CFIndex{}, 0.0}, next); }).and_then([&shaped](const auto&) { return glyph_mesh(shaped.placed); });
        },
        values::elements_of(source.units, source.count).and_then([](std::span<const std::uint16_t> units) static {
            return require(!std::ranges::contains(units, 0U), values::Rhino_error::invalid).and_then([&] { return text_string(std::as_bytes(units), NSUTF16LittleEndianStringEncoding); });
        }),
        core_font(font, 0.0, parameters.tabular));
}

auto text_mesh(const ON_Font& font, rhino_text text, const rhino_text_mesh_parameters& parameters) {
    const auto& metrics = font.FontMetrics();
    const auto spacing =
        all(values::positive(parameters.height), values::positive(parameters.tolerance), values::positive(parameters.line_space_scale), values::valid(parameters.tracking)).and_then([&] {
            return values::valid(metrics.LineSpace() * metrics.GlyphScale(parameters.height) * parameters.line_space_scale);
        });
    return spacing.and_then([&](double line_space) -> std::expected<values::Geometry_row<rhino_glyph_mesh_metrics, ON_Mesh>, values::Rhino_error> {
        switch (parameters.layout) {
        case rhino_text_layout_shaped:
            return text.count == 0U ? glyph_mesh({}) : shaped_mesh(font, text, parameters, line_space);
        case rhino_text_layout_code_points:
            return require(!parameters.tabular, values::Rhino_error::unsupported).and_then([&] { return values::terminated_text(text); }).and_then([&](const ON_wString& source) {
                return code_point_mesh(font, source, parameters, line_space);
            });
        }
        return std::unexpected{values::Rhino_error::invalid};
    });
}

}

extern "C" rhino_status rhino_text_mesh_create(const ON_Font* _Nullable font, rhino_text text, const rhino_text_mesh_parameters* parameters, rhino_rows mesh) noexcept {
    return values::boundary(
        mesh,
        [=](const rhino_text_mesh_parameters& layout) {
            const auto serial = layout.managed_font_serial;
            const auto face = borrowed(serial == 0U ? font : ON_Font::GetManagedFontFromSerialNumber(serial));
            return present(face, serial == 0U ? values::Rhino_error::invalid : values::Rhino_error::missing).and_then([&](const ON_Font& found) { return text_mesh(found, text, layout); });
        },
        borrowed(parameters));
}

// --- [TEXT_CONTENT]

namespace {

auto text_runs_of(const ON_Annotation& annotation [[clang::lifetimebound]]) {
    const auto runs = borrowed(annotation.Text()).and_then([](const ON_TextContent& text) static {
        const auto* const authored = text.DimensionTemplate();
        return borrowed(authored != nullptr ? authored : text.TextRuns(true));
    });
    return std::views::indices(runs ? runs->Count() : 0) | std::views::transform([runs](int index) { return borrowed((*runs)[index]); }) | std::views::join;
}

auto text_run_record(const ON_TextRun& run, values::Text_rows& texts) -> std::expected<rhino_text_run, values::Rhino_error> {
    const auto color = run.Color();
    const bool has_color = color != ON_Color::UnsetColor;
    const auto managed = [](const ON_Font& font) static { return present(font.ManagedFont(), values::Rhino_error::missing); };
    const auto& stack = run.m_stacked_text == nullptr ? ON_StackedText::Empty : *run.m_stacked_text;
    const auto from_stack = [&](std::optional<const ON_TextRun&> part) { return texts.try_view(borrowed(part ? part->TextString() : nullptr)); };
    return build_from(
        [&](rhino_text text, rhino_text display, const auto& face, rhino_text top, rhino_text bottom) {
            return rhino_text_run{
                .text = text,
                .display = display,
                .stacked_top = top,
                .stacked_bottom = bottom,
                .font = face ? &face->get() : nullptr,
                .text_height = run.TextHeight(),
                .line_space_scale = run.LineSpaceScale(),
                .height_scale_factor = run.HeightScaleFactor(),
                .stack_height_fraction = run.StackHeightFraction(),
                .color = has_color ? rhino_color{.argb = values::argb_of(color)} : rhino_color{},
                .run_type = static_cast<std::uint32_t>(std::to_underlying(run.Type())),
                .stacked = static_cast<std::uint32_t>(std::to_underlying(run.IsStacked())),
                .stacked_separator = run.m_stacked_text != nullptr ? std::bit_cast<std::uint32_t>(stack.m_separator) : 0U,
                .list_depth = run.ListDepth(),
                .list_item_number = run.ListItemNumber(),
                .superscript = run.IsSuperscript(),
                .subscript = run.IsSubscript(),
                .apply_kerning = run.ApplyKerning(),
                .list_ordered = run.IsListOrdered(),
                .has_color = has_color,
                .reserved = {}
            };
        },
        texts.try_view(borrowed(run.TextString())),
        texts.try_view(borrowed(run.DisplayString())),
        decode_optional(borrowed(run.Font()), managed),
        from_stack(borrowed(stack.m_top_run)),
        from_stack(borrowed(stack.m_bottom_run)));
}

auto stacked_text(const rhino_text_run& row, wchar_t separator) -> std::expected<ON_wString, values::Rhino_error> {
    return build_from(
        [separator](const ON_wString& text, const ON_wString& top, const ON_wString& bottom) {
            const auto written = values::wide_view(text);
            const bool evaluated = written.contains(L"%<");
            const bool parted = !top.IsEmpty() || !bottom.IsEmpty();
            return require(evaluated || (parted ? !values::wide_view(top).contains(separator) : written.contains(separator)), values::Rhino_error::invalid).transform([&] {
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
    const std::array sizes{
        std::pair{row.text_height, &ON_TextRun::SetTextHeight},
        std::pair{row.line_space_scale, &ON_TextRun::SetLineSpaceScale},
        std::pair{row.height_scale_factor, &ON_TextRun::SetHeightScaleFactor},
        std::pair{row.stack_height_fraction, &ON_TextRun::SetStackFractionHeight}
    };
    auto specified = sizes | std::views::filter([](const auto& setting) static { return setting.first != 0.0; });
    const auto append = [&](const ON_wString& text, const ON_wString& display, const ON_Font& face) {
        const auto codepoints = [](const ON_wString& source) static {
            return values::wide_view(source) | std::views::transform([](wchar_t unit) static { return std::bit_cast<ON__UINT32>(unit); }) | std::ranges::to<std::vector>();
        };
        ON_TextRun* managed = ON_TextRun::GetManagedTextRun();
        ON_TextRun& run = *managed;
        runs.AppendRun(managed);
        run.SetType(type);
        run.SetFont(&face);
        std::ranges::for_each(specified, [&run](const auto& setting) { std::invoke(setting.second, run, setting.first); });
        run.SetColor(row.has_color ? values::color_of(row.color) : ON_Color::UnsetColor);
        run.SetApplyKerning(row.apply_kerning);
        run.SetListDepth(row.list_depth);
        run.SetIsListOrdered(row.list_ordered);
        run.SetListItemNumber(row.list_item_number);
        run.SetStacked(role);
        run.SetUnicodeString(text.UnsignedLength(), codepoints(text).data());
        run.SetDisplayString(type == ON_TextRun::RunType::kField ? display.Array() : nullptr);
        const auto stack = [&] {
            const auto delimiter = std::bit_cast<ON__UINT32>(separator);
            return type == ON_TextRun::RunType::kField && !display.IsEmpty() && values::wide_view(text).contains(L"%<")
                       ? ON_TextContent::CreateStackedText(&run, display.Length(), codepoints(display).data(), delimiter)
                       : ON_TextContent::CreateStackedText(&run, text.Length(), run.UnicodeString(), delimiter);
        };
        return require(role != ON_TextRun::Stacked::kStacked || stack(), values::Rhino_error::declined);
    };
    return all(require(std::cmp_equal(std::to_underlying(type), row.run_type) && std::cmp_equal(std::to_underlying(stated), row.stacked), values::Rhino_error::invalid),
        require(!(row.superscript && row.subscript) && (stated == ON_TextRun::Stacked::kNone || stated == role), values::Rhino_error::invalid),
        require(row.stacked_separator == 0U || ON_IsValidUnicodeCodePoint(row.stacked_separator) != 0, values::Rhino_error::invalid),
        each(specified, [](const auto& setting) static { return values::positive(setting.first); }))
        .and_then([&] {
            return build_from(append,
                role == ON_TextRun::Stacked::kStacked ? stacked_text(row, separator) : values::terminated_text(row.text),
                values::terminated_text(row.display),
                present((row.font == nullptr ? base : *row.font).ManagedFont(), values::Rhino_error::missing));
        });
}

auto write_runs(ON_Annotation& target, std::span<const rhino_text_run> rows, std::int32_t& refused) -> std::expected<void, values::Rhino_error> {
    const auto existing = borrowed(target.Text());
    const ON_Font& base = existing ? existing->DefaultFont() : ON_Font::Default;
    const auto dimension = borrowed(ON_Dimension::Cast(&target));
    const auto clear = [&] -> std::expected<void, values::Rhino_error> {
        std::ranges::for_each(dimension, [](ON_Dimension& held) static { held.SetUserText(L""); });
        target.ClearText();
        return {};
    };
    const auto write = [&] {
        ON_TextRunArray authored;
        return each(
            rows, [&](const rhino_text_run& row) { return append_run(authored, row, base); }, values::naming(refused))
            .and_then([&] {
                auto content = existing ? std::make_unique<ON_TextContent>(*existing) : std::make_unique<ON_TextContent>();
                return require(content->CreateFromRuns(authored) && content->ComposeText(base), values::Rhino_error::declined).transform([&] {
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

extern "C" rhino_status rhino_annotation_runs_read(const ON_Geometry* annotation, rhino_rows runs) noexcept {
    return values::boundary(runs, [annotation](values::Text_rows& texts) {
        return values::as<ON_Annotation>(annotation).and_then([&texts](const ON_Annotation& held) {
            return traverse(text_runs_of(held), [&texts](const ON_TextRun& run) { return text_run_record(run, texts); });
        });
    });
}

extern "C" rhino_status rhino_annotation_runs_write(ON_Geometry* annotation, const rhino_text_run* _Nullable runs, size_t count, int32_t* refused) noexcept {
    return values::boundary(
        [runs, count](ON_Geometry& lent, std::int32_t& named) {
            return build_from(std::bind_back(write_runs, std::ref(named)), present(ON_Annotation::Cast(&lent), values::Rhino_error::mismatched), values::elements_of(runs, count));
        },
        borrowed(annotation),
        values::cleared(refused, -1));
}

// --- [MISSING_FONTS]

namespace {

auto missing_face(const auto& owner, const auto*... parent) -> std::optional<std::wstring> {
    const bool substituted = owner.FontSubstituted(parent...);
    const auto& font = substituted ? owner.FontCharacteristics(parent...) : owner.Font(parent...);
    return substituted || !font.IsInstalledFont() ? std::optional{font_name(font)} : std::nullopt;
}

auto missing_names(CRhinoDoc& doc) -> std::flat_set<std::wstring> {
    auto styles =
        values::live_rows<&CRhinoDimStyleTable::DimStyleCount>(doc.m_dimstyle_table) | std::views::transform([](const CRhinoDimStyle& style) static { return missing_face(style); }) | std::views::join;
    const auto run_faces = [](const ON_TextRun& run) static {
        const auto& stack = run.m_stacked_text == nullptr ? ON_StackedText::Empty : *run.m_stacked_text;
        return std::array<const ON_TextRun*, 3>{&run, stack.m_top_run, stack.m_bottom_run};
    };
    const auto annotations = [&](const ON_Annotation& annotation) {
        auto base = missing_face(annotation, CRhinoDimStyle::ParentDimstyle(&doc, annotation.DimensionStyleId()));
        auto runs = text_runs_of(annotation) | std::views::transform(run_faces) | std::views::join | std::views::transform([](const ON_TextRun* run) static {
            const auto* const font = run == nullptr ? nullptr : run->Font();
            return font && !font->IsInstalledFont() ? std::optional{font_name(*font)} : std::nullopt;
        }) | std::views::join;
        return std::views::concat(std::move(base), std::move(runs));
    };
    const auto dot_face = [](const ON_TextDot& dot) static -> std::optional<std::wstring> {
        const auto* const name = dot.FontFace();
        ON_Font description;
        const bool installed = name == nullptr
                               || ON_Font::InstalledFontList().FromNames(name, name, name, nullptr, ON_Font::Weight::Unset, ON_Font::Stretch::Unset, ON_Font::Style::Unset, false, false)
                               || (description.SetFromFontDescription(name) && description.InstalledFont(false));
        return installed ? std::nullopt : std::optional{std::wstring{name}};
    };
    CRhinoObjectIterator objects{doc, CRhinoObjectIterator::undeleted_and_idef_objects, CRhinoObjectIterator::active_and_reference_objects};
    objects.SetObjectFilter(static_cast<unsigned>(ON::annotation_object) | static_cast<unsigned>(ON::text_dot));
    auto faces = values::objects_in(objects) | std::views::transform([&](const CRhinoObject& object) {
        const auto* const geometry = object.Geometry();
        return std::views::concat(borrowed(ON_Annotation::Cast(geometry)) | std::views::transform(annotations) | std::views::join, borrowed(ON_TextDot::Cast(geometry)).and_then(dot_face));
    }) | std::views::join;
    return std::views::concat(std::move(styles), std::move(faces)) | std::views::filter([](const std::wstring& name) static { return !name.empty(); }) | std::ranges::to<std::flat_set<std::wstring>>();
}

}

extern "C" rhino_status rhino_missing_fonts_read(uint32_t document, uint32_t* missing, rhino_rows names) noexcept {
    return values::boundary(borrowed(missing), [document, &names] {
        return values::document_of(document).and_then([&names](CRhinoDoc& doc) {
            const auto count = doc.DocumentMissingFontTest(false, 0U, 0U);
            return each(values::receiver_of(names), [&doc](const rhino_rows& receiver) { return values::answer_texts(receiver, missing_names(doc)); }).transform([count] { return count; });
        });
    });
}

// --- [DIMENSIONS]

namespace {

auto dimension_layer_of(const CRhinoDoc& document, const ON_UUID& layer) -> std::expected<ON_UUID, values::Rhino_error> {
    const int index = document.m_layer_table.FindLayerFromId(layer, false, false, ON_UNSET_INT_INDEX);
    return index == ON_UNSET_INT_INDEX                   ? std::unexpected{values::Rhino_error::missing}
           : document.m_layer_table[index].IsReference() ? std::unexpected{values::Rhino_error::invalid}
                                                         : std::expected<ON_UUID, values::Rhino_error>{layer};
}

}

extern "C" rhino_status rhino_dimension_layer_set(uint32_t document, const rhino_uuid* _Nullable next, rhino_uuid* layer) noexcept {
    return values::boundary(borrowed(layer), [document, stated = borrowed(next)] {
        return (stated ? values::open_document(document) : values::document_of(document)).and_then([stated](CRhinoDoc& found) {
            CRhinoDocProperties& properties = found.Properties();
            const auto assign = [&](const rhino_uuid& wanted) {
                const auto id = std::bit_cast<ON_UUID>(wanted);
                const bool used = !ON_UuidIsNil(id);
                return (used ? dimension_layer_of(found, id) : std::expected<ON_UUID, values::Rhino_error>{properties.DimensionLayerId()}).transform([&](const ON_UUID& kept) {
                    properties.SetUseDimensionLayer(used, kept);
                });
            };
            return each(stated, assign).transform([&] {
                return std::bit_cast<rhino_uuid>(properties.UseDimensionLayer() ? dimension_layer_of(found, properties.DimensionLayerId()).value_or(ON_nil_uuid) : ON_nil_uuid);
            });
        });
    });
}

// --- [DISPLAY]

namespace {

template <typename Row, std::size_t Count, typename Record, std::regular_invocable<const Row&> Encode>
auto encode_drawn(const std::array<Row, Count>& rows, const std::array<bool, Count>& drawn, std::span<Record, Count> records, Encode encode) -> std::uint32_t {
    auto visible = std::views::indices(Count) | std::views::filter([&drawn](std::size_t index) { return drawn[index]; });
    const auto written = std::ranges::transform(visible, records.begin(), [&](std::size_t index) { return encode(rows[index]); });
    return static_cast<std::uint32_t>(written.out - records.begin());
}

auto display_of(const ON_Annotation& annotation, std::optional<const ON_DimStyle&> style, double scale) -> std::expected<values::Geometry_row<rhino_annotation_display>, values::Rhino_error> {
    std::array<ON_3dPoint, std::extent_v<decltype(rhino_annotation_display::text)>> text{};
    std::array<ON_Line, std::extent_v<decltype(rhino_annotation_display::lines)>> lines{};
    std::array<ON_Arc, std::extent_v<decltype(rhino_annotation_display::arcs)>> arcs{};
    std::array<bool, lines.size()> lined{};
    std::array<bool, arcs.size()> arced{};
    std::unique_ptr<ON_NurbsCurve> curve;
    const auto dimension = borrowed(ON_Dimension::Cast(&annotation));
    const bool has_text = dimension ? dimension->GetTextRect(text.data()) : annotation.GetText3dCorners(text.data());
    const auto draw = [&](auto render) {
        return build_from([&](const ON_DimStyle& stated, double factor) { return require(render(stated, factor), values::Rhino_error::declined); },
            present(style, values::Rhino_error::invalid),
            values::positive(scale));
    };
    const auto drawn = values::visit_object<ON_DimAngular, ON_DimOrdinate, ON_Leader, ON_Annotation>(annotation,
        data::outcomes::Overloaded{
            [&](const ON_DimAngular& angular) {
                return draw([&](const ON_DimStyle& stated, double factor) {
                    const auto ends = static_cast<int>(arcs.size());
                    return angular.GetDisplayLines(nullptr, &stated, factor, text.data(), lines.data(), lined.data(), arcs.data(), arced.data(), ends, ends);
                });
            },
            [&](const ON_DimOrdinate& ordinate) {
                return draw(
                    [&](const ON_DimStyle& stated, double factor) { return ordinate.GetDisplayLines(&stated, factor, text.data(), lines.data(), lined.data(), static_cast<int>(lines.size())); });
            },
            [&](const ON_Leader& leader) {
                return style ? values::positive(scale).transform([&](double factor) {
                    lined.front() = leader.LeaderHasLanding(&*style) && leader.LandingLine3d(&*style, factor, lines.front());
                    ON_DimStyle worn{*style};
                    worn.SetLeaderCurveType(leader.LeaderCurveType(&*style));
                    const auto* const cached = worn.LeaderCurveType() == ON_DimStyle::leader_curve_type::None ? nullptr : leader.Curve(&worn);
                    curve = cached != nullptr ? std::make_unique<ON_NurbsCurve>(*cached) : nullptr;
                })
                             : require(has_text, values::Rhino_error::declined);
            },
            [&](const ON_Annotation&) { return require(has_text, values::Rhino_error::declined); }
        });
    return drawn.transform([&] {
        rhino_annotation_display display{};
        std::ranges::transform(text, std::ranges::begin(display.text), [](const ON_3dPoint& corner) static { return std::bit_cast<rhino_point>(corner); });
        display.has_text = has_text;
        display.line_count = encode_drawn(lines, lined, std::span{display.lines}, values::line_record);
        display.arc_count = encode_drawn(arcs, arced, std::span{display.arcs}, values::arc_record);
        return values::Geometry_row<rhino_annotation_display>{.row = display, .geometry = std::move(curve)};
    });
}

}

extern "C" rhino_status rhino_annotation_display_read(const ON_Geometry* annotation, const ON_DimStyle* _Nullable style, double scale, rhino_rows display) noexcept {
    return values::boundary(display, [=] { return values::as<ON_Annotation>(annotation).and_then([=](const ON_Annotation& held) { return display_of(held, borrowed(style), scale); }); });
}

}
