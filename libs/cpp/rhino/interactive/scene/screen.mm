#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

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
#include <initializer_list>
#include <limits>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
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

struct Line_metrics {
    Line line;
    ON_2dPoint min;
    ON_2dPoint max;
};

struct Band {
    int source;
    int source_size;
    int destination;
    int destination_size;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lines_of(std::wstring_view text, std::vector<std::wstring_view> lines) -> std::vector<std::wstring_view> {
    const auto end = std::ranges::find_if(text, [](wchar_t point) { return ON_FontGlyph::IsEndOfLineCodePoint(static_cast<ON__UINT32>(point)); });
    const std::wstring_view after{std::ranges::next(end, 1, text.end()), text.end()};
    lines.emplace_back(text.begin(), end);
    return end == text.end()
               ? std::move(lines)
               : lines_of(after.substr(!after.empty() && ON_FontGlyph::IsCarriageReturnAndLineFeed(static_cast<ON__UINT32>(*end), static_cast<ON__UINT32>(after.front())) ? 1U : 0U), std::move(lines));
}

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
    const auto painted = [&](ON_Color border, float breadth, ON_Color face) {
        pipeline.DrawRoundedRectangle(rectangle.CenterPoint(), rectangle.Width(), rectangle.Height(), radius, border, breadth, face);
    };
    std::ranges::for_each(visible(halo) && halo_width > 0.0F ? std::optional{halo} : std::nullopt, [&](ON_Color highlight) { painted(highlight, width + (2.0F * halo_width), ON_Color::UnsetColor); });
    std::ranges::for_each(
        stroked || visible(fill_color) ? std::optional{fill_color} : std::nullopt, [&](ON_Color fill) { painted(stroke, stroked ? width : 0.0F, visible(fill) ? fill : ON_Color::UnsetColor); });
}

}

auto measure(ON_wString text, const Rows& rows, const rasm_rhino_style& row, double size, double dpi) -> Run {
    const ON_Font& font = rows.fonts[row.font];
    const double height = size * dpi;
    const double tracking = row.tracking * dpi;
    const double scale = height / static_cast<double>(ON_Font::Constants::AnnotationFontCellHeight);
    const auto digits = std::views::iota(ON__UINT32{'0'}, ON__UINT32{'9'} + 1U);
    const std::vector<int> numerals = digits | std::views::transform([&font](ON__UINT32 point) {
        return borrowed(font.CodePointGlyph(point)).transform([](const ON_FontGlyph& glyph) { return glyph.GlyphBox().m_advance.i; });
    }) | std::views::join | std::ranges::to<std::vector>();
    const std::optional<int> tabular = std::ranges::adjacent_find(numerals, std::ranges::not_equal_to{}) == numerals.end() ? std::nullopt : std::optional{std::ranges::max(numerals)};
    const auto numeral = [&digits](const ON_FontGlyph* glyph) { return std::ranges::contains(digits, glyph->CodePoint()); };
    const auto width = [&tabular, &numeral](const ON_FontGlyph* glyph) { return numeral(glyph) ? tabular.value_or(glyph->GlyphBox().m_advance.i) : glyph->GlyphBox().m_advance.i; };
    const ON_wString cased = magic_enum::enum_flags_test(row.flags, rasm_rhino_style_flags_uppercase) ? text.MapString(ON_Locale::CurrentCulture, ON_StringMapType::UpperCase) : std::move(text);
    const std::wstring_view whole{cased.Array(), cased.UnsignedLength()};
    std::vector<Line_metrics> measured =
        std::views::zip(std::views::iota(0UZ), whole.empty() ? std::vector<std::wstring_view>{} : lines_of(whole, {}))
        | std::views::transform([&](const auto& numbered) {
              const auto& [index, line] = numbered;
              ON_wString held{line.data(), static_cast<int>(line.size())};
              ON_TextBox box;
              ON_SimpleArray<const ON_FontGlyph*> found;
              const int lines = ON_FontGlyph::GetGlyphList(held.Array(), &font, ON_UnicodeCodePoint::ON_InvalidCodePoint, found, true, 1.0, box);
              const bool laid = lines > 0 && box.IsSet();
              const std::span<const ON_FontGlyph* const> cells = std::span{found}.first(
                  lines == 1 && laid && found.UnsignedCount() == held.UnsignedLength() && (std::fabs(tracking) > 0.0 || (tabular && std::ranges::any_of(found, numeral))) ? found.UnsignedCount() : 0U);
              std::vector<double> starts(cells.size());
              std::transform_exclusive_scan(cells.begin(), cells.end(), starts.begin(), 0.0, std::plus{}, [&](const ON_FontGlyph* glyph) { return (scale * width(glyph)) + tracking; });
              const double baseline = static_cast<double>(index) * scale * font.FontMetrics().LineSpace();
              return Line_metrics{
                  .line =
                      Line{
                          .text = std::move(held),
                          .positions = std::views::zip(cells, starts) | std::views::transform([&](const auto& cell) {
                              const auto& [glyph, start] = cell;
                              return ON_2dPoint{start + (0.5 * scale * (width(glyph) - glyph->GlyphBox().m_advance.i)), 0.0};
                          }) | std::ranges::to<std::vector>(),
                          .origin = ON_2dVector{0.0, -baseline},
                      },
                  .min = ON_2dPoint{laid ? std::min(scale * box.m_bbmin.i, 0.0) : 0.0, (scale * font.FontMetrics().Descent()) - baseline},
                  .max = ON_2dPoint{!cells.empty() ? starts.back() + (scale * width(cells.back()))
                                    : laid         ? scale * box.m_bbmax.i
                                                   : 0.0,
                      (scale * font.FontMetrics().Ascent()) - baseline},
              };
          })
        | std::ranges::to<std::vector>();
    const ON_BoundingBox box = std::ranges::fold_left(measured, ON_BoundingBox::EmptyBoundingBox, [](ON_BoundingBox held, const Line_metrics& line) {
        held.Set(line.min, true);
        held.Set(line.max, true);
        return held;
    });
    return Run{
        .lines = measured | std::views::as_rvalue | std::views::transform(&Line_metrics::line) | std::ranges::to<std::vector>(),
        .font = font,
        .min = box.IsValid() ? ON_2dPoint{box.m_min} : ON_2dPoint::Origin,
        .max = box.IsValid() ? ON_2dPoint{box.m_max} : ON_2dPoint::Origin,
        .height = height,
    };
}

