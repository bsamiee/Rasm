#include "lettering.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/document/annotation.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/text.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/primitives/primitives.hpp"
#include "rhino/widgets/styles/styles.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::traverse;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TEXT]

namespace {

auto ranges_of(const Rows& rows, std::span<const rhino_font> fonts) -> std::vector<rhino_range> {
    std::vector<rhino_range> ranges{rhino_range{}, rows.singular, rows.plural};
    const auto append = [&ranges](const auto& pool, auto... fields) { (ranges.append_range(pool | std::views::transform(fields)), ...); };
    append(rows.texts, std::identity{});
    append(rows.landmarks, &rhino_landmark::name);
    append(rows.components, &rhino_component::low_refusal, &rhino_component::high_refusal);
    append(rows.pieces, &rhino_piece::separator);
    append(rows.formats, &rhino_format::suffix, &rhino_format::unset);
    append(fonts, &rhino_font::family);
    append(rows.readout_runs, &rhino_readout_run::text);
    append(rows.parts, &rhino_part::tooltip);
    ranges.append_range(rows.primitives | std::views::transform(as<rhino_geometry_primitive>) | std::views::join | std::views::transform(&rhino_geometry_primitive::texture));
    return ranges;
}

auto strings_of(std::span<const std::uint16_t> characters, std::span<const rhino_range> ranges) -> std::expected<decltype(Rows::strings), values::Rhino_error> {
    decltype(Rows::strings) strings;
    strings.reserve(ranges.size());
    const auto hold = [&](rhino_range range) {
        const std::span<const std::uint16_t> units = characters.subspan(range.first, range.count);
        return values::wide_text({.units = units.data(), .count = units.size()}).transform([&strings, range](ON_wString text) { strings.emplace(range_key(range), std::move(text)); });
    };
    return values::require(std::ranges::all_of(ranges, std::bind_front(holds, characters.size())), values::Rhino_error::out_of_range)
        .and_then([&] { return each(ranges, [&](rhino_range range) { return strings.contains(range_key(range)) ? std::expected<void, values::Rhino_error>{} : hold(range); }); })
        .transform([&strings] { return std::move(strings); });
}

auto font_of(const Rows& rows, const rhino_font& font) -> std::expected<Font, values::Rhino_error> {
    return values::build_from(
        [&rows, &font](ON_Font::Weight weight, ON_Font::Style style, ON_Font::Stretch stretch) {
            const wchar_t* name = text_of(rows, font.family).Array();
            const ON_FontList& installed = ON_Font::InstalledFontList();
            const ON_Font* const managed = borrowed(installed.FamilyMemberWithWeightStretchStyle(name, weight, stretch, style))
                                               .or_else([&] { return borrowed(installed.FromPostScriptName(name)); })
                                               .or_else([&] { return borrowed(ON_Font::Default.InstalledFamilyMemberWithWeightStretchStyle(weight, stretch, style)); })
                                               .value_or(ON_Font::Default)
                                               .ManagedFont();
            return values::present(managed, values::Rhino_error::invalid);
        },
        from_unsigned<&ON_Font::FontWeightFromUnsigned>(font.weight),
        from_unsigned<&ON_Font::FontStyleFromUnsigned>(font.style),
        from_unsigned<&ON_Font::FontStretchFromUnsigned>(font.stretch))
        .transform([](const ON_Font& face) static { return Font{.face = face}; });
}

}

auto text_of(const Rows& rows [[clang::lifetimebound]], rhino_range range) -> const ON_wString& { return rows.strings.find(range_key(range))->second; }

auto decode_text(Rows rows, const rhino_display_list& list) -> std::expected<Rows, Refusal> {
    return pool_of<rhino_display_pool_fonts, rhino_font>(list)
        .transform_error(refused_in(rhino_display_pool_fonts))
        .and_then([&rows, &list](std::span<const rhino_font> fonts) {
            return pool_of<rhino_display_pool_characters, std::uint16_t>(list)
                .and_then([&rows, fonts](std::span<const std::uint16_t> characters) { return strings_of(characters, ranges_of(rows, fonts)); })
                .transform_error(refused_in(rhino_display_pool_characters))
                .and_then([&rows, fonts](decltype(Rows::strings) strings) {
                    rows.strings = std::move(strings);
                    return traverse(indices_of(fonts), [&rows, fonts](std::uint32_t font) { return font_of(rows, fonts[font]).transform_error(refused_in(rhino_display_pool_fonts, font)); });
                });
        })
        .transform([&rows](std::vector<Font> resolved) {
            rows.fonts = std::move(resolved);
            return std::move(rows);
        });
}

// --- [GLYPHS]

