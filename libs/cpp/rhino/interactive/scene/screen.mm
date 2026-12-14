#include "rhino/interactive/scene/screen.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/viewport/display.h"

namespace rasm::rhino::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Layer {
    ON_Color border;
    float breadth;
    ON_Color face;
    bool shown;
};

struct Plate {
    double spread;
    ON_Color face;
    bool shown;
};

struct Band {
    int source;
    int source_size;
    int destination;
    int destination_size;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ends_line(wchar_t point) -> bool { return point == L'\0' || ON_FontGlyph::IsEndOfLineCodePoint(static_cast<ON__UINT32>(point)); }

auto is_numeral(const ON_FontGlyph& glyph) -> bool { return glyph.CodePoint() >= ON__UINT32{'0'} && glyph.CodePoint() <= ON__UINT32{'9'}; }

auto text_xform_of(ON_2dPoint at, double angle) -> ON_Xform {
    return ON_Xform::RotationTransformationFromAngleRadians(-angle, ON_3dVector::ZAxis, ON_3dPoint{at}) * ON_Xform::TranslationTransformation(ON_2dVector{at})
           * ON_Xform::DiagonalTransformation(1.0, -1.0, 1.0);
}

auto draw_rounded_rectangle(CRhinoDisplayPipeline& pipeline, ON_4fRect rectangle, double spread, const Look& look, const ON_Color& fill_color) -> void {
    const auto outset = static_cast<float>(spread * look.dpi);
    const auto width = static_cast<float>(look.width * look.dpi);
    const auto halo_width = static_cast<float>(look.halo_width * look.dpi);
    rectangle.InflateRect(outset, outset);
    const float radius = std::max(0.0F, std::min({static_cast<float>(look.corner * look.dpi) + outset, rectangle.Width() * 0.5F, rectangle.Height() * 0.5F}));
    const ON_Color halo = with_opacity(look.halo, look.opacity);
    const ON_Color stroke = with_opacity(look.stroke, look.opacity);
    const bool stroked = visible(stroke) && width > 0.0F;
    const bool filled = visible(fill_color);
    const std::array layers{
        Layer{.border = halo, .breadth = width + (2.0F * halo_width), .face = ON_Color::UnsetColor, .shown = visible(halo) && halo_width > 0.0F},
        Layer{.border = stroke, .breadth = stroked ? width : 0.0F, .face = filled ? fill_color : ON_Color::UnsetColor, .shown = stroked || filled},
    };
    std::ranges::for_each(layers | std::views::filter(&Layer::shown),
        [&](const Layer& layer) { pipeline.DrawRoundedRectangle(rectangle.CenterPoint(), rectangle.Width(), rectangle.Height(), radius, layer.border, layer.breadth, layer.face); });
}

auto draw_plates(CRhinoDisplayPipeline& pipeline, const ON_4fRect& box, const Look& look, std::span<const Plate> plates) -> void {
    std::ranges::for_each(plates | std::views::filter(&Plate::shown), [&](const Plate& plate) { draw_rounded_rectangle(pipeline, box, plate.spread, look, plate.face); });
}

}