auto rectangle_of(const ON_BoundingBox& box) -> ON_4fRect { return {ON_2fPoint{box.m_min}, ON_2fPoint{box.m_max}}; }

auto pixels_of(const ON_4fRect& rectangle) -> ON_4iRect {
    const auto rounded = [](float coordinate) static { return std::round(static_cast<double>(coordinate)); };
    const double left = rounded(rectangle.left);
    const double top = rounded(rectangle.top);
    const double right = rounded(rectangle.right);
    const double bottom = rounded(rectangle.bottom);
    constexpr auto minimum = static_cast<double>(std::numeric_limits<int>::min());
    constexpr auto maximum = static_cast<double>(std::numeric_limits<int>::max());
    const auto fits = [](double coordinate) static { return coordinate >= minimum && coordinate <= maximum; };
    return fits(left) && fits(top) && fits(right) && fits(bottom) && std::abs(right - left) <= maximum && std::abs(bottom - top) <= maximum
               ? ON_4iRect{static_cast<int>(left), static_cast<int>(top), static_cast<int>(right), static_cast<int>(bottom)}
               : ON_4iRect::Zero;
}

auto outline(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void { draw_rounded_rectangle(pipeline, rectangle, look.inner, look, ON_Color::UnsetColor); }

auto shade(viewport::State& state, const CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void {
    const rasm_rhino_shadow& shadow = look.row.get().shadow;
    CRhinoDisplayEngine* const engine = pipeline.Engine();
    const auto image = engine != nullptr && std::isgreater(look.opacity, 0.0) ? state.images.find(shadow.image) : std::unexpected{Refusal::declined};
    const auto bitmap = image ? image->get().visit(Overloaded{
                                    [](viewport::Bitmap& found) static { return borrowed(&found); },
                                    [](const viewport::Svg&) static -> std::optional<viewport::Bitmap&> { return std::nullopt; },
                                })
                              : std::nullopt;
    std::ranges::for_each(bitmap, [&](viewport::Bitmap& pixels) {
        const double reach = shadow.blur * look.dpi;
        const double corner = std::round(reach + (look.corner * look.dpi));
        const ON_4iRect frame = [&] {
            ON_4fRect cast{rectangle};
            const auto spread = static_cast<float>(reach);
            cast.OffsetRect(ON_2fVector{look.dpi * std::bit_cast<ON_2dVector>(shadow.offset)});
            cast.InflateRect(spread, spread);
            return pixels_of(cast);
        }();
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
        const std::array<Band, 3> rows = bands(pixels.height, frame.top, frame.bottom);
        const std::array<Band, 3> columns = bands(pixels.width, frame.left, frame.right);
        const auto row = [&](std::size_t index) -> const Band& { return rows[index / columns.size()]; };
        const auto column = [&](std::size_t index) -> const Band& { return columns[index % columns.size()]; };
        auto slices = std::views::zip(std::views::indices(rows.size() * columns.size()), pixels.slices | std::views::join) | std::views::filter([&](const auto& entry) {
            const auto [cell, cache] = entry;
            return row(cell).source_size > 0 && column(cell).source_size > 0 && row(cell).destination_size > 0 && column(cell).destination_size > 0;
        });
        std::ranges::for_each(slices, [&](const auto& entry) {
            auto [cell, cache] = entry;
            const Band& down = row(cell);
            const Band& across = column(cell);
            const int first = pixels.bottom_up ? pixels.height - down.source - down.source_size : down.source;
            engine->DrawBitmap(
                std::span{pixels.pixels}
                    .subspan((static_cast<std::size_t>(first) * static_cast<std::size_t>(pixels.row_stride)) + (static_cast<std::size_t>(across.source) * viewport::bytes_per_pixel(pixels.format)))
                    .data(),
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
}

auto write(const CRhinoDisplayPipeline& pipeline, const Run& run, ON_2dPoint at, double angle, const Look& look) -> void {
    const ON_Color ink = with_opacity(look.ink, look.opacity);
    CRhinoDisplayEngine* const engine = pipeline.Engine();
    const auto height = static_cast<float>(run.height);
    const ON_Xform xform = text_xform_of(at, angle);
    std::ranges::for_each(visible(ink) ? borrowed(engine) : std::nullopt, [&](CRhinoDisplayEngine& held) {
        std::ranges::for_each(run.lines, [&](const Line& line) {
            const auto text = [&](const wchar_t* written, ON_2dPoint position, bool kerned) {
                held.DrawString(written, ink, xform * position, angle, ON::TextHorizontalAlignment::Left, ON::TextVerticalAlignment::BottomOfTop, height, &run.font.get(), kerned);
            };
            std::ranges::for_each(line.positions.empty() ? borrowed(line.text.Array()) : std::nullopt, [&](const wchar_t&) { text(line.text.Array(), ON_2dPoint{line.origin}, true); });
            const auto glyphs = std::views::zip(std::wstring_view{line.text.Array(), line.text.UnsignedLength()}, line.positions);
            std::ranges::for_each(glyphs, [&](const auto& glyph) {
                const auto [character, position] = glyph;
                const std::array<wchar_t, 2> written{character, L'\0'};
                text(written.data(), position + line.origin, false);
            });
        });
    });
}

auto anchor_of(const Run& run, ON_2dPoint at, double angle, const rasm_rhino_style& row, double dpi) -> Anchor {
    const ON_2dVector inset = dpi * std::bit_cast<ON_2dVector>(row.inset);
    ON_BoundingBox box{ON_3dPoint{run.min - inset}, ON_3dPoint{run.max + inset}};
    box.Transform(text_xform_of(at, angle));
    return {.at = at, .angle = angle, .box = box};
}

auto label(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Look& look, bool focused) -> void {
    const ON_4fRect box = rectangle_of(anchor.box);
    draw_rounded_rectangle(pipeline, box, 0.0, look, with_opacity(look.fill, look.opacity));
    std::ranges::for_each(focused ? std::optional{box} : std::nullopt, [&](const ON_4fRect& plate) { outline(pipeline, plate, look); });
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
    const std::expected<void, Refusal> drawn = image.svg.count != 0U ? viewport::draw(svg_entry(), pipeline, destination)
                                                                     : state.images.find(image.image).and_then([&](viewport::Image& found) { return viewport::draw(found, pipeline, destination); });
    std::ranges::for_each(drawn ? std::nullopt : borrowed(&rectangle), [&](const ON_4fRect& placeholder) { outline(pipeline, placeholder, look); });
}

}
