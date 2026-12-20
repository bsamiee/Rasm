#include "rhino/document/annotation.h"

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#import <Foundation/NSString.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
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

#include "rhino/document/annotation.hpp"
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

// --- [MODELS] --------------------------------------------------------------------------

struct Missing_fonts {
    unsigned int count;
    std::flat_set<std::wstring> names;
};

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

auto font_metrics_of(const ON_Font& face, values::Text_rows& texts) -> std::expected<rhino_font_metrics, values::Rhino_error> {
    const auto& normalized = face.FontMetrics();
    const auto& units = face.FontUnitFontMetrics();
    const bool substituted = face.IsManagedSubstitutedFont();
    const auto* const substitute = substituted ? face.SubstituteFont() : nullptr;
    const int upm = units.UPM();
    return values::build_from(
        [&](rhino_text name) {
            return rhino_font_metrics{
                .ascent = static_cast<double>(normalized.Ascent()),
                .descent = static_cast<double>(normalized.Descent()),
                .ascent_of_capital = static_cast<double>(normalized.AscentOfCapital()),
                .line_space = static_cast<double>(normalized.LineSpace()),
                .glyph_scale = normalized.GlyphScale(1.0),
                .substitute_name = name,
                .units_per_em = upm > 0 ? upm : normalized.UPM(),
                .managed_font_serial = face.ManagedFontSerialNumber(),
                .is_substituted = substituted,
                .reserved = {}
            };
        },
        texts.try_view(values::borrowed(substitute), font_name));
}

// --- [SHAPING]

template <typename Reference>
    requires std::is_pointer_v<Reference>
auto owned_cf(Reference resource) {
    return std::unique_ptr<std::remove_pointer_t<Reference>, std::constant_wrapper<CFRelease>>{resource};
}

auto text_string(std::span<const std::byte> bytes, NSStringEncoding encoding) {
    NSString* const string = bytes.empty() ? @"" : [[NSString alloc] initWithBytes:bytes.data() length:bytes.size() encoding:encoding];
    return values::filled(owned_cf((__bridge_retained CFStringRef)string), values::Rhino_error::invalid, [](const auto& held) static { return static_cast<bool>(held); });
}

auto text_string(rhino_text text) {
    return values::elements_of(text.units, text.count).and_then([](std::span<const std::uint16_t> units) static {
        return values::require(!std::ranges::contains(units, 0U), values::Rhino_error::invalid).and_then([&] { return text_string(std::as_bytes(units), NSUTF16LittleEndianStringEncoding); });
    });
}

auto core_font(const ON_Font& font, double em_size, bool tabular) {
    bool substituted{};
    auto face = owned_cf(font.AppleCTFont(em_size, substituted));
    const auto numbered = [&] {
        const auto descriptor = owned_cf(CTFontCopyFontDescriptor(face.get()));
        constexpr int spacing = kNumberSpacingType;
        constexpr int monospaced = kMonospacedNumbersSelector;
        const auto type = owned_cf(CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &spacing));
        const auto selector = owned_cf(CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &monospaced));
        const auto selected = owned_cf(CTFontDescriptorCreateCopyWithFeature(descriptor.get(), type.get(), selector.get()));
        return owned_cf(CTFontCreateCopyWithAttributes(face.get(), 0.0, nullptr, selected.get()));
    };
    return values::filled(tabular && face ? numbered() : std::move(face), values::Rhino_error::missing, [](const auto& held) static { return static_cast<bool>(held); });
}

auto attributed_text(CFStringRef text, CTFontRef font, bool kerning, double tracking) {
    const auto attributes = owned_cf(CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks));
    CFDictionarySetValue(attributes.get(), kCTFontAttributeName, font);
    CFDictionarySetValue(attributes.get(), kCTForegroundColorFromContextAttributeName, kCFBooleanTrue);
    const auto numbers = std::array{
        std::pair{kCTKernAttributeName, kerning ? std::optional<double>{} : std::optional{0.0}},
        std::pair{kCTTrackingAttributeName, std::fpclassify(tracking) == FP_ZERO ? std::optional<double>{} : std::optional{tracking}}
    };
    std::ranges::for_each(numbers, [&attributes](const auto& entry) {
        const auto& [key, value] = entry;
        std::ranges::for_each(value, [&](double amount) {
            const auto number = owned_cf(CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &amount));
            CFDictionarySetValue(attributes.get(), key, number.get());
        });
    });
    return owned_cf(CFAttributedStringCreate(kCFAllocatorDefault, text, attributes.get()));
}

