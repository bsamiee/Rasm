#include "lettering.hxx"

#include <Accelerate/Accelerate.h>
#import <Metal/Metal.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/imaging/pixel_format.h"
#include "rhino/document/annotation.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/viewport/passes.hxx"
#include "rhino/widgets/drawing/passes.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/drawing/uniforms.hxx"
#include "rhino/widgets/drawing/views.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/evaluations.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/primitives/shapes.hxx"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::require;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Glyph_atlas {
    static constexpr auto scale = 2UZ;

    struct Cell {
        ON_4iRect box;
        int column;
    };

    ON_Color ink;
    ON_Color accent;
    bool curved;
    std::vector<Cell> cells{};
    id<MTLTexture> texture{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

namespace {

auto text_xform_of(ON_2dPoint at, double angle) -> ON_Xform {
    return ON_Xform::RotationTransformationFromAngleRadians(-angle, ON_3dVector::ZAxis, ON_3dPoint{at}) * ON_Xform::TranslationTransformation(ON_2dVector{at})
           * ON_Xform::DiagonalTransformation(1.0, -1.0, 1.0);
}

}

auto shifted(ON_2dPoint at, double angle, ON_2dVector shift) -> ON_2dPoint { return text_xform_of(at, angle) * ON_2dPoint{shift}; }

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

auto raster_box(const CRhinoDisplayPipeline& pipeline, const ON_2dPoint& origin, const ON_BoundingBox& box) -> std::optional<ON_4iRect> {
    ON_4iRect port{};
    const bool positioned = pipeline.VP().GetScreenPort(&port.left, &port.right, &port.bottom, &port.top);
    const auto clipped = [&] {
        const auto [left, right] = std::ranges::minmax({port.left - origin.x, port.right - origin.x});
        const auto [top, bottom] = std::ranges::minmax({port.top - origin.y, port.bottom - origin.y});
        const double x = std::max(left, std::floor(box.m_min.x + ON_ZERO_TOLERANCE) - 1.0);
        const double y = std::max(top, std::floor(box.m_min.y + ON_ZERO_TOLERANCE) - 1.0);
        const double end_x = std::min(right, std::ceil(box.m_max.x - ON_ZERO_TOLERANCE) + 1.0);
        const double end_y = std::min(bottom, std::ceil(box.m_max.y - ON_ZERO_TOLERANCE) + 1.0);
        return end_x > x && end_y > y ? pixels_of(std::array{x, y, end_x, end_y}) : std::nullopt;
    };
    return positioned && box.IsValid() ? clipped() : std::nullopt;
}

auto rasterized(std::span<const Line> lines, std::size_t scale, const Raster_key& key) -> std::shared_ptr<const std::vector<std::uint8_t>> {
    constexpr std::size_t channels = sizeof(Pixel_8888);
    const auto width = scale * static_cast<std::size_t>(key.region.Width());
    const auto height = scale * static_cast<std::size_t>(key.region.Height());
    const std::unique_ptr<CGColorSpace, std::constant_wrapper<CGColorSpaceRelease>> space{CGColorSpaceCreateWithName(kCGColorSpaceSRGB)};
    const auto format = CGBitmapInfo{kCGBitmapByteOrder32Big} | CGBitmapInfo{kCGImageAlphaPremultipliedLast};
    std::vector<std::uint8_t> pixels(width * height * channels);
    const std::unique_ptr<CGContext, std::constant_wrapper<CGContextRelease>> context{
        space ? CGBitmapContextCreate(pixels.data(), width, height, std::numeric_limits<std::uint8_t>::digits, width * channels, space.get(), format) : nullptr
    };
    const auto paint = [&](const Placed_glyph& glyph, const Line& line, const std::invocable auto& text) {
        const ON_Color& color = line.accent ? key.accent : key.ink;
        CGContextSaveGState(context.get());
        CGContextSetRGBFillColor(context.get(), color.FractionRed(), color.FractionGreen(), color.FractionBlue(), 1.0);
        CGContextSetAlpha(context.get(), 1.0 - color.FractionAlpha());
        CGContextTranslateCTM(context.get(), glyph.at.x - key.region.left, key.region.bottom - glyph.at.y);
        CGContextRotateCTM(context.get(), glyph.angle);
        CGContextSetTextMatrix(context.get(), CGAffineTransformIdentity);
        std::invoke(text);
        CGContextRestoreGState(context.get());
    };
    const auto straight = [&] {
        std::ranges::for_each(lines | std::views::filter([](const Line& line) static { return line.shape != nullptr; }), [&](const Line& line) {
            paint({.at = shifted(ON_2dPoint::Origin, key.angle, line.origin), .angle = key.angle}, line, [&] {
                CGContextSetTextPosition(context.get(), 0.0, 0.0);
                CTLineDraw(line.shape.get(), context.get());
            });
        });
    };
    const auto along_track = [&] {
        auto placed = key.glyphs.begin();
        std::ranges::for_each(lines, [&](const Line& line) {
            std::ranges::for_each(line.glyphs, [&](const Glyph& glyph) {
                paint(*placed++, line, [&] {
                    CGContextSetTextPosition(context.get(), -glyph.position.x, -glyph.position.y);
                    CTRunDraw(glyph.run, context.get(), glyph.range);
                });
            });
            placed += line.glyphs.empty() ? 1 : 0;
        });
    };
    const auto render = [&] {
        const vImage_Buffer image{.data = pixels.data(), .height = height, .width = width, .rowBytes = width * channels};
        CGContextSetShouldSmoothFonts(context.get(), false);
        CGContextScaleCTM(context.get(), static_cast<double>(scale), static_cast<double>(scale));
        key.glyphs.empty() ? straight() : along_track();
        CGContextFlush(context.get());
        return scale == Glyph_atlas::scale || vImageUnpremultiplyData_RGBA8888(&image, &image, kvImageNoFlags) == kvImageNoError;
    };
    return context && render() ? std::make_shared<const std::vector<std::uint8_t>>(std::move(pixels)) : nullptr;
}

auto atlas_of(const Run& run, id<MTLDevice> device, bool curved, const ON_Color& ink, const ON_Color& accent) -> std::shared_ptr<const Glyph_atlas> {
    constexpr auto scale = Glyph_atlas::scale;
    const auto limit = static_cast<int>(imaging_pixel_texture_maximum_width(device, MTLTextureType2D) / scale);
    auto atlas = std::make_shared<Glyph_atlas>(ink, accent, curved);
    Raster_key key{.ink = ink, .accent = accent, .angle = 0.0, .region = ON_4iRect::Zero, .glyphs = {}};
    const auto place = [&](const ON_BoundingBox& box) {
        const auto edges = std::array{std::floor(box.m_min.x) - 1.0, std::floor(-box.m_max.y) - 1.0, std::ceil(box.m_max.x) + 1.0, std::ceil(-box.m_min.y) + 1.0};
        const auto bounds = box.IsValid() ? pixels_of(edges) : std::optional{ON_4iRect::Zero};
        return require(bounds && bounds->Width() <= limit - key.region.right && bounds->Height() <= limit, values::Rhino_error::out_of_range).transform([&] {
            const auto& rect = *bounds;
            const int column = key.region.right;
            atlas->cells.push_back({.box = rect, .column = column});
            key.region.right += rect.Width();
            key.region.bottom = std::max(key.region.bottom, rect.Height());
            key.glyphs.push_back({.at = ON_2dPoint{static_cast<double>(column) - rect.left, -static_cast<double>(rect.top)}, .angle = 0.0});
        });
    };
    const auto line = [&](const Line& row) { return row.glyphs.empty() ? place(ON_BoundingBox::EmptyBoundingBox) : each(row.glyphs, [&](const Glyph& glyph) { return place(glyph.ink); }); };
    const auto straight = [&] {
        const bool fits = place(ON_BoundingBox{ON_3dPoint{run.min}, ON_3dPoint{run.max}}).has_value();
        key.glyphs.clear();
        key.region = fits ? atlas->cells.front().box : ON_4iRect::Zero;
        return fits;
    };
    const bool fits = curved ? each(run.lines, line).has_value() : straight();
    const auto upload = [&] {
        const auto width = scale * static_cast<std::size_t>(key.region.Width());
        const auto height = scale * static_cast<std::size_t>(key.region.Height());
        MTLTextureDescriptor* const layout = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:width height:height mipmapped:NO];
        layout.storageMode = MTLStorageModeShared;
        layout.usage = MTLTextureUsageShaderRead;
        atlas->texture = [device newTextureWithDescriptor:layout];
        const auto pixels = atlas->texture != nil ? rasterized(run.lines, scale, key) : nullptr;
        std::ranges::for_each(borrowed(pixels.get()),
            [&](const auto& bytes) { [atlas->texture replaceRegion:MTLRegionMake2D(0U, 0U, width, height) mipmapLevel:0U withBytes:bytes.data() bytesPerRow:width * sizeof(Pixel_8888)]; });
        return pixels != nullptr;
    };
    return fits && key.region.Width() > 0 && key.region.Height() > 0 && upload() ? atlas : nullptr;
}