auto measure(ON_wString text, const Rows& rows, const rasm_rhino_style& row, double size, double dpi) -> Run {
    const auto& [face, tabular] = rows.fonts[row.font];
    const ON_Font& font = face;
    const double height = size * dpi;
    const double tracking = row.tracking * dpi;
    const double scale = height / static_cast<double>(ON_Font::Constants::AnnotationFontCellHeight);
    const double leading = scale * font.FontMetrics().LineSpace();
    const double ascent = scale * font.FontMetrics().Ascent();
    const double descent = scale * font.FontMetrics().Descent();
    const ON_wString cased = magic_enum::enum_flags_test(row.flags, rasm_rhino_style_flags_uppercase) ? text.MapString(ON_Locale::CurrentCulture, ON_StringMapType::UpperCase) : std::move(text);
    const std::wstring_view terminated{cased.Array(), cased.IsEmpty() ? 0U : cased.UnsignedLength() + 1U};
    const auto joined = [](wchar_t left, wchar_t right) static { return !ends_line(left) || ON_FontGlyph::IsCarriageReturnAndLineFeed(static_cast<ON__UINT32>(left), static_cast<ON__UINT32>(right)); };
    const auto add = [&](Run run, const auto& chunk) {
        const std::wstring_view written{chunk.begin(), std::ranges::find_if(chunk, ends_line)};
        ON_wString held = written.size() == cased.UnsignedLength() ? cased : ON_wString{written.data(), static_cast<int>(written.size())};
        ON_TextBox box;
        ON_SimpleArray<const ON_FontGlyph*> found;
        const int lines = ON_FontGlyph::GetGlyphList(held.Array(), &font, ON_UnicodeCodePoint::ON_InvalidCodePoint, found, true, 1.0, box);
        const bool laid = lines > 0 && box.IsSet();
        const bool paired = lines == 1 && laid && found.UnsignedCount() == held.UnsignedLength();
        const bool spread = std::fabs(tracking) > 0.0 || (tabular && std::ranges::any_of(found, is_numeral, [](const ON_FontGlyph* glyph) static -> const ON_FontGlyph& { return *glyph; }));
        const std::span<const ON_FontGlyph* const> cells = std::span{found}.first(paired && spread ? found.UnsignedCount() : 0U);
        std::vector<ON_2dPoint> positions(cells.size());
        std::transform_inclusive_scan(
            cells.begin(),
            cells.end(),
            positions.begin(),
            [](ON_2dPoint before, ON_2dPoint next) static { return ON_2dPoint{before.y + next.x, before.y + next.y}; },
            [&](const ON_FontGlyph* glyph) {
                const int advance = glyph->GlyphBox().m_advance.i;
                const int width = is_numeral(*glyph) ? tabular.value_or(advance) : advance;
                return ON_2dPoint{0.5 * scale * (width - advance), scale * width + tracking};
            },
            ON_2dPoint::Origin);
        const double baseline = static_cast<double>(run.lines.size()) * leading;
        const double end = positions.empty() ? 0.0 : positions.back().y;
        std::ranges::fill(positions | std::views::transform(&ON_2dPoint::y), 0.0);
        run.min = ON_2dPoint{laid ? std::min(scale * box.m_bbmin.i, run.min.x) : run.min.x, std::min(descent - baseline, run.min.y)};
        run.max = ON_2dPoint{std::max(!cells.empty() ? end - tracking : laid ? scale * box.m_bbmax.i : 0.0, run.max.x), std::max(ascent - baseline, run.max.y)};
        run.lines.push_back(Line{.text = std::move(held), .positions = std::move(positions), .origin = ON_2dVector{0.0, -baseline}});
        return run;
    };
    return std::ranges::fold_left(terminated | std::views::chunk_by(joined), Run{.lines = {}, .font = font, .min = ON_2dPoint::Origin, .max = ON_2dPoint::Origin, .height = height}, add);
}

auto rectangle_of(const ON_BoundingBox& box) -> ON_4fRect { return {ON_2fPoint{box.m_min}, ON_2fPoint{box.m_max}}; }

auto pixels_of(std::array<double, 4> edges) -> std::optional<ON_4iRect> {
    constexpr auto minimum = static_cast<double>(std::numeric_limits<int>::min());
    constexpr auto maximum = static_cast<double>(std::numeric_limits<int>::max());
    const auto [left, top, right, bottom] = edges;
    return std::ranges::all_of(edges, [](double coordinate) static { return coordinate >= minimum && coordinate <= maximum; }) && std::abs(right - left) <= maximum && std::abs(bottom - top) <= maximum
               ? std::optional{ON_4iRect{static_cast<int>(left), static_cast<int>(top), static_cast<int>(right), static_cast<int>(bottom)}}
               : std::nullopt;
}

auto pixels_of(const ON_4fRect& rectangle) -> ON_4iRect {
    const auto rounded = [](float coordinate) static { return std::round(static_cast<double>(coordinate)); };
    return pixels_of(std::array{rounded(rectangle.left), rounded(rectangle.top), rounded(rectangle.right), rounded(rectangle.bottom)}).value_or(ON_4iRect::Zero);
}