namespace {

auto ends_line(wchar_t point) -> bool { return point == L'\0' || ON_FontGlyph::IsEndOfLineCodePoint(static_cast<ON__UINT32>(point)); }

auto glyph_box(CGRect rectangle, ON_2dVector offset) -> ON_BoundingBox {
    const ON_2dPoint low{CGRectGetMinX(rectangle), CGRectGetMinY(rectangle)};
    const ON_2dPoint high{CGRectGetMaxX(rectangle), CGRectGetMaxY(rectangle)};
    return !CGRectIsEmpty(rectangle) && low.IsValid() && high.IsValid() ? ON_BoundingBox{ON_3dPoint{low + offset}, ON_3dPoint{high + offset}} : ON_BoundingBox::EmptyBoundingBox;
}

auto glyphs_of(CTLineRef shape) -> std::vector<Glyph> {
    const CFArrayRef runs = CTLineGetGlyphRuns(shape);
    std::vector<Glyph> glyphs;
    std::ranges::for_each(std::views::iota(CFIndex{0}, CFArrayGetCount(runs)), [&](CFIndex index) {
        const auto run = static_cast<CTRunRef>(CFArrayGetValueAtIndex(runs, index));
        const CFIndex count = CTRunGetGlyphCount(run);
        std::vector<CFIndex> sources(static_cast<std::size_t>(count));
        CTRunGetStringIndices(run, CFRangeMake(0, count), sources.data());
        const auto cluster = [&](const auto& indices) {
            const auto start = static_cast<CFIndex>(indices.begin() - sources.begin());
            const auto range = CFRangeMake(start, std::ranges::distance(indices));
            CGPoint point{};
            CTRunGetPositions(run, CFRangeMake(start, 1), &point);
            const ON_2dPoint position{point.x, point.y};
            return Glyph{.run = run, .range = range, .position = position, .ink = glyph_box(CTRunGetImageBounds(run, nullptr, range), -ON_2dVector{position})};
        };
        glyphs.append_range(sources | std::views::chunk_by(std::equal_to<>{}) | std::views::transform(cluster));
    });
    return glyphs;
}

auto bitmap_box(const CRhinoDisplayPipeline& pipeline, const ON_BoundingBox& box) -> std::optional<ON_4iRect> {
    ON_4iRect port{};
    const bool positioned = pipeline.VP().GetScreenPort(&port.left, &port.right, &port.bottom, &port.top);
    const auto clipped = [&] {
        const auto [left, right] = std::ranges::minmax({port.left, port.right});
        const auto [top, bottom] = std::ranges::minmax({port.top, port.bottom});
        const double x = std::max(static_cast<double>(left), std::floor(box.m_min.x) - 1.0);
        const double y = std::max(static_cast<double>(top), std::floor(box.m_min.y) - 1.0);
        const double end_x = std::min(static_cast<double>(right), std::ceil(box.m_max.x) + 1.0);
        const double end_y = std::min(static_cast<double>(bottom), std::ceil(box.m_max.y) + 1.0);
        return end_x > x && end_y > y ? pixels_of(std::array{x, y, end_x, end_y}) : std::nullopt;
    };
    return positioned && box.IsValid() ? clipped() : std::nullopt;
}

auto rasterized(const ON_4iRect& region, std::invocable<CGContextRef> auto draw) -> std::optional<std::vector<std::uint8_t>> {
    constexpr std::size_t channels = sizeof(std::uint32_t);
    constexpr std::size_t bits = std::numeric_limits<std::uint8_t>::digits;
    const auto width = static_cast<std::size_t>(region.Width());
    const auto height = static_cast<std::size_t>(region.Height());
    const std::unique_ptr<CGColorSpace, std::constant_wrapper<CGColorSpaceRelease>> space{CGColorSpaceCreateWithName(kCGColorSpaceSRGB)};
    const auto format = CGBitmapInfo{kCGBitmapByteOrder32Big} | CGBitmapInfo{kCGImageAlphaPremultipliedLast};
    std::vector<std::uint8_t> storage(width * height * channels);
    const std::span pixels{storage};
    const std::unique_ptr<CGContext, std::constant_wrapper<CGContextRelease>> context{
        space ? CGBitmapContextCreate(pixels.data(), width, height, bits, width * channels, space.get(), format) : nullptr
    };
    const auto render = [&](CGContextRef page) {
        CGContextSetShouldSmoothFonts(page, false);
        std::invoke(draw, page);
        CGContextFlush(page);
        std::ranges::for_each(std::views::indices(width * height), [&](std::size_t index) {
            const auto pixel = pixels.subspan(index * channels).first<channels>();
            const unsigned int alpha = pixel.back();
            const auto straight = [alpha](unsigned int channel) { return static_cast<std::uint8_t>(std::min(255U, (channel * 255U + alpha / 2U) / alpha)); };
            std::ranges::transform(pixel | std::views::take(alpha > 0U && alpha < 255U ? channels - 1U : 0U), pixel.begin(), straight);
        });
        return std::move(storage);
    };
    return context ? std::optional{render(context.get())} : std::nullopt;
}

}

