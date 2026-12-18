#include "rhino/interactive/scene/screens.hpp"

#include <magic_enum/magic_enum_flags.hpp>
#include <os/log.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <functional>
#include <limits>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto skip = [] static noexcept {};

// --- [MODELS] --------------------------------------------------------------------------

struct Layer {
    ON_Color border;
    float breadth;
    float outset;
    ON_Color face;
    bool shown;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ends_line(wchar_t point) -> bool { return point == L'\0' || ON_FontGlyph::IsEndOfLineCodePoint(static_cast<ON__UINT32>(point)); }

auto is_numeral(const ON_FontGlyph& glyph) -> bool { return glyph.CodePoint() >= ON__UINT32{'0'} && glyph.CodePoint() <= ON__UINT32{'9'}; }

auto text_xform_of(ON_2dPoint at, double angle) -> ON_Xform {
    return ON_Xform::RotationTransformationFromAngleRadians(-angle, ON_3dVector::ZAxis, ON_3dPoint{at}) * ON_Xform::TranslationTransformation(ON_2dVector{at})
           * ON_Xform::DiagonalTransformation(1.0, -1.0, 1.0);
}

auto draw_rounded_rectangle(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, double spread, const Look& look, const ON_Color& fill_color) -> void {
    const auto outset = static_cast<float>(spread * look.dpi);
    const auto width = static_cast<float>(look.width * look.dpi);
    const auto halo_width = static_cast<float>(look.halo_width * look.dpi);
    const ON_Color halo = with_opacity(look.halo, look.opacity);
    const ON_Color stroke = with_opacity(look.stroke, look.opacity);
    const bool stroked = visible(stroke) && width > 0.0F;
    const bool filled = visible(fill_color);
    const std::array layers{
        Layer{.border = halo, .breadth = width + (2.0F * halo_width), .outset = outset + halo_width, .face = ON_Color::UnsetColor, .shown = visible(halo) && halo_width > 0.0F},
        Layer{.border = stroked ? stroke : ON_Color::UnsetColor, .breadth = stroked ? width : 0.0F, .outset = outset, .face = filled ? fill_color : ON_Color::UnsetColor, .shown = stroked || filled}
    };
    std::ranges::for_each(layers | std::views::filter(&Layer::shown), [&](const Layer& layer) {
        const auto radius = [&](std::size_t corner) { return std::max(0.0F, static_cast<float>(look.corners[corner] * look.dpi) + layer.outset); };
        pipeline.DrawRoundedRectangle(rectangle.CenterPoint(),
            rectangle.Width() + (2.0F * layer.outset),
            rectangle.Height() + (2.0F * layer.outset),
            radius(0U),
            radius(1U),
            radius(2U),
            radius(3U),
            layer.border,
            layer.breadth,
            layer.face);
    });
}

}