auto outline(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void { draw_rounded_rectangle(pipeline, rectangle, look.inner, look, ON_Color::UnsetColor); }

auto shade(viewport::State& state, const CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void {
    const rasm_rhino_shadow& shadow = look.row.get().shadow;
    const auto pixels_in = [](std::reference_wrapper<viewport::Image> image) {
        return image.get().visit(Overloaded{
            [](viewport::Bitmap& pixels) static { return std::optional<viewport::Bitmap&>{pixels}; },
            [](const viewport::Svg&) static { return std::optional<viewport::Bitmap&>{}; },
        });
    };
    const auto bitmap = std::isgreater(look.opacity, 0.0) ? state.images.find(shadow.image).transform(pixels_in).value_or(std::nullopt) : std::nullopt;
    const auto cast_on = [&](CRhinoDisplayEngine& engine, viewport::Bitmap& pixels) {
        const double reach = shadow.blur * look.dpi;
        const double corner = std::round(reach + (look.corner * look.dpi));
        const auto spread = static_cast<float>(reach);
        ON_4fRect cast{rectangle};
        cast.OffsetRect(ON_2fVector{look.dpi * std::bit_cast<ON_2dVector>(shadow.offset)});
        cast.InflateRect(spread, spread);
        const ON_4iRect frame = pixels_of(cast);
        const auto bands = [corner](int size, int from, int to) -> std::array<Band, 3> {
            const int edge = (size - 1) / 2;
            const int outer = static_cast<int>(std::min(static_cast<double>(std::max(0, (to - from) / 2)), std::max(0.0, corner)));
            return {
                {
                    {.source = 0, .source_size = edge, .destination = from, .destination_size = outer},
                    {.source = edge, .source_size = size - (2 * edge), .destination = from + outer, .destination_size = to - from - (2 * outer)},
                    {.source = size - edge, .source_size = edge, .destination = to - outer, .destination_size = outer},
                },
            };
        };
        const auto filled = std::views::filter([](const auto& entry) static { return std::get<0>(entry).source_size > 0 && std::get<0>(entry).destination_size > 0; });
        const std::array<Band, 3> columns = bands(pixels.width, frame.left, frame.right);
        std::ranges::for_each(std::views::zip(bands(pixels.height, frame.top, frame.bottom), pixels.slices) | filled, [&](const auto& row) {
            auto [down, caches] = row;
            const int first = pixels.bottom_up ? pixels.height - down.source - down.source_size : down.source;
            const std::span<const std::byte> bytes = std::span{pixels.pixels}.subspan(static_cast<std::size_t>(first) * static_cast<std::size_t>(pixels.row_stride));
            std::ranges::for_each(std::views::zip(columns, caches) | filled, [&](const auto& cell) {
                auto [across, cache] = cell;
                engine.DrawBitmap(bytes.subspan(static_cast<std::size_t>(across.source) * viewport::bytes_per_pixel(pixels.format)).data(),
                    across.source_size,
                    down.source_size,
                    pixels.format,
                    across.destination,
                    down.destination,
                    across.destination_size,
                    down.destination_size,
                    pixels.row_stride,
                    pixels.bottom_up,
                    &cache);
            });
        });
    };
    std::ranges::for_each(borrowed(pipeline.Engine()), [&](CRhinoDisplayEngine& engine) { std::ranges::for_each(bitmap, std::bind_front(cast_on, std::ref(engine))); });
}

auto write(const CRhinoDisplayPipeline& pipeline, const Run& run, ON_2dPoint at, double angle, const Look& look) -> void {
    const auto written = [&, xform = text_xform_of(at, angle)](const ON_Color& ink, CRhinoDisplayEngine& engine) {
        const auto draw_text = [&](const wchar_t* characters, const ON_2dPoint& position, bool kerned) {
            engine.DrawString(
                characters, ink, xform * position, angle, ON::TextHorizontalAlignment::Left, ON::TextVerticalAlignment::BottomOfTop, static_cast<float>(run.height), &run.font.get(), kerned);
        };
        const auto spread = [&](const Line& line) {
            std::ranges::for_each(std::views::zip(std::wstring_view{line.text.Array(), line.text.UnsignedLength()}, line.positions), [&](const auto& glyph) {
                const auto [character, position] = glyph;
                draw_text(std::array<wchar_t, 2>{character, L'\0'}.data(), position + line.origin, false);
            });
        };
        std::ranges::for_each(run.lines, [&](const Line& line) { line.positions.empty() ? draw_text(line.text.Array(), ON_2dPoint{line.origin}, true) : spread(line); });
    };
    std::ranges::for_each(painted(look.ink, look.opacity), [&](const ON_Color& ink) { std::ranges::for_each(borrowed(pipeline.Engine()), std::bind_front(written, std::cref(ink))); });
}

auto anchor_of(const Run& run, ON_2dPoint at, double angle, const rasm_rhino_style& row, double dpi) -> Anchor {
    const ON_2dVector inset = dpi * std::bit_cast<ON_2dVector>(row.inset);
    ON_BoundingBox box{ON_3dPoint{run.min - inset}, ON_3dPoint{run.max + inset}};
    box.Transform(text_xform_of(at, angle));
    return {.at = at, .angle = angle, .box = box};
}

auto label(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Look& look, bool focused) -> void {
    const ON_4fRect box = rectangle_of(anchor.box);
    const std::array plates{
        Plate{.spread = 0.0, .face = with_opacity(look.fill, look.opacity), .shown = true},
        Plate{.spread = look.inner, .face = ON_Color::UnsetColor, .shown = focused},
    };
    draw_plates(pipeline, box, look, plates);
    write(pipeline, run, anchor.at, anchor.angle, look);
}

auto blit(List& list, viewport::State& state, const rasm_rhino_image& image, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void {
    const ON_4iRect pixels = pixels_of(rectangle);
    const rasm_rhino_viewport_rectangle destination{.left = pixels.left, .top = pixels.top, .width = pixels.Width(), .height = pixels.Height()};
    const auto svg_entry = [&list, &image] -> viewport::Svg& {
        const std::uint64_t key = key_of(image.svg);
        const auto existing = list.images.find(key);
        return existing != list.images.end() ? existing->second : list.images.emplace(key, viewport::Svg{.text = text_of(*list.rows, image.svg)}).first->second;
    };
    const auto rendered = image.svg.count != 0U ? viewport::draw(svg_entry(), pipeline, destination)
                                                : state.images.find(image.image).and_then([&](viewport::Image& found) { return viewport::draw(found, pipeline, destination); });
    draw_plates(pipeline, rectangle, look, std::array{Plate{.spread = look.inner, .face = ON_Color::UnsetColor, .shown = !rendered}});
}

}