auto measure(std::span<const Word> words, const Rows& rows, const rhino_style& row, double size, double dpi, bool railed) -> Run {
    const bool uppercase = magic_enum::enum_flags_test(row.flags, rhino_style_flags_uppercase);
    const auto joined = [](wchar_t left, wchar_t right) static { return !ends_line(left) || ON_FontGlyph::IsCarriageReturnAndLineFeed(static_cast<ON__UINT32>(left), static_cast<ON__UINT32>(right)); };

    struct Setting {
        Run run{.lines = {}, .min = ON_2dPoint::Origin, .max = ON_2dPoint::Origin};
        double along{};
        double baseline{};
        double spacing{};
    };

    const auto set = [&](Setting begun, const Word& word) {
        const double em = (word.size > 0.0 ? word.size : size) * dpi;
        const ON_Font& font = rows.fonts[word.font].face;
        const ON_FontMetrics& native = font.FontMetrics();
        const double scale = em / static_cast<double>(ON_Font::Constants::AnnotationFontCellHeight);
        const ON_wString cased = uppercase ? word.text.MapString(ON_Locale::CurrentCulture, ON_StringMapType::UpperCase) : word.text;
        const std::wstring_view terminated{cased.Array(), cased.IsEmpty() || !ON_IsValidPositiveNumber(em) ? 0U : cased.UnsignedLength() + 1U};
        const auto add = [&](Setting held, const auto& chunk) {
            const auto end = std::ranges::find_if(chunk, ends_line);
            const std::wstring_view text{chunk.begin(), end};
            const auto shape = text.empty() ? nullptr : document::shape_line(font, text, em, true, row.tracking * dpi, word.tabular).value_or(nullptr);
            CGFloat ascent = scale * native.Ascent();
            CGFloat descent = -scale * native.Descent();
            CGFloat leading = scale * native.LineSpace() - ascent - descent;
            const double advance = shape ? CTLineGetTypographicBounds(shape.get(), &ascent, &descent, &leading) : 0.0;
            const ON_2dVector origin{held.along, -held.baseline};
            const ON_BoundingBox ink = shape ? glyph_box(CGRectUnion(CTLineGetImageBounds(shape.get(), nullptr), CTLineGetBoundsWithOptions(shape.get(), kCTLineBoundsUseGlyphPathBounds)), origin)
                                             : ON_BoundingBox::EmptyBoundingBox;
            const ON_BoundingBox extent{ON_3dPoint{ON_2dPoint{std::min(0.0, advance), -descent} + origin}, ON_3dPoint{ON_2dPoint{std::max(0.0, advance), ascent} + origin}};
            auto box = united(extent, ink);
            box.m_min.y -= word.refused ? 2.0 * dpi : 0.0;
            held.run.min = ON_2dPoint{std::min(held.run.min.x, box.m_min.x), std::min(held.run.min.y, box.m_min.y)};
            held.run.max = ON_2dPoint{std::max(held.run.max.x, box.m_max.x), std::max(held.run.max.y, box.m_max.y)};
            held.run.lines.push_back(Line{
                .shape = shape,
                .glyphs = railed && shape ? glyphs_of(shape.get()) : std::vector<Glyph>{},
                .origin = origin,
                .box = box,
                .field = word.field,
                .format = word.format,
                .accelerator = word.accelerator,
                .refused = word.refused,
                .accent = word.accent
            });
            const bool broken = end != std::ranges::end(chunk) && *end != L'\0';
            const double spacing = std::max(held.spacing, ascent + descent + leading);
            held.along = broken ? 0.0 : held.along + advance;
            held.baseline += broken ? spacing : 0.0;
            held.spacing = broken ? 0.0 : spacing;
            return held;
        };
        return std::ranges::fold_left(terminated | std::views::chunk_by(joined), std::move(begun), add);
    };
    return std::ranges::fold_left(words, Setting{}, set).run;
}