auto measure(std::span<const Word> words, const Rows& rows, const rhino_style& row, double size, double dpi, bool railed) -> Run {
    const double height = size * dpi;
    const double tracking = row.tracking * dpi;
    const bool uppercase = magic_enum::enum_flags_test(row.flags, rhino_style_flags_uppercase);
    const auto joined = [](wchar_t left, wchar_t right) static { return !ends_line(left) || ON_FontGlyph::IsCarriageReturnAndLineFeed(static_cast<ON__UINT32>(left), static_cast<ON__UINT32>(right)); };

    struct Setting {
        Run run;
        double along;
        double baseline;
        double spacing{};
    };

    const auto set = [&](Setting begun, const Word& word) {
        const double extent = word.size > 0.0 ? word.size * dpi : height;
        const double scale = extent / static_cast<double>(ON_Font::Constants::AnnotationFontCellHeight);
        const ON_FontMetrics metrics = rows.fonts[word.font].face.get().FontMetrics();
        const double leading = scale * metrics.LineSpace();
        const double ascent = scale * metrics.Ascent();
        const double descent = scale * metrics.Descent();
        const ON_wString cased = uppercase ? word.text.MapString(ON_Locale::CurrentCulture, ON_StringMapType::UpperCase) : word.text;
        const std::wstring_view terminated{cased.Array(), cased.IsEmpty() ? 0U : cased.UnsignedLength() + 1U};
        const auto add = [&, &font = rows.fonts[word.font]](Setting held, const auto& chunk) {
            const auto& face = font.face;
            const std::optional<int> tabular = word.tabular ? font.tabular : std::nullopt;
            const auto end = std::ranges::find_if(chunk, ends_line);
            const std::wstring_view written{chunk.begin(), end};
            ON_wString shown = written.size() == cased.UnsignedLength() ? cased : ON_wString{written.data(), static_cast<int>(written.size())};
            ON_TextBox box;
            ON_SimpleArray<const ON_FontGlyph*> found;
            const int lines = ON_FontGlyph::GetGlyphList(shown.Array(), &face.get(), ON_UnicodeCodePoint::ON_InvalidCodePoint, found, true, 1.0, box);
            const bool laid = lines > 0 && box.IsSet();
            const bool paired = lines == 1 && laid && found.UnsignedCount() == shown.UnsignedLength();
            const bool spread =
                railed || std::fabs(tracking) > 0.0 || (tabular && std::ranges::any_of(found, is_numeral, [](const ON_FontGlyph* glyph) static -> const ON_FontGlyph& { return *glyph; }));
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
            const double advance = !positions.empty() ? positions.back().y : laid ? scale * box.m_advance.i : 0.0;
            const double reach = !positions.empty() ? advance - tracking : laid ? scale * box.m_bbmax.i : 0.0;
            std::ranges::fill(positions | std::views::transform(&ON_2dPoint::y), 0.0);
            Run& run = held.run;
            run.min = ON_2dPoint{laid ? std::min(held.along + (scale * box.m_bbmin.i), run.min.x) : run.min.x, std::min(descent - held.baseline, run.min.y)};
            run.max = ON_2dPoint{std::max(held.along + reach, run.max.x), std::max(ascent - held.baseline, run.max.y)};
            run.lines.push_back(Line{
                .text = std::move(shown),
                .positions = std::move(positions),
                .font = face,
                .origin = ON_2dVector{held.along, -held.baseline},
                .box = ON_BoundingBox{ON_3dPoint{held.along, descent - held.baseline, 0.0}, ON_3dPoint{held.along + advance, ascent - held.baseline, 0.0}},
                .field = word.field,
                .format = word.format,
                .accelerator = word.accelerator,
                .refused = word.refused,
                .accent = word.accent,
                .height = extent
            });
            const bool broken = end != std::ranges::end(chunk) && *end != L'\0';
            const double spacing = std::max(held.spacing, leading);
            return Setting{.run = std::move(held.run), .along = broken ? 0.0 : held.along + advance, .baseline = held.baseline + (broken ? spacing : 0.0), .spacing = broken ? 0.0 : spacing};
        };
        return std::ranges::fold_left(terminated | std::views::chunk_by(joined), std::move(begun), add);
    };
    return std::ranges::fold_left(words, Setting{.run = {.lines = {}, .min = ON_2dPoint::Origin, .max = ON_2dPoint::Origin}, .along = 0.0, .baseline = 0.0}, set).run;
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

auto write(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Look& look) -> void {
    const auto written = [&, xform = text_xform_of(anchor.at, anchor.angle)](const ON_Color& ink, CRhinoDisplayEngine& engine) {
        const ON_Color accent = painted(look.stroke, look.opacity).value_or(ink);
        auto next = anchor.glyphs.begin();
        const auto draw_text = [&](const Line& line, const wchar_t* characters, const ON_2dPoint& position, bool kerned) {
            const Placed_glyph glyph = next == anchor.glyphs.end() ? Placed_glyph{.at = ON_2dPoint{xform * position}, .angle = anchor.angle} : *next++;
            engine.DrawString(characters,
                line.accent ? accent : ink,
                glyph.at,
                glyph.angle,
                ON::TextHorizontalAlignment::Left,
                ON::TextVerticalAlignment::BottomOfTop,
                static_cast<float>(line.height),
                &line.font.get(),
                kerned);
        };
        const auto spread = [&](const Line& line) {
            std::ranges::for_each(std::views::zip(values::view_of(line.text), line.positions), [&](const auto& glyph) {
                const auto [character, position] = glyph;
                draw_text(line, std::array<wchar_t, 2>{character, L'\0'}.data(), position + line.origin, false);
            });
        };
        std::ranges::for_each(run.lines, [&](const Line& line) {
            line.positions.empty() ? draw_text(line, line.text.Array(), ON_2dPoint{line.origin}, true) : spread(line);
            const auto strike = [&] {
                const double below = line.box.m_min.y - look.dpi;
                const ON_2fPoint start{xform * ON_2dPoint{line.box.m_min.x, below}};
                const ON_2fPoint end{xform * ON_2dPoint{line.box.m_max.x, below}};
                pipeline.Draw2dLine(start.x, start.y, end.x, end.y, accent, static_cast<float>(2.0 * look.dpi), RhinoDashStyle::Solid, false);
            };
            line.refused ? strike() : skip();
        });
    };
    std::ranges::for_each(painted(look.ink, look.opacity), [&](const ON_Color& ink) { std::ranges::for_each(values::borrowed(pipeline.Engine()), std::bind_front(written, std::cref(ink))); });
}

auto plate_of(const Run& run, const rhino_style& row, double dpi) -> ON_BoundingBox {
    const ON_2dVector inset = dpi * std::bit_cast<ON_2dVector>(row.inset);
    return ON_BoundingBox{ON_3dPoint{run.min - inset}, ON_3dPoint{run.max + inset}};
}

auto shifted(ON_2dPoint at, double angle, ON_2dVector shift) -> ON_2dPoint { return ON_2dPoint{text_xform_of(at, angle) * ON_3dPoint{shift.x, shift.y, 0.0}}; }

auto view_in(View view, const ON_Xform& model) -> View {
    view.device = view.device * model;
    view.local = model.Inverse() * view.local;
    view.projection.camera = view.projection.camera * model;
    return view;
}

auto anchor_of(const Run& run, ON_2dPoint at, double angle, const rhino_style& row, double dpi) -> Anchor {
    ON_BoundingBox box = plate_of(run, row, dpi);
    const ON_Xform placed = text_xform_of(at, angle);
    box.Transform(placed);
    const auto field = [&](const Line& line) {
        ON_BoundingBox bounds = line.box;
        bounds.Transform(placed);
        return Field{.component = line.field.first, .format = line.format, .box = bounds, .accelerator = line.accelerator};
    };
    return {.at = at, .angle = angle, .box = box, .fields = run.lines | std::views::filter([](const Line& line) {
                return line.field.count != 0U;
            }) | std::views::transform(field) | std::ranges::to<std::vector>()};
}

auto draw_panel(CRhinoDisplayPipeline& pipeline, const ON_4fRect& box, const Look& look, std::optional<const Rows&> rows) -> void {
    const auto fill = painted(look.fill, look.opacity);
    const rhino_shadow& shadow = look.row.get().shadow;
    const auto cast = [&](viewport::Drawing& held) -> std::optional<values::Rhino_error> {
        const double blur = shadow.blur * look.dpi;
        const ON_2dVector offset = std::bit_cast<ON_2dVector>(shadow.offset) * look.dpi;
        const auto spread = static_cast<float>(blur);
        const ON_2fVector moved{static_cast<float>(offset.x), static_cast<float>(offset.y)};
        const ON_4fRect thrown{ON_2fPoint{box.left - spread, box.top - spread} + moved, ON_2fPoint{box.right + spread, box.bottom + spread} + moved};
        const ON_4iRect pixels = pixels_of(thrown);
        const double corner = std::ranges::max(look.corners) * look.dpi;
        const auto result =
            viewport::draw_framed(held, pipeline, rhino_region{.x = pixels.left, .y = pixels.top, .width = pixels.Width(), .height = pixels.Height()}, static_cast<int>(std::ceil(blur + corner)));
        return result ? std::nullopt : std::optional{result.error()};
    };
    const auto refusal = (fill ? rows : std::nullopt).and_then([&](const Rows& held) { return held.drawing(shadow.image); }).and_then(cast);
    std::ranges::for_each(refusal, [](values::Rhino_error reason) static { os_log_error(OS_LOG_DEFAULT, "viewport shadow draw refused: %u", static_cast<unsigned int>(reason)); });
    draw_rounded_rectangle(pipeline, box, 0.0, look, fill.value_or(ON_Color::UnsetColor));
}

auto label(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Look& look, bool focused, std::optional<const Rows&> rows) -> void {
    const ON_4fRect box = rectangle_of(anchor.box);
    draw_panel(pipeline, box, look, rows);
    focused ? draw_rounded_rectangle(pipeline, box, look.inner, look, ON_Color::UnsetColor) : skip();
    write(pipeline, run, anchor, look);
}

auto blit(const Rows& rows, const rhino_image& image, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void {
    const ON_4iRect pixels = pixels_of(rectangle);
    const bool rendered = rows.drawing(image.image)
                              .transform([&](viewport::Drawing& drawing) {
                                  return viewport::draw(drawing, pipeline, rhino_region{.x = pixels.left, .y = pixels.top, .width = pixels.Width(), .height = pixels.Height()}).has_value();
                              })
                              .value_or(false);
    rendered ? skip() : draw_rounded_rectangle(pipeline, rectangle, look.inner, look, ON_Color::UnsetColor);
}

}