// --- [MESHES]

auto triangulate(const ON_Outline& outline, double scale, double tolerance, bool outlined, unsigned int outline_errors = 0U) -> std::expected<Glyph_shape, values::Rhino_error> {
    Glyph_shape shape;
    ONX_ErrorCounter errors;
    const bool meshed =
        outline.FigureCount() == 0U || outline.GetOutlineMesh(tolerance / scale, 1.0, shape.vertices, shape.triangles, &shape.metrics.boundary_area, &shape.metrics.triangle_area, &errors) > 0U;
    const auto indexed = [&] {
        const auto count = shape.vertices.UnsignedCount();
        return std::ranges::all_of(shape.triangles, [count](const ON_3udex& triangle) { return std::max({triangle.i, triangle.j, triangle.k}) < count; });
    };
    return values::require(meshed, values::Rhino_error::declined).and_then([&] { return values::require(indexed(), values::Rhino_error::failed); }).transform([&] {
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
    const auto found = shapes.find(key);
    return found == shapes.end() ? std::invoke(build).transform([&](Glyph_shape shape) { return std::cref(shapes.emplace(key, std::move(shape)).first->second); })
                                 : std::expected<std::reference_wrapper<const Glyph_shape>, values::Rhino_error>{std::cref(found->second)};
}

auto write_mesh(ON_Mesh& out, std::span<const Placed_glyph> placed) -> std::expected<rhino_glyph_mesh_metrics, values::Rhino_error> {
    const auto totals = std::ranges::fold_left(placed | std::views::transform(&Placed_glyph::shape), Mesh_totals{}, [](const Mesh_totals& sum, const Glyph_shape& shape) static {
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
                std::ranges::for_each(placed, [&](const Placed_glyph& glyph) {
                    const int start = vertices.Count();
                    std::ranges::for_each(glyph.shape.get().vertices, [&](const ON_2dPoint& point) { vertices.Append(ON_3dPoint{glyph.origin.x + point.x, glyph.origin.y + point.y, 0.0}); });
                    std::ranges::for_each(glyph.shape.get().triangles, [&](const ON_3udex& triangle) {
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

// --- [CODE_POINTS]

auto render_glyph(const ON_FontGlyph& original) -> std::expected<Text_glyph, values::Rhino_error> {
    return values::present(original.IsEndOfLineCodePoint() ? &original : original.RenderGlyph(true), values::Rhino_error::missing).transform([&original](const ON_FontGlyph& rendered) {
        return Text_glyph{.code_point = original.CodePoint(), .rendered = std::cref(rendered)};
    });
}

auto line_end(const Text_glyph& glyph) -> bool { return ON_FontGlyph::IsEndOfLineCodePoint(glyph.code_point); }

auto pair_adjustments(std::span<const Text_glyph> run, const ON_Font& font, bool kerning) -> ON_SimpleArray<double> {
    const auto offsets = [&] {
        auto codes = run | std::views::transform(&Text_glyph::rendered) | std::views::transform(&ON_FontGlyph::CodePoint) | std::ranges::to<std::vector>();
        ON_SimpleArray<double> adjustments;
        const int count = ON_FontGlyph::GetGlyphListKerningOffsets(static_cast<unsigned int>(codes.size()), codes.data(), &font, adjustments);
        return std::cmp_equal(count + 1, codes.size()) ? std::move(adjustments) : ON_SimpleArray<double>{};
    };
    return kerning && run.size() > 1U ? offsets() : ON_SimpleArray<double>{};
}

auto code_point_run(
    std::span<const Text_glyph> run, ON_2dPoint& pen, const rhino_text_mesh_parameters& parameters, std::unordered_map<const ON_FontGlyph*, Glyph_shape>& cache, std::vector<Placed_glyph>& placed)
    -> std::expected<void, values::Rhino_error> {
    return values::present(run.front().rendered.get().Font(), values::Rhino_error::missing).and_then([&](const ON_Font& font) {
        const auto scale = font.FontUnitFontMetrics().GlyphScale(parameters.height);
        const auto spacing = font.FontMetrics().GlyphScale(parameters.height);
        return values::all(values::positive(scale), values::positive(spacing)).and_then([&] {
            const auto offsets = pair_adjustments(run, font, parameters.kerning);
            return values::each(run | std::views::enumerate, [&](const auto& entry) {
                const auto& [index, glyph] = entry;
                const ON_FontGlyph& rendered = glyph.rendered.get();
                return glyph_shape(cache, &rendered, [&] {
                    ON_Outline outline;
                    const bool outlined = rendered.GetOutline(false, outline);
                    return triangulate(outline, scale, parameters.tolerance, outlined);
                }).and_then([&](const Glyph_shape& shape) {
                    const double shift = index < offsets.Count() ? offsets[static_cast<int>(index)] : 0.0;
                    const double advance = spacing * (rendered.GlyphBox().m_advance.i + shift);
                    return values::require(shape.outlined || ON_IsUnicodeSpaceOrControlCodePoint(glyph.code_point) != 0, values::Rhino_error::declined).transform([&] {
                        placed.push_back({.shape = std::cref(shape), .origin = pen});
                        pen.x += advance;
                    });
                });
            });
        });
    });
}

auto code_point_mesh(const ON_Font& font, const ON_wString& source, const rhino_text_mesh_parameters& parameters, double line_space, ON_Mesh& out)
    -> std::expected<rhino_glyph_mesh_metrics, values::Rhino_error> {
    ON_SimpleArray<const ON_FontGlyph*> glyphs;
    ON_TextBox bounds;
    ON_FontGlyph::GetGlyphList(source, &font, ON_UnicodeCodePoint::ON_LineSeparator, glyphs, bounds);
    std::unordered_map<const ON_FontGlyph*, Glyph_shape> cache;
    std::vector<Placed_glyph> placed;
    placed.reserve(glyphs.UnsignedCount());
    return values::traverse(glyphs, [](const auto& glyph) static { return values::present(glyph, values::Rhino_error::missing).and_then(render_glyph); })
        .and_then([&](const std::vector<Text_glyph>& rendered) {
            const auto same_face = [](const Text_glyph& left, const Text_glyph& right) static { return left.rendered.get().Font() == right.rendered.get().Font(); };
            const auto same_line = [](const Text_glyph& left, const Text_glyph&) static { return !line_end(left); };
            return values::each(rendered | std::views::chunk_by(same_line) | std::views::enumerate, [&](const auto& entry) {
                const auto& [row, glyph_line] = entry;
                const auto end = glyph_line.end() - (line_end(glyph_line.back()) ? 1 : 0);
                const std::span line{glyph_line.begin(), end};
                ON_2dPoint pen{0.0, -line_space * static_cast<double>(row)};
                return values::each(line | std::views::chunk_by(same_face), [&](const auto& run) {
                    return code_point_run(std::span<const Text_glyph>{run}, pen, parameters, cache, placed);
                });
            });
        })
        .and_then([&] { return write_mesh(out, placed); });
}

// --- [SHAPED_OUTLINES]

auto append_element(ON_OutlineAccumulator& accumulator, const CGPathElement& element) -> bool {
    const auto coordinates = [&element](std::ptrdiff_t count) {
        return std::views::counted(element.points, count) | std::views::transform([](CGPoint point) static { return ON_2fPoint{static_cast<float>(point.x), static_cast<float>(point.y)}; });
    };
    switch (element.type) {
    case kCGPathElementMoveToPoint:
        return accumulator.BeginFigure(ON_OutlineFigurePoint::Type::BeginFigureUnknown, coordinates(1).front());
    case kCGPathElementAddLineToPoint:
        return accumulator.AppendLine(coordinates(1).front());
    case kCGPathElementAddQuadCurveToPoint: {
        const auto points = coordinates(2);
        return accumulator.AppendQuadraticBezier(points[0], points[1]);
    }
    case kCGPathElementAddCurveToPoint: {
        const auto points = coordinates(3);
        return accumulator.AppendCubicBezier(points[0], points[1], points[2]);
    }
    case kCGPathElementCloseSubpath:
        return accumulator.EndFigure(ON_OutlineFigurePoint::Type::EndFigureClosed);
    }
    return false;
}

auto path_mesh(CGPathRef path, unsigned int units, double scale, double tolerance) -> std::expected<Glyph_shape, values::Rhino_error> {
    ON_Outline outline;
    ON_OutlineAccumulator accumulator;
    return values::require(accumulator.BeginGlyphOutline(units, ON_OutlineFigure::Type::Perimeter, &outline), values::Rhino_error::declined)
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
            return values::outcome_of(status).and_then([&] { return values::require(accumulator.EndOutline(), values::Rhino_error::declined); });
        })
        .and_then([&] { return triangulate(outline, scale, tolerance, true, accumulator.ErrorCount()); });
}

auto run_font(std::list<Glyph_run_font>& cached, CTFontRef font, CGAffineTransform matrix) -> Glyph_run_font& {
    const auto same_matrix = [matrix](const Glyph_run_font& held) { return CGAffineTransformEqualToTransform(held.matrix, matrix); };
    const auto direct = std::ranges::find_if(cached, [&](const Glyph_run_font& held) { return held.font.get() == font && same_matrix(held); });
    const auto resolve = [&] -> Glyph_run_font& {
        auto variation = owned_cf(CTFontCopyVariation(font));
        const auto matching = std::ranges::find_if(cached, [&](const Glyph_run_font& held) {
            return same_matrix(held) && CFEqual(held.font.get(), font)
                   && (held.variation.get() == variation.get() || (held.variation && variation && CFEqual(held.variation.get(), variation.get())));
        });
        return matching == cached.end() ? cached.emplace_back(owned_cf(static_cast<CTFontRef>(CFRetain(font))), std::move(variation), matrix, std::unordered_map<CGGlyph, Glyph_shape>{})
                                        : *matching;
    };
    return direct == cached.end() ? resolve() : *direct;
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

auto shaped_run(CTRunRef run, CFStringRef source, double baseline, double layout_scale, double tolerance, Shaped_glyphs& shaped) -> std::expected<void, values::Rhino_error> {
    const CFIndex count = CTRunGetGlyphCount(run);
    const auto append = [&] {
        const auto attributes = CTRunGetAttributes(run);
        const auto font = attributes == nullptr ? nullptr : static_cast<CTFontRef>(CFDictionaryGetValue(attributes, kCTFontAttributeName));
        return values::require(font != nullptr, values::Rhino_error::missing).and_then([&] {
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
                return values::each(std::views::zip(glyphs, positions, std::views::indices(count)), [&](const auto& entry) {
                    const auto& [glyph, position, index] = entry;
                    return glyph_shape(cached.shapes, glyph, [&] {
                        const auto path = owned_cf(CTFontCreatePathForGlyph(font, glyph, &path_matrix));
                        return path && !CGPathIsEmpty(path.get()) ? path_mesh(path.get(), units, scale, tolerance) : std::expected<Glyph_shape, values::Rhino_error>{std::in_place};
                    }).and_then([&](const Glyph_shape& shape) {
                        const auto place = [&] {
                            shaped.placed.push_back({.shape = std::cref(shape), .origin = ON_2dPoint{layout_scale * position.x, baseline + (layout_scale * position.y)}});
                            return std::expected<void, values::Rhino_error>{};
                        };
                        return shape.outlined ? place() : values::require(pathless_glyph(run, source, index, color), values::Rhino_error::unsupported);
                    });
                });
            });
        });
    };
    return count == 0 ? std::expected<void, values::Rhino_error>{} : append();
}

auto shaped_mesh(const ON_Font& font, rhino_text source, const rhino_text_mesh_parameters& parameters, double line_space, ON_Mesh& out)
    -> std::expected<rhino_glyph_mesh_metrics, values::Rhino_error> {
    return values::build_from(
        [&](const auto& text, const auto& face) {
            const auto& metrics = font.FontUnitFontMetrics();
            const double scale = static_cast<double>(metrics.UPM()) * metrics.GlyphScale(parameters.height) / CTFontGetSize(face.get());
            const auto attributed = attributed_text(text.get(), face.get(), parameters.kerning, 0.0);
            const auto typesetter = owned_cf(CTTypesetterCreateWithAttributedString(attributed.get()));
            Shaped_glyphs shaped;
            const auto shape = [&](NSRange range, double baseline) {
                const auto line = owned_cf(CTTypesetterCreateLine(typesetter.get(), CFRangeMake(static_cast<CFIndex>(range.location), static_cast<CFIndex>(range.length))));
                return values::require(static_cast<bool>(line), values::Rhino_error::declined).and_then([&] {
                    const CFArrayRef runs = CTLineGetGlyphRuns(line.get());
                    return values::each(std::views::indices(CFArrayGetCount(runs)),
                        [&](CFIndex index) { return shaped_run(static_cast<CTRunRef>(CFArrayGetValueAtIndex(runs, index)), text.get(), baseline, scale, parameters.tolerance, shaped); });
                });
            };
            return values::all(values::positive(scale), values::require(static_cast<bool>(typesetter), values::Rhino_error::declined)).and_then([&] {
                auto* const string = (__bridge NSString*)text.get();
                __block double baseline{};
                __block std::expected<void, values::Rhino_error> result;
                [string enumerateSubstringsInRange:NSMakeRange(0, string.length)
                                           options:NSStringEnumerationByLines | NSStringEnumerationSubstringNotRequired
                                        usingBlock:^(NSString*, NSRange range, NSRange, BOOL* stop) {
                                            const double position = std::exchange(baseline, baseline - line_space);
                                            const auto line = [&] { return values::unpooled_catch(values::outcome_of, [&] { return shape(range, position); }); };
                                            result = (range.length == 0U ? std::expected<void, values::Rhino_error>{} : line()).or_else([stop](values::Rhino_error refusal) {
                                                *stop = YES;
                                                return std::expected<void, values::Rhino_error>{std::unexpected{refusal}};
                                            });
                                        }];
                return result.and_then([&] { return write_mesh(out, shaped.placed); });
            });
        },
        text_string(source),
        core_font(font, 0.0, false));
}

auto text_mesh(rhino_text text, const rhino_text_mesh_parameters& parameters, ON_Mesh& out, std::invocable auto font_of) -> std::expected<rhino_glyph_mesh_metrics, values::Rhino_error> {
    return values::all(values::positive(parameters.height), values::positive(parameters.tolerance), values::positive(parameters.line_space_scale)).and_then(font_of).and_then([&](const ON_Font& font) {
        const auto& metrics = font.FontMetrics();
        const double spacing = metrics.LineSpace() * metrics.GlyphScale(parameters.height) * parameters.line_space_scale;
        return values::valid(spacing).and_then([&](double line_space) -> std::expected<rhino_glyph_mesh_metrics, values::Rhino_error> {
            switch (parameters.layout) {
            case rhino_text_layout_shaped:
                return text.count == 0U ? write_mesh(out, {}) : shaped_mesh(font, text, parameters, line_space, out);
            case rhino_text_layout_code_points:
                return values::terminated_text(text).and_then([&](const ON_wString& source) { return code_point_mesh(font, source, parameters, line_space, out); });
            }
            return std::unexpected{values::Rhino_error::invalid};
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
        return values::simple_array_of(points, [](const rhino_point2d& point) static { return ON_2dPoint{point.x, point.y}; }).and_then([&target](const ON_SimpleArray<ON_2dPoint>& taper) {
            return values::require(std::ranges::all_of(taper, &ON_2dPoint::IsValid), values::Rhino_error::invalid)
                .and_then([&] { return values::require(target.SetTaper(taper), values::Rhino_error::declined); });
        });
    };
    return points.empty() ? remove() : apply();
}

template <values::One_of<rhino_rows, rhino_owned_rows> Receiver>
auto read_linetype_shapes(const ON_Linetype& target, const Receiver& receiver) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<const ON_LinetypeShape*> found;
    const auto count = static_cast<std::size_t>(std::max(0, target.GetLinetypeShapes(found)));
    std::vector<rhino_linetype_shape> rows;
    std::vector<std::unique_ptr<ON_Geometry>> copies;
    rows.reserve(count);
    copies.reserve(count);
    return values::each(found, [&](const auto& slot) {
        return values::present(slot, values::Rhino_error::failed).and_then([&](const ON_LinetypeShape& shape) {
            return values::present(shape.Geometry(), values::Rhino_error::failed)
                .and_then([](const ON_Geometry& geometry) static { return values::adopt(std::unique_ptr<ON_Geometry>{geometry.Duplicate()}, values::Rhino_error::out_of_memory); })
                .transform([&](std::unique_ptr<ON_Geometry> copy) {
                    rows.push_back({.geometry = std::same_as<Receiver, rhino_rows> ? copy.get() : nullptr, .local_offset = shape.LocalOffset()});
                    copies.push_back(std::move(copy));
                });
        });
    }).and_then([&] { return values::deliver_owned(receiver, rows, std::span{copies}); });
}

auto linetype_shapes(std::optional<const ON_Object&> linetype, const values::One_of<rhino_rows, rhino_owned_rows> auto& shapes) noexcept -> rhino_status {
    return values::boundary(
        [](const ON_Object& object, const auto& receiver) { return values::as<ON_Linetype>(object).and_then([&receiver](const ON_Linetype& target) { return read_linetype_shapes(target, receiver); }); },
        linetype,
        values::receiver_of(shapes));
}

// --- [TEXT_RUNS]

auto text_run_record(const ON_TextRun& run, values::Text_rows& texts) -> std::expected<rhino_text_run, values::Rhino_error> {
    const auto color = run.Color();
    const bool has_color = color != ON_Color::UnsetColor;
    const auto face = values::borrowed(run.Font());
    const auto stack = values::borrowed(run.m_stacked_text);
    const auto from_face = [&face]<typename Read>(Read read) { return face.transform(read).value_or(std::invoke_result_t<Read&, const ON_Font&>{}); };
    const auto from_stack = [&](auto part) {
        const auto run_part = stack.and_then([part](const ON_StackedText& held) { return values::borrowed(std::invoke(part, held)); });
        return texts.try_view(values::borrowed(run_part ? run_part->TextString() : nullptr));
    };
    return values::build_from(
        [&](rhino_text text, rhino_text display, rhino_text family, rhino_text postscript, rhino_text top, rhino_text bottom) {
            return rhino_text_run{
                .text = text,
                .display = display,
                .font_family = family,
                .postscript_name = postscript,
                .stacked_top = top,
                .stacked_bottom = bottom,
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
        },
        texts.try_view(values::borrowed(run.TextString())),
        texts.try_view(values::borrowed(run.DisplayString())),
        texts.try_view(face, [](const ON_Font& held) static { return held.FamilyName(); }),
        texts.try_view(face, [](const ON_Font& held) static { return held.PostScriptName(); }),
        from_stack(&ON_StackedText::m_top_run),
        from_stack(&ON_StackedText::m_bottom_run));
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

auto shape_line(const ON_Font& font, std::wstring_view text, double em_size, bool kerning, double tracking, bool tabular) -> std::expected<std::shared_ptr<const __CTLine>, values::Rhino_error> {
    return values::all(values::positive(em_size), values::valid(tracking)).and_then([&] {
        return values::build_from(
            [&](const auto& string, const auto& face) {
                const auto attributed = attributed_text(string.get(), face.get(), kerning, tracking);
                auto line = owned_cf(CTLineCreateWithAttributedString(attributed.get()));
                return values::require(static_cast<bool>(line), values::Rhino_error::declined).transform([&] { return std::shared_ptr<const __CTLine>{std::move(line)}; });
            },
            text_string(std::as_bytes(std::span{text}), NSUTF32LittleEndianStringEncoding),
            core_font(font, em_size, tabular));
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_text_mesh_create(const rhino_typeface* font, rhino_text text, double height, double tolerance, void* mesh, rhino_glyph_mesh_metrics* metrics) noexcept {
    return values::boundary(
        values::borrowed(metrics),
        [=](const rhino_typeface& stated, ON_Mesh& out) {
            const rhino_text_mesh_parameters parameters{
                .height = height,
                .tolerance = tolerance,
                .line_space_scale = stated.line_space_scale == 0.0 ? 1.0 : stated.line_space_scale,
                .layout = rhino_text_layout_code_points,
                .managed_font_serial = stated.managed_font_serial,
                .kerning = stated.kerning,
                .reserved = {}
            };
            return text_mesh(text, parameters, out, [&stated] { return resolve_font(stated); });
        },
        values::borrowed(font),
        values::borrowed(static_cast<ON_Mesh*>(mesh)));
}

extern "C" rhino_status rhino_font_mesh_create(const void* font, rhino_text text, const rhino_text_mesh_parameters* parameters, void* mesh, rhino_glyph_mesh_metrics* metrics) noexcept {
    return values::boundary(
        values::borrowed(metrics),
        [text](const ON_Font& face, const rhino_text_mesh_parameters& stated, ON_Mesh& out) {
            return text_mesh(text, stated, out, [&] {
                const auto* const selected = stated.managed_font_serial == 0U ? nullptr : ON_Font::GetManagedFontFromSerialNumber(stated.managed_font_serial);
                return values::present(selected == nullptr ? &face : selected, values::Rhino_error::missing);
            });
        },
        values::borrowed(static_cast<const ON_Font*>(font)),
        values::borrowed(parameters),
        values::borrowed(static_cast<ON_Mesh*>(mesh)));
}

extern "C" rhino_status rhino_missing_fonts_read(uint32_t document, uint32_t* missing, rhino_rows names) noexcept {
    return values::boundary(
        values::borrowed(missing),
        [document](const rhino_rows& receiver) {
            return document_at(document).and_then([&receiver](CRhinoDoc& found) {
                const auto census = missing_census(found);
                values::Text_rows texts;
                return values::traverse(census.names, [&texts](const std::wstring& name) { return texts.try_view(name); }).transform([&](const auto& encoded) {
                    values::deliver(receiver, encoded);
                    return census.count;
                });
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
            return values::present(static_cast<const ON_Font*>(font), values::Rhino_error::invalid).and_then([&receiver](const ON_Font& face) {
                values::Text_rows texts;
                return font_metrics_of(face, texts).transform([&receiver](const auto& row) { values::deliver(receiver, std::views::single(row)); });
            });
        },
        values::receiver_of(metrics));
}

extern "C" rhino_status rhino_linetype_taper_set(void* linetype, const rhino_point2d* _Nullable points, size_t count) noexcept {
    return values::boundary([linetype, points, count] { return values::build_from(set_linetype_taper, as_mutable<ON_Linetype>(linetype), values::elements_of(points, count)); });
}

extern "C" rhino_status rhino_linetype_shapes_read(const void* linetype, rhino_rows shapes) noexcept { return linetype_shapes(values::borrowed(static_cast<const ON_Object*>(linetype)), shapes); }

extern "C" rhino_status rhino_linetype_shapes_read_owned(const void* linetype, rhino_owned_rows shapes) noexcept { return linetype_shapes(values::borrowed(static_cast<const ON_Object*>(linetype)), shapes); }

extern "C" rhino_status rhino_annotation_runs_read(const void* annotation, rhino_rows runs) noexcept {
    return values::boundary(
        [annotation](const rhino_rows& receiver) {
            return values::as<ON_Annotation>(annotation).and_then([&receiver](const ON_Annotation& held) {
                values::Text_rows texts;
                return values::traverse(text_runs_of(held), [&texts](const ON_TextRun& run) { return text_run_record(run, texts); }).transform([&receiver](const auto& rows) {
                    values::deliver(receiver, rows);
                });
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