auto write(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Resolved_style& style) -> void {
    const auto written = [&](const ON_Color& ink, CRhinoDisplayEngine& engine) {
        const ON_Color accent = painted(style.stroke, style.opacity).value_or(ink);
        const auto at = [&](ON_2dPoint point) { return shifted(anchor.at, anchor.angle, ON_2dVector{point}); };
        const auto draw = [&](const ON_4iRect& region, CGContextRef context) {
            const auto paint = [&](const Placed_glyph& glyph, const Line& line, const std::invocable auto& text) {
                const ON_Color& color = line.accent ? accent : ink;
                CGContextSaveGState(context);
                CGContextSetRGBFillColor(context, color.FractionRed(), color.FractionGreen(), color.FractionBlue(), 1.0);
                CGContextSetAlpha(context, 1.0 - color.FractionAlpha());
                CGContextTranslateCTM(context, glyph.at.x - region.left, region.bottom - glyph.at.y);
                CGContextRotateCTM(context, glyph.angle);
                CGContextSetTextMatrix(context, CGAffineTransformIdentity);
                std::invoke(text);
                CGContextRestoreGState(context);
            };
            const auto straight = [&] {
                std::ranges::for_each(run.lines | std::views::filter([](const Line& line) static { return line.shape != nullptr; }), [&](const Line& line) {
                    paint({.at = at(ON_2dPoint{line.origin}), .angle = anchor.angle}, line, [&] {
                        CGContextSetTextPosition(context, 0.0, 0.0);
                        CTLineDraw(line.shape.get(), context);
                    });
                });
            };
            const auto along_rail = [&] {
                auto placed = anchor.glyphs.begin();
                std::ranges::for_each(run.lines, [&](const Line& line) {
                    std::ranges::for_each(line.glyphs, [&](const Glyph& glyph) {
                        paint(*placed++, line, [&] {
                            CGContextSetTextPosition(context, -glyph.position.x, -glyph.position.y);
                            CTRunDraw(glyph.run, context, glyph.range);
                        });
                    });
                    placed += line.glyphs.empty() ? 1 : 0;
                });
            };
            anchor.glyphs.empty() ? straight() : along_rail();
        };
        const auto plain_underline = [&](const Line& line) {
            const double below = line.box.m_min.y + style.dpi;
            return ON_Line{at(ON_2dPoint{line.box.m_min.x, below}), at(ON_2dPoint{line.box.m_max.x, below})};
        };
        auto underlines = run.lines | std::views::filter(&Line::refused) | std::views::transform(plain_underline);
        const auto underline = [&](const ON_Line& line) {
            const ON_2fPoint from{line.from};
            const ON_2fPoint to{line.to};
            pipeline.Draw2dLine(from.x, from.y, to.x, to.y, accent, pixel_length(style, 2.0), RhinoDashStyle::Solid, false);
        };
        std::ranges::for_each(bitmap_box(pipeline, anchor.box), [&](const ON_4iRect& region) {
            std::ranges::for_each(rasterized(region, std::bind_front(draw, std::cref(region))), [&](const std::vector<std::uint8_t>& pixels) {
                engine.DrawBitmap(pixels.data(), region.Width(), region.Height(), CRhinoDisplayEngine::PixelFormat::RGBA8, region.left, region.top, region.Width(), region.Height());
            });
        });
        anchor.glyphs.empty() ? static_cast<void>(std::ranges::for_each(underlines, underline)) : static_cast<void>(std::ranges::for_each(anchor.underlines, underline));
    };
    std::ranges::for_each(painted(style.ink, style.opacity), [&](const ON_Color& ink) { std::ranges::for_each(borrowed(pipeline.Engine()), std::bind_front(written, std::cref(ink))); });
}

// --- [COORDINATES]

namespace {

auto text_xform_of(ON_2dPoint at, double angle) -> ON_Xform {
    return ON_Xform::RotationTransformationFromAngleRadians(-angle, ON_3dVector::ZAxis, ON_3dPoint{at}) * ON_Xform::TranslationTransformation(ON_2dVector{at})
           * ON_Xform::DiagonalTransformation(1.0, -1.0, 1.0);
}

}

auto shifted(ON_2dPoint at, double angle, ON_2dVector shift) -> ON_2dPoint { return text_xform_of(at, angle) * ON_2dPoint{shift}; }

// --- [DRAWING]

auto plate_of(const Run& run, const rhino_style& row, double dpi) -> ON_BoundingBox {
    const ON_2dVector inset = dpi * std::bit_cast<ON_2dVector>(row.inset);
    return ON_BoundingBox{ON_3dPoint{run.min - inset}, ON_3dPoint{run.max + inset}};
}

auto anchor_of(const Run& run, ON_2dPoint at, double angle, const rhino_style& row, double dpi) -> Anchor {
    const auto placed = [xform = text_xform_of(at, angle)](ON_BoundingBox box) {
        box.Transform(xform);
        return box;
    };
    const auto field = [&](const Line& line) { return Field{.component = line.field.first, .format = line.format, .box = placed(line.box), .accelerator = line.accelerator}; };
    auto fields = run.lines | std::views::filter([](const Line& line) static { return line.field.count != 0U; }) | std::views::transform(field);
    return {.at = at, .angle = angle, .box = placed(plate_of(run, row, dpi)), .fields = std::ranges::to<std::vector>(fields)};
}

}