auto draw_letters(const Draw_pass& target, Run& run, const Anchor& anchor, const ON_Color& ink, const ON_Color& accent) -> bool {
    const auto draw = [&](Shaders& shaders, const viewport::Pass& pass) {
        const id<MTLDevice> device = pass.encoder.device;
        const bool curved = !anchor.glyphs.empty();
        const bool held = run.atlas && run.atlas->texture.device == device && run.atlas->ink == ink && run.atlas->accent == accent && run.atlas->curved == curved;
        run.atlas = held ? run.atlas : atlas_of(run, device, curved, ink, accent);
        return require(run.atlas && run.atlas->cells.size() == (curved ? anchor.glyphs.size() : 1UZ), values::Rhino_error::unsupported)
            .and_then([&] { return shaders.pipelines().bind(pass, shaders.letters(), {.shown = target.shown}); })
            .and_then([&] {
                const auto quad = [&](std::size_t index) {
                    const auto& [box, column] = run.atlas->cells[index];
                    const Placed_glyph glyph = curved ? anchor.glyphs[index] : Placed_glyph{.at = anchor.at, .angle = anchor.angle};
                    const ON_Xform placed = text_xform_of(glyph.at, glyph.angle);
                    const auto vertex = [&](int x, int y) {
                        const auto at = clipped(target.view, placed * ON_2dPoint{static_cast<double>(x), -static_cast<double>(y)});
                        return rhino_widget_surface_corner{
                            .clip = {at.x, at.y, 0.0F, 1.0F},
                            .world = {},
                            .plane = {static_cast<float>(Glyph_atlas::scale) * static_cast<float>(column + (x - box.left)), static_cast<float>(Glyph_atlas::scale) * static_cast<float>(y - box.top)}
                        };
                    };
                    const auto a = vertex(box.left, box.top);
                    const auto b = vertex(box.right, box.top);
                    const auto c = vertex(box.left, box.bottom);
                    const auto d = vertex(box.right, box.bottom);
                    return std::array{a, b, c, c, b, d};
                };
                const auto corners = std::views::indices(run.atlas->cells.size()) | std::views::transform(quad) | std::views::join | std::ranges::to<std::vector>();
                [pass.encoder setFragmentTexture:run.atlas->texture atIndex:0U];
                return draw_surface(pass.encoder, MTLPrimitiveTypeTriangle, corners);
            });
    };
    return draw_shaded(target, draw).has_value();
}

}

