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
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ends_line(wchar_t point) -> bool { return point == L'\0' || ON_FontGlyph::IsEndOfLineCodePoint(static_cast<ON__UINT32>(point)); }

auto text_xform_of(ON_2dPoint at, double angle) -> ON_Xform {
    return ON_Xform::RotationTransformationFromAngleRadians(-angle, ON_3dVector::ZAxis, ON_3dPoint{at}) * ON_Xform::TranslationTransformation(ON_2dVector{at})
           * ON_Xform::DiagonalTransformation(1.0, -1.0, 1.0);
}

auto ground_of(const CDisplayPipelineAttributes& attributes, std::optional<const CRhinoView&> view) -> ON_Color {
    const auto corners = [&attributes] { return lerp(lerp(attributes.m_GradTopLeft, attributes.m_GradTopRight, 0.5), lerp(attributes.m_GradBotLeft, attributes.m_GradBotRight, 0.5), 0.5); };
    const auto application = [&view] {
        const CRhinoAppSettings& settings = RhinoApp().AppSettings();
        return view && view->IsPageView() ? settings.AppearanceSettings().m_pageview_paper_color : settings.ViewportBackgroundColor();
    };
    const auto mode = attributes.m_eFillMode;
    return mode == FBFM_SOLID_COLOR ? attributes.m_SolidColor : mode == FBFM_GRADIENT_2_COLOR || mode == FBFM_GRADIENT_4_COLOR ? corners() : application();
}

auto dark_of(const ON_Color& ground) -> bool {
    const auto linear = [](double channel) { return channel <= 0.04045 ? channel / 12.92 : std::pow((channel + 0.055) / 1.055, 2.4); };
    const double luminance = (0.2126 * linear(ground.FractionRed())) + (0.7152 * linear(ground.FractionGreen())) + (0.0722 * linear(ground.FractionBlue()));
    constexpr double offset = 0.05;
    return luminance + offset <= std::sqrt((1.0 + offset) * offset);
}

auto region_of(const ON_4fRect& rectangle) -> rhino_region {
    const ON_4iRect pixels = pixels_of(rectangle);
    return {.x = pixels.left, .y = pixels.top, .width = pixels.Width(), .height = pixels.Height()};
}

auto draw_rounded_rectangle(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, std::optional<double> spread, const Look& look, std::optional<ON_Color> fill = std::nullopt) -> void {
    const float width = pixel_length(look, look.width);
    const float halo = pixel_length(look, look.halo_width);
    const auto draw = [&](std::optional<ON_Color> border, float breadth, float extra, std::optional<ON_Color> face = std::nullopt) {
        std::ranges::for_each(border || face ? spread : std::nullopt, [&](double margin) {
            const float outset = pixel_length(look, margin) + extra;
            const auto radius = [&](double corner) { return std::max(0.0F, pixel_length(look, corner) + outset); };
            ON_4fRect box = rectangle;
            box.InflateRect(outset, outset);
            const auto rounded = [&](auto... corners) {
                pipeline.DrawRoundedRectangle(
                    box.CenterPoint(), box.Width(), box.Height(), radius(corners)..., border.value_or(ON_Color::UnsetColor), border ? breadth : 0.0F, face.value_or(ON_Color::UnsetColor));
            };
            std::apply(rounded, look.corners);
        });
    };
    draw(halo > 0.0F ? painted(look.halo, look.opacity) : std::nullopt, width + (2.0F * halo), halo);
    draw(width > 0.0F ? painted(look.stroke, look.opacity) : std::nullopt, width, 0.0F, fill);
}

}