auto measure(std::span<const Word> words, const Rows& rows, const rhino_style& row, double size, double dpi, bool on_track) -> Run {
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
                .glyphs = on_track && shape ? glyphs_of(shape.get()) : std::vector<Glyph>{},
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

auto write(const Draw_pass& target, Run& run, const Anchor& anchor, const Resolved_style& style) -> void {
    CRhinoDisplayPipeline& pipeline = target.pipeline;
    const ON_2dPoint origin{std::round(anchor.at.x), std::round(anchor.at.y)};
    const auto written = [&](const ON_Color& ink, CRhinoDisplayEngine& engine) {
        const ON_Color accent = painted(style.stroke, style.opacity).value_or(ink);
        const bool turned = !anchor.glyphs.empty() || !equal(anchor.angle, 0.0);
        const auto plain_underline = [&](const Line& line) {
            const double below = line.box.m_min.y + style.dpi;
            const auto at = [&](double across) { return ON_3dPoint{shifted(turned ? anchor.at : origin, anchor.angle, ON_2dVector{across, below})}; };
            return ON_Line{at(line.box.m_min.x), at(line.box.m_max.x)};
        };
        auto underlines = run.lines | std::views::filter(&Line::refused) | std::views::transform(plain_underline);
        const auto underline = [&](const ON_Line& line) {
            const ON_2fPoint from{line.from};
            const ON_2fPoint to{line.to};
            pipeline.Draw2dLine(from.x, from.y, to.x, to.y, accent, pixel_length(style, 2.0), RhinoDashStyle::Solid, false);
        };
        const ON_3dVector offset{ON_2dVector{anchor.at}};
        const auto visible = raster_box(pipeline, origin, ON_BoundingBox{anchor.box.m_min - offset, anchor.box.m_max - offset});
        const auto bitmap = visible && turned && draw_letters(target, run, anchor, ink, accent) ? std::nullopt : visible;
        std::ranges::for_each(bitmap, [&](const ON_4iRect& region) {
            const auto relative = [&anchor](const Placed_glyph& glyph) { return Placed_glyph{.at = ON_2dPoint{glyph.at - anchor.at}, .angle = glyph.angle}; };
            const Raster_key key{.ink = ink, .accent = accent, .angle = anchor.angle, .region = region, .glyphs = anchor.glyphs | std::views::transform(relative) | std::ranges::to<std::vector>()};
            Raster& raster = current(run.raster, key, std::bind_front(rasterized, std::span<const Line>{run.lines}, 1UZ));
            const auto inked = borrowed(raster.pixels ? &raster : nullptr);
            std::ranges::for_each(inked, [&](Raster& drawn) {
                engine.DrawBitmap(drawn.pixels->data(),
                    region.Width(),
                    region.Height(),
                    CRhinoDisplayEngine::PixelFormat::RGBA8,
                    region.left + static_cast<int>(origin.x),
                    region.top + static_cast<int>(origin.y),
                    region.Width(),
                    region.Height(),
                    0,
                    false,
                    &drawn.cache);
            });
        });
        anchor.glyphs.empty() ? static_cast<void>(std::ranges::for_each(underlines, underline)) : static_cast<void>(std::ranges::for_each(anchor.underlines, underline));
    };
    std::ranges::for_each(painted(style.ink, style.opacity), [&](const ON_Color& ink) { std::ranges::for_each(borrowed(pipeline.Engine()), std::bind_front(written, std::cref(ink))); });
}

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