auto measure(std::span<const Word> words, const Rows& rows, const rhino_style& row, double size, double dpi, bool railed) -> Run {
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
        const double extent = (word.size > 0.0 ? word.size : size) * dpi;
        const double scale = extent / static_cast<double>(ON_Font::Constants::AnnotationFontCellHeight);
        const auto& [face, digits] = rows.fonts[word.font];
        const ON_FontMetrics metrics = face.get().FontMetrics();
        const auto tabular = word.tabular ? digits : std::nullopt;
        const double leading = scale * metrics.LineSpace();
        const double ascent = scale * metrics.Ascent();
        const double descent = scale * metrics.Descent();
        const ON_wString cased = uppercase ? word.text.MapString(ON_Locale::CurrentCulture, ON_StringMapType::UpperCase) : word.text;
        const std::wstring_view terminated{cased.Array(), cased.IsEmpty() ? 0U : cased.UnsignedLength() + 1U};
        const auto add = [&](Setting held, const auto& chunk) {
            const auto end = std::ranges::find_if(chunk, ends_line);
            const std::wstring_view written{chunk.begin(), end};
            ON_wString shown = written.size() == cased.UnsignedLength() ? cased : ON_wString{written.data(), static_cast<int>(written.size())};
            ON_TextBox box;
            ON_SimpleArray<const ON_FontGlyph*> found;
            const int lines = ON_FontGlyph::GetGlyphList(shown.Array(), &face.get(), ON_UnicodeCodePoint::ON_InvalidCodePoint, found, true, 1.0, box);
            const bool laid = lines > 0 && box.IsSet();
            const bool paired = lines == 1 && laid && found.UnsignedCount() == shown.UnsignedLength();
            const auto digit = [](const ON_FontGlyph* glyph) static { return ON_wString::IsDecimalDigit(static_cast<wchar_t>(glyph->CodePoint())); };
            const bool spread = railed || std::fabs(tracking) > 0.0 || (tabular && std::ranges::any_of(found, digit));
            const std::span<const ON_FontGlyph* const> cells = std::span{found}.first(paired && spread ? found.UnsignedCount() : 0U);
            std::vector<ON_2dPoint> positions(cells.size());
            std::transform_inclusive_scan(
                cells.begin(),
                cells.end(),
                positions.begin(),
                [](ON_2dPoint before, ON_2dPoint next) static { return ON_2dPoint{before.y + next.x, before.y + next.y}; },
                [&](const ON_FontGlyph* glyph) {
                    const int advance = glyph->GlyphBox().m_advance.i;
                    const int width = tabular && digit(glyph) ? *tabular : advance;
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
        const auto draw_text = [&](const Line& line, const wchar_t* characters, const ON_2dPoint& position) {
            const Placed_glyph glyph = next == anchor.glyphs.end() ? Placed_glyph{.at = xform * (position + line.origin), .angle = anchor.angle} : *next++;
            engine.DrawString(characters,
                line.accent ? accent : ink,
                glyph.at,
                glyph.angle,
                ON::TextHorizontalAlignment::Left,
                ON::TextVerticalAlignment::BottomOfTop,
                static_cast<float>(line.height),
                &line.font.get(),
                line.positions.empty());
        };
        const auto spread = [&](const Line& line) {
            std::ranges::for_each(std::views::zip(values::view_of(line.text), line.positions), [&](const auto& glyph) {
                const auto [character, position] = glyph;
                draw_text(line, std::array{character, L'\0'}.data(), position);
            });
        };
        std::ranges::for_each(run.lines, [&](const Line& line) { line.positions.empty() ? draw_text(line, line.text.Array(), ON_2dPoint::Origin) : spread(line); });
        std::ranges::for_each(run.lines | std::views::filter(&Line::refused), [&](const Line& refused) {
            const double below = refused.box.m_min.y - look.dpi;
            const ON_2fPoint start{xform * ON_2dPoint{refused.box.m_min.x, below}};
            const ON_2fPoint end{xform * ON_2dPoint{refused.box.m_max.x, below}};
            pipeline.Draw2dLine(start.x, start.y, end.x, end.y, accent, pixel_length(look, 2.0), RhinoDashStyle::Solid, false);
        });
    };
    std::ranges::for_each(painted(look.ink, look.opacity), [&](const ON_Color& ink) { std::ranges::for_each(values::borrowed(pipeline.Engine()), std::bind_front(written, std::cref(ink))); });
}

auto plate_of(const Run& run, const rhino_style& row, double dpi) -> ON_BoundingBox {
    const ON_2dVector inset = dpi * std::bit_cast<ON_2dVector>(row.inset);
    return ON_BoundingBox{ON_3dPoint{run.min - inset}, ON_3dPoint{run.max + inset}};
}

auto shifted(ON_2dPoint at, double angle, ON_2dVector shift) -> ON_2dPoint { return text_xform_of(at, angle) * ON_2dPoint{shift}; }

auto view_of(const CRhinoDisplayPipeline& pipeline) -> std::optional<View> {
    const CRhinoViewport* const rhino = pipeline.GetRhinoVP();
    const ON_Viewport& viewport = pipeline.VP();
    ON_Xform camera;
    ON_Xform device;
    ON_Xform local;
    ON_4iRect port{};
    const bool known = viewport.GetXform(ON::world_cs, ON::camera_cs, camera) && viewport.GetXform(ON::world_cs, ON::screen_cs, device) && viewport.GetXform(ON::screen_cs, ON::world_cs, local)
                       && viewport.GetScreenPort(&port.left, &port.right, &port.bottom, &port.top);
    return values::borrowed(known ? pipeline.DisplayAttrs() : nullptr).transform([&](const CDisplayPipelineAttributes& attributes) {
        const CRhinoDoc* const document = pipeline.GeometrySource();
        ON_Xform clip;
        const bool clipped = viewport.GetXform(ON::world_cs, ON::clip_cs, clip);
        View view{
            .viewport = std::optional<ON_Viewport>{std::in_place},
            .document = document ? document->RuntimeSerialNumber()
                        : rhino  ? rhino->DocumentRuntimeSerialNumber()
                                 : 0U,
            .id = rhino ? rhino->ViewportId() : ON_nil_uuid,
            .projection = {.camera = camera, .clip = clipped ? std::optional{clip} : std::nullopt},
            .device = device,
            .local = local,
            .port = port,
            .dpi = dpi_of(pipeline),
            .point_size = static_cast<double>(attributes.m_nPointSize),
            .serial = rhino ? rhino->RuntimeSerialNumber() : 0U,
            .dark = dark_of(ground_of(attributes, values::borrowed<const CRhinoView>(pipeline.GetRhinoView())))
        };
        viewport.ShallowCopy(&*view.viewport);
        return view;
    });
}

auto view_in(const View& view, const ON_Xform& model) -> View {
    return {
        .document = view.document, .projection = {.camera = view.projection.camera * model}, .device = view.device * model, .local = model.Inverse() * view.local, .port = view.port, .dpi = view.dpi
    };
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

auto draw_panel(CRhinoDisplayPipeline& pipeline, const ON_4fRect& box, const Look& look, std::optional<const Rows&> rows) -> void {
    const auto fill = painted(look.fill, look.opacity);
    const rhino_shadow& shadow = look.row.get().shadow;
    const auto cast = [&](viewport::Drawing& held) -> std::optional<values::Rhino_error> {
        const float blur = pixel_length(look, shadow.blur);
        ON_4fRect thrown = box;
        thrown.InflateRect(blur, blur);
        thrown.OffsetRect(ON_2fVector{std::bit_cast<ON_2dVector>(shadow.offset) * look.dpi});
        const float corner = pixel_length(look, std::ranges::max(look.corners));
        const auto result = viewport::draw_framed(held, pipeline, region_of(thrown), static_cast<int>(std::ceil(blur + corner)));
        return result ? std::nullopt : std::optional{result.error()};
    };
    const auto refusal = (fill ? rows : std::nullopt).and_then([&](const Rows& held) { return held.drawing(shadow.image); }).and_then(cast);
    std::ranges::for_each(refusal, [](values::Rhino_error reason) static { os_log_error(OS_LOG_DEFAULT, "viewport shadow draw refused: %u", static_cast<unsigned int>(reason)); });
    draw_rounded_rectangle(pipeline, box, 0.0, look, fill);
}

auto label(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Look& look, bool focused, std::optional<const Rows&> rows) -> void {
    const ON_4fRect box = rectangle_of(anchor.box);
    draw_panel(pipeline, box, look, rows);
    draw_rounded_rectangle(pipeline, box, focused ? std::optional{look.inner} : std::nullopt, look);
    write(pipeline, run, anchor, look);
}

auto blit(const Rows& rows, const rhino_image& image, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void {
    const bool rendered = rows.drawing(image.image).transform([&](viewport::Drawing& drawing) { return viewport::draw(drawing, pipeline, region_of(rectangle)).has_value(); }).value_or(false);
    draw_rounded_rectangle(pipeline, rectangle, rendered ? std::nullopt : std::optional{look.inner}, look);
}

}
