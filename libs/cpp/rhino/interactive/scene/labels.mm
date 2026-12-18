#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto skip = [] static noexcept {};

// --- [MODELS] --------------------------------------------------------------------------

template <typename Alignment>
struct Share {
    Alignment alignment;
    double low;
    double high;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARTS]

template <typename Shape>
auto primitives_of(const Reader& reader) {
    return indices_of(reader.row().primitives) | std::views::filter([&rows = reader.rows().primitives](std::uint32_t primitive) { return as<Shape>(rows[primitive]).has_value(); });
}

template <typename Shape>
auto first_of(const Reader& reader) -> std::optional<const Shape&> {
    auto found = primitives_of<Shape>(reader);
    return found.empty() ? std::nullopt : as<Shape>(reader.rows().primitives[found.front()]);
}

auto is_drawn(const Reader& reader) noexcept -> bool {
    const Placement& placement = reader.placement();
    return placement.visible && placement.opacity > 0.0;
}

auto is_active(const Reader& reader) noexcept -> bool {
    const rhino_style_state state = reader.placement().state;
    return state == rhino_style_state_pressed || state == rhino_style_state_hover || reader.list().interaction.focused == reader.part();
}

// --- [CANDIDATES]

auto ranked(const Reader& reader, const View& view, Candidate candidate) -> std::optional<Candidate> {
    candidate.stands = candidate.claim == Claim::handle || (candidate.claim == Claim::readout && is_active(reader)) || (candidate.claim == Claim::inset && candidate.options.size() == 1U);
    candidate.part = reader.part();
    candidate.depth = -(view.projection.camera * reader.placement().frame.origin).z;
    const auto& kept = reader.evaluation().chosen;
    const auto found = candidate.options.empty() ? kept.end() : kept.find(text_key_of(candidate));
    candidate.chosen = found == kept.end() ? std::nullopt : std::optional{found->second};
    std::ranges::for_each(candidate.options | std::views::take(1UZ), [&](const Option& first) { candidate.anchor = first.anchor; });
    return candidate.anchor.box.IsValid() && std::isfinite(candidate.depth) ? std::optional{std::move(candidate)} : std::nullopt;
}

constexpr std::array horizontal_shares{
    Share{.alignment = ON::TextHorizontalAlignment::Left, .low = 0.0, .high = 0.0},
    Share{.alignment = ON::TextHorizontalAlignment::Center, .low = 0.5, .high = 0.5},
    Share{.alignment = ON::TextHorizontalAlignment::Right, .low = 0.0, .high = 1.0},
    Share{.alignment = ON::TextHorizontalAlignment::Auto, .low = 0.0, .high = 0.0},
    Share{.alignment = ON::TextHorizontalAlignment::Justify, .low = 0.0, .high = 0.0}
};
static_assert(indexed(horizontal_shares, &Share<ON::TextHorizontalAlignment>::alignment));

constexpr std::array vertical_shares{
    Share{.alignment = ON::TextVerticalAlignment::Top, .low = 0.0, .high = 1.0},
    Share{.alignment = ON::TextVerticalAlignment::MiddleOfTop, .low = 0.5, .high = 0.5},
    Share{.alignment = ON::TextVerticalAlignment::BottomOfTop, .low = 0.0, .high = 0.0},
    Share{.alignment = ON::TextVerticalAlignment::Middle, .low = 0.5, .high = 0.5},
    Share{.alignment = ON::TextVerticalAlignment::MiddleOfBottom, .low = 0.5, .high = 0.5},
    Share{.alignment = ON::TextVerticalAlignment::Bottom, .low = 0.0, .high = 0.0},
    Share{.alignment = ON::TextVerticalAlignment::BottomOfBoundingBox, .low = 1.0, .high = 0.0}
};
static_assert(indexed(vertical_shares, &Share<ON::TextVerticalAlignment>::alignment));

auto alignment_of(const ON_2dPoint& low, const ON_2dPoint& high, const rhino_label_place& place) -> ON_2dVector {
    const auto shift = [](const auto& share, double from, double to) static { return -((share.low * from) + (share.high * to)); };
    return ON_2dVector{shift(horizontal_shares[place.horizontal], low.x, high.x), shift(vertical_shares[place.vertical], low.y, high.y)};
}

auto lettered(const Reader& reader, std::optional<Text>& held, rhino_range readout, std::uint32_t style, double size, const View& view, rhino_range rail = {}) -> const std::optional<Run>& {
    const double dpi = reader.evaluation().dpi;
    const Text_key key{.lettering = lettering_of(reader), .values = readout_digest_of(reader, readout), .sizes = {size, dpi}};
    return current(held, key, [&](const Text_key&) {
        const rhino_style& row = style_of(reader, style);
        const std::vector<Word> words = readout_words_of(reader, readout, row.font, view.document);
        return std::ranges::all_of(words, &ON_wString::IsEmpty, &Word::text) ? std::nullopt : std::optional{measure(words, reader.rows(), row, size, dpi, rail)};
    }).run;
}

auto label_at(const Reader& reader, const View& view, std::uint32_t primitive, const rhino_label& label, const Run& run) -> std::optional<Candidate> {
    const double dpi = reader.evaluation().dpi;
    const ON_Xform placed = view.device * reader.placement().frame.sized;
    const ON_3dPoint at = place_of(reader, label.at);
    const ON_2dPoint origin{placed * at};
    const auto along = places_of(reader, label.along);
    const ON_2dVector direction = along.empty() ? ON_2dVector::ZeroVector : ON_2dPoint{placed * (at + along.front())} - origin;
    const double angle = direction.Length() > ON_ZERO_TOLERANCE ? std::remainder(std::atan2(-direction.y, direction.x), std::numbers::pi) : 0.0;
    ON_PolylineCurve path;
    double station{};
    const auto project = [&](const Track& rail) {
        const bool sampled = RhinoConvertCurveToPolyline(*rail.curve, 0, 0, ON_DEFAULT_ANGLE_TOLERANCE, 0.0, 0.0, 0.0, 0.0, 0.0, path, true, nullptr);
        std::ranges::for_each(path.m_pline, [&](ON_3dPoint& point) { point = ON_3dPoint{ON_2dPoint{placed * point}}; });
        path.m_pline.Clean(ON_ZERO_TOLERANCE);
        path.SetArcLengthParameterization(ON_ZERO_TOLERANCE);
        return sampled && path.IsValid() && path.GetClosestPoint(ON_3dPoint{origin}, &station);
    };
    const bool follows = label.rail.count != 0U && track_of(reader, label.rail.first).transform(project).value_or(false);
    const auto curved = [&](ON_2dVector shift) {
        const ON_Interval domain = path.Domain();
        const ON_2dVector inset = dpi * std::bit_cast<ON_2dVector>(style_of(reader, reader.row().style).inset);
        const auto position = [&](ON_2dPoint offset) {
            const double distance = station + shift.x + offset.x;
            const double parameter =
                path.IsClosed() ? domain.ParameterAt(domain.NormalizedParameterAt(distance) - std::floor(domain.NormalizedParameterAt(distance))) : std::clamp(distance, domain.Min(), domain.Max());
            const ON_2dVector tangent{path.TangentAt(parameter)};
            const ON_2dPoint point = ON_2dPoint{path.PointAt(parameter)} + (shift.y + offset.y) * ON_2dVector{tangent.y, -tangent.x};
            return Placed_glyph{.at = path.IsClosed() ? point : point + (distance - parameter) * tangent, .angle = std::atan2(-tangent.y, tangent.x)};
        };
        Anchor anchor{.at = origin};
        std::ranges::for_each(run.lines, [&](const Line& line) {
            ON_BoundingBox box;
            const auto sample = [&](ON_2dPoint point) {
                anchor.glyphs.push_back(position(point + line.origin));
                const double abscissa = point.x + line.origin.x;
                box.Set(ON_3dPoint{position(ON_2dPoint{abscissa, line.box.m_min.y}).at}, true);
                box.Set(ON_3dPoint{position(ON_2dPoint{abscissa, line.box.m_max.y}).at}, true);
            };
            const std::array origin_point{ON_2dPoint::Origin};
            std::ranges::for_each(line.positions.empty() ? std::span<const ON_2dPoint>{origin_point} : std::span<const ON_2dPoint>{line.positions}, sample);
            box.Set(ON_3dPoint{position(ON_2dPoint{line.box.m_max}).at}, true);
            box.Set(ON_3dPoint{position(ON_2dPoint{line.box.m_max.x, line.box.m_min.y}).at}, true);
            anchor.box.Union(box);
            const auto mark = [&] { anchor.fields.emplace_back(line.field.first, line.format, box); };
            line.field.count != 0U ? mark() : skip();
        });
        anchor.box.m_min -= ON_3dVector{inset};
        anchor.box.m_max += ON_3dVector{inset};
        return anchor;
    };
    const auto placed_at = [&](const rhino_label_place& place) {
        const ON_2dVector shift = (dpi * std::bit_cast<ON_2dVector>(place.offset)) + alignment_of(run.min, run.max, place);
        return Option{.anchor = follows ? curved(shift) : anchor_of(run, ON_2dPoint{origin.x + shift.x, origin.y - shift.y}, angle, style_of(reader, reader.row().style), dpi), .cost = place.cost};
    };
    return ranked(reader,
        view,
        {.options = slice(reader.rows().label_places, label.places) | std::views::transform(placed_at) | std::ranges::to<std::vector>(),
            .origin = magic_enum::enum_flags_test(label.flags, rhino_label_flags_leads) ? std::optional{origin} : std::nullopt,
            .most = label.most,
            .primitive = primitive,
            .priority = label.priority,
            .claim = Claim::label});
}

auto add_labels(const Reader& reader, const View& view, std::uint32_t primitive) -> void {
    const std::uint32_t style = reader.row().style;
    const auto label = as<rhino_label>(reader.rows().primitives[primitive]);
    const double size = evaluate(reader, std::span{style_of(reader, style).states}[reader.placement().state].font_size);
    const std::optional<Run>& run = lettered(reader, reader.cache(primitive).text, label->readout, style, size, view, label->rail);
    reader.evaluation().candidates.append_range(run.and_then([&](const Run& written) { return label_at(reader, view, primitive, *label, written); }));
}

auto add_ticks(const Reader& reader, CRhinoDisplayPipeline& pipeline, const View& view, std::uint32_t primitive) -> void {
    pipeline.PushModelTransform(pipeline.ModelTransform() * reader.placement().frame.sized);
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
    const std::vector<Mark>& labels = marks_of(reader, primitive, view, pipeline).labels;
    reader.evaluation().candidates.append_range(
        std::views::zip_transform(
            [&](std::uint32_t index, const Mark& mark) { return ranked(reader, view, {.anchor = mark.anchor, .most = 14.0, .primitive = primitive, .run = index, .claim = Claim::tick}); },
            indices_of(labels),
            labels)
        | std::views::join);
}

auto grip_radius_of(const Reader& reader, Clock::time_point now) -> double { return 0.5 * look_of(reader, now).extent * reader.evaluation().dpi; }

auto add_handles(const Reader& reader, const View& view, Clock::time_point now) -> void {
    const double radius = grip_radius_of(reader, now);
    const ON_2dVector reach{radius, radius};
    const ON_Xform placed = view.device * reader.placement().frame.sized;
    reader.evaluation().candidates.append_range(primitives_of<rhino_place>(reader) | std::views::transform([&](std::uint32_t primitive) {
        const ON_2dPoint at{placed * place_of(reader, *as<rhino_place>(reader.rows().primitives[primitive]))};
        return ranked(reader, view, {.anchor = {.at = at, .box = ON_BoundingBox{at - reach, at + reach}}, .primitive = primitive, .claim = Claim::handle});
    }) | std::views::join);
}

// --- [READOUTS]

auto room_of(const View& view, double dpi) -> ON_BoundingBox {
    const double beside = 6.0 * dpi;
    const double above = 24.0 * dpi;
    const auto [left, right] = std::ranges::minmax({view.port.left, view.port.right});
    const auto [top, bottom] = std::ranges::minmax({view.port.top, view.port.bottom});
    return ON_BoundingBox{ON_3dPoint{left + beside, top + above, 0.0}, ON_3dPoint{right - beside, bottom - above, 0.0}};
}

auto clamped(const ON_Interval& room, double value, double otherwise) -> double { return room[0] <= room[1] ? std::clamp(value, room[0], room[1]) : otherwise; }

auto widest_margin_of(const Reader& reader, const View& view) -> std::optional<Margin> {
    const Rows& rows = reader.rows();
    auto margins = rows.rulers | std::views::filter([&](std::uint32_t ruler) { return rows.owners[ruler] == reader.part(); }) | std::views::transform([&](std::uint32_t ruler) {
        return margin_of(reader, ruler, view);
    }) | std::views::join;
    return std::ranges::fold_left(
        margins, std::optional<Margin>{}, [](const std::optional<Margin>& widest, const Margin& next) { return widest && widest->reach >= next.reach ? widest : std::optional{next}; });
}

auto options_around(const Reader& reader, ON_2dPoint origin, const ON_2dVector& half, double gap = 16.0) -> std::vector<Option> {
    const double dpi = reader.evaluation().dpi;
    const ON_2dVector pull = pull_of(reader);
    const ON_2dVector size = (1.0 / dpi) * half;
    constexpr std::array rings{0.0, 14.0, 32.0, 56.0};
    const auto around = [&](double ring) {
        const double beside = gap + ring + size.x;
        const double beyond = 12.0 + ring;
        const double level = size.y + (0.35 * beyond);
        const std::array centers{
            ON_2dVector{beside, -level},
            ON_2dVector{beside, level},
            ON_2dVector{beside + 6.0, 0.0},
            ON_2dVector{-beside, -level},
            ON_2dVector{-beside, level},
            ON_2dVector{-beside - 6.0, 0.0},
            ON_2dVector{0.0, -size.y - beyond - 8.0},
            ON_2dVector{0.0, size.y + beyond + 12.0}
        };
        return std::views::zip_transform(
                   [&, ring](std::size_t rank, const ON_2dVector& center) {
                       const double ahead = std::max(0.0, (center.UnitVector() * pull) - 0.35);
                       return Option{.anchor = {.at = origin + (dpi * center)}, .cost = (1.5 * static_cast<double>(rank)) + (ring * 0.5) + (14.0 * ahead)};
                   },
                   std::views::indices(centers.size()),
                   centers)
               | std::ranges::to<std::vector>();
    };
    return rings | std::views::transform(around) | std::views::join | std::ranges::to<std::vector>();
}

auto readout_of(const Reader& reader, const Run& run, const View& view) -> std::optional<Candidate> {
    const rhino_style& style = style_of(reader, reader.row().readout_style);
    const double dpi = reader.evaluation().dpi;
    const double clearance = style.gap * dpi;
    const ON_BoundingBox plate = anchor_of(run, ON_2dPoint::Origin, 0.0, style, dpi).box;
    const ON_2dVector half{0.5 * plate.Diagonal()};
    const ON_4iRect& port = view.port;
    const ON_BoundingBox drawn = screen_box_of(reader, view.device);
    const auto fixed = [](const ON_2dPoint& center) { return std::vector{Option{.anchor = {.at = center}}}; };
    const auto beside_ruler = [&](const Margin& margin) {
        const auto reach = [&plate](const ON_2dVector& direction) { return ON_PlaneEquation::CreateFromPointAndNormal(plate.Center(), direction).MaximumValueAt(plate); };
        const ON_2dVector along{margin.outward.y, -margin.outward.x};
        const ON_Interval room{margin.extent[0] + reach(along), margin.extent[1] - reach(along)};
        return fixed(margin.at + (along * clamped(room, 0.0, margin.extent.Mid())) + (margin.outward * (margin.reach + clearance + reach(margin.outward))));
    };
    const auto beyond_sector = [&](const rhino_sector& sector) {
        const ON_Plane plane = frame_at(reader, sector.plane, sector.origin);
        const ON_Xform placed = view.device * reader.placement().frame.sized;
        const double middle = 0.5 * (evaluate(reader, sector.from) + evaluate(reader, sector.to));
        const double outer = evaluate(reader, sector.outer);
        const ON_2dPoint rim{placed * plane.PointAt(outer * std::cos(middle), outer * std::sin(middle))};
        const ON_2dVector outward = (rim - ON_2dPoint{placed * plane.origin}).UnitVector();
        return outward.IsZero() ? std::nullopt : std::optional{fixed(ON_2dPoint{rim.x + (outward.x * (clearance + half.x)), rim.y + (outward.y * (clearance + half.y))})};
    };
    const auto beside_box = [&] {
        const ON_2dPoint origin{view.device * reader.placement().frame.origin};
        const ON_BoundingBox box = drawn.IsValid() ? drawn : ON_BoundingBox{origin, origin};
        const double right = box.m_max.x + clearance + half.x;
        return std::optional{fixed(ON_2dPoint{right + half.x <= std::max(port.left, port.right) ? right : box.m_min.x - clearance - half.x, box.Center().y})};
    };
    const auto around_grip = [&] {
        const auto& interaction = reader.list().interaction;
        const bool pointing = interaction.hovered == reader.part() && !interaction.held();
        const ON_2dPoint grip{view.device * reader.placement().frame.origin};
        const ON_2dPoint origin = pointing ? interaction.pointer.value_or(grip) : grip;
        return drag_of(reader.rows(), reader.part()) || reader.row().input.kind == rhino_input_kind_choose ? std::optional{options_around(reader, origin, half, style.gap)} : std::nullopt;
    };
    const auto within_port = [&](const Option& option) {
        const ON_BoundingBox room = room_of(view, dpi);
        const ON_2dPoint center{
            clamped(ON_Interval{room.m_min.x + half.x, room.m_max.x - half.x}, option.anchor.at.x, option.anchor.at.x),
            clamped(ON_Interval{room.m_min.y + half.y, room.m_max.y - half.y}, option.anchor.at.y, option.anchor.at.y)
        };
        return Option{.anchor = anchor_of(run, center - ON_2dVector{plate.Center()}, 0.0, style, dpi), .cost = option.cost};
    };
    return (drawn.IsValid() || reader.row().primitives.count == 0U
                ? widest_margin_of(reader, view).transform(beside_ruler).or_else([&] { return first_of<rhino_sector>(reader).and_then(beyond_sector); }).or_else(around_grip).or_else(beside_box)
                : std::nullopt)
        .and_then([&](const std::vector<Option>& options) {
            return ranked(reader,
                view,
                {.options = options | std::views::transform(within_port) | std::ranges::to<std::vector>(),
                    .priority = std::numeric_limits<decltype(Candidate::priority)>::max(),
                    .claim = Claim::readout});
        });
}

auto add_readout(const Reader& reader, const View& view, Clock::time_point now) -> void {
    const Look look = readout_look_of(reader, now);
    const bool revealed = style_of(reader, reader.row().readout_style).reveal == rhino_reveal_always || engaged(reader);
    const rhino_range readout = revealed && reader.placement().visible && look.opacity > 0.0 ? reader.row().readout : rhino_range{};
    const std::optional<Run>& run = lettered(reader, reader.evaluation().readouts[reader.part()], readout, reader.row().readout_style, look.font_size, view);
    reader.evaluation().candidates.append_range(run.and_then([&](const Run& written) { return readout_of(reader, written, view); }));
}

// --- [INSETS]

auto add_insets(const Reader& reader, const View& view, const ON_Xform& model, std::uint32_t primitive) -> void {
    const rhino_inset& inset = *as<rhino_inset>(reader.rows().primitives[primitive]);
    const double dpi = reader.evaluation().dpi;
    const double radius = evaluate(reader, inset.radius) * dpi;
    const double limit = evaluate(reader, inset.zoom);
    const auto edge = places_of(reader, inset.edge);
    const double minimum = evaluate(reader, inset.minimum);
    const ON_3dPoint center = place_of(reader, inset.center);
    const ON_2dVector half{radius, radius};
    const auto places = slice(reader.rows().label_places, inset.places);
    const auto positioned = [&](std::uint32_t copy) -> std::optional<Candidate> {
        const ON_Xform placed = view.device * model * reader.placement().frame.sized * copy_of(reader.placement(), copy);
        const ON_4dPoint point = placed * ON_4dPoint{center};
        const ON_2dPoint origin{ON_3dPoint{point}};
        const auto fit = [&] {
            const ON_4dPoint end = placed * ON_4dPoint{edge.front()};
            const double span = origin.DistanceTo(ON_2dPoint{ON_3dPoint{end}});
            return end.w > 0.0 && span > 0.0 ? std::min(limit, radius / (std::numbers::sqrt2 * span)) : 0.0;
        };
        const double zoom = edge.empty() ? limit : fit();
        const auto located = [&] {
            const auto stated = [&](const rhino_label_place& place) {
                const auto shift = dpi * std::bit_cast<ON_2dVector>(place.offset) + alignment_of(ON_2dPoint{-radius, -radius}, ON_2dPoint{radius, radius}, place);
                return Option{.anchor = {.at = ON_2dPoint{origin.x + shift.x, origin.y - shift.y}}, .cost = place.cost};
            };
            auto options = places.empty() ? options_around(reader, origin, half) : places | std::views::transform(stated) | std::ranges::to<std::vector>();
            const double clearance = style_of(reader, reader.row().style).pickbox_radius * dpi;
            std::ranges::for_each(options, [&](Option& option) {
                const ON_2dPoint at = option.anchor.at;
                option.anchor.box = ON_BoundingBox{at - half, at + half};
                const auto& pointer = reader.list().interaction.pointer;
                option.cost += places.empty() && pointer && pointer->DistanceTo(at) <= radius + clearance ? std::numeric_limits<double>::infinity() : 0.0;
            });
            return ranked(reader,
                view,
                {.options = std::move(options), .origin = origin, .zoom = zoom, .primitive = primitive, .run = copy, .priority = std::numeric_limits<std::int32_t>::max(), .claim = Claim::inset});
        };
        return center.IsValid() && point.w > 0.0 && origin.IsValid() && ON_IsValidPositiveNumber(zoom) && (edge.empty() || zoom >= minimum) ? located() : std::nullopt;
    };
    const bool viable = radius >= 1.0 && radius <= 0.5 * std::min(std::abs(view.port.Width()), std::abs(view.port.Height())) && ON_IsValidPositiveNumber(limit);
    reader.evaluation().candidates.append_range(std::views::indices(viable ? reader.placement().copies : 0U) | std::views::transform(positioned) | std::views::join);
}

auto collect(std::ranges::forward_range auto readers, CRhinoDisplayPipeline& pipeline, const View& view, Clock::time_point now) -> void {
    auto drawn = readers | std::views::filter(is_drawn);
    const auto every = [&drawn]<typename Shape>(std::type_identity<Shape>, const auto& add) {
        std::ranges::for_each(drawn, [&add](const Reader& reader) { std::ranges::for_each(primitives_of<Shape>(reader), [&](std::uint32_t primitive) { add(reader, primitive); }); });
    };
    every(std::type_identity<rhino_label>{}, [&](const Reader& reader, std::uint32_t primitive) { add_labels(reader, view, primitive); });
    every(std::type_identity<rhino_ruler>{}, [&](const Reader& reader, std::uint32_t primitive) { add_ticks(reader, pipeline, view, primitive); });
    std::ranges::for_each(drawn | std::views::filter([](const Reader& reader) static { return reader.row().readout.count != 0U; }), [&](const Reader& reader) { add_readout(reader, view, now); });
    std::ranges::for_each(drawn | std::views::filter(is_active), [&](const Reader& reader) { add_handles(reader, view, now); });
    every(std::type_identity<rhino_inset>{}, [&](const Reader& reader, std::uint32_t primitive) { add_insets(reader, view, pipeline.ModelTransform(), primitive); });
}

auto add_covers(const Reader& reader, const View& view) -> void {
    const double weight = style_of(reader, reader.row().style).cover;
    const ON_Xform placed = ON_Xform::DiagonalTransformation(1.0, 1.0, 0.0) * view.device * reader.placement().frame.sized;
    const auto cover = [&](Stroke& stroke) {
        reader.evaluation().covers.append_range(stroke.lines(stroke.curve->Domain()) | std::views::transform([&placed, weight](const ON_Line& line) {
            return Cover{.line = ON_Line{placed * line.from, placed * line.to}, .weight = weight};
        }) | std::views::filter([](const Cover& held) { return held.line.IsValid(); }));
    };
    const std::span<const std::uint32_t> strokes{reader.rows().facts[reader.part()].strokes};
    std::ranges::for_each(strokes.first(weight > 0.0 ? strokes.size() : 0UZ), [&](std::uint32_t primitive) { std::ranges::for_each(reader.cache(primitive).strokes, cover); });
}

auto unlabeled_frame_of(const Evaluation& held) noexcept -> std::optional<const Frame&> {
    return held.frame && held.labeled != held.refreshes ? std::optional<const Frame&>{*held.frame} : std::nullopt;
}

auto refresh_candidates(const List& list, Evaluation& held, CRhinoDisplayPipeline& pipeline, const Frame& frame) -> void {
    const auto readers = indices_of(list.rows->parts) | std::views::transform([&](std::uint32_t part) { return Reader{list, held, part}; });
    held.remember();
    held.covers.clear();
    collect(readers, pipeline, frame.view, frame.at);
    std::ranges::for_each(readers | std::views::filter(is_drawn), [&frame](const Reader& reader) { add_covers(reader, frame.view); });
    held.labeled = held.refreshes;
}

}

// --- [BOUNDS]

auto screen_box_of(const Reader& reader, const ON_Xform& device) -> ON_BoundingBox {
    const Placement& placement = reader.placement();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    const ON_Xform flat = ON_Xform::DiagonalTransformation(1.0, 1.0, 0.0) * device * placement.frame.sized;
    return std::ranges::fold_left(std::views::indices(placement.copies), ON_BoundingBox::EmptyBoundingBox, [&](const ON_BoundingBox& prior, std::uint32_t copy) {
        const ON_Xform transform = flat * copy_of(placement, copy);
        const auto seen = [&](std::uint32_t primitive) {
            const auto boxed = [&] {
                ON_BoundingBox box = bounds_of(reader, primitive);
                return box.IsValid() && box.Transform(transform) ? box : ON_BoundingBox::EmptyBoundingBox;
            };
            const auto image = as<rhino_image>(reader.rows().primitives[primitive]);
            return image ? image_box_of(reader, *image, transform) : boxed();
        };
        return std::ranges::fold_left(std::array{std::span{facts.points}, facts.strokes_on(copy)} | std::views::join | std::views::transform(seen), prior, united);
    });
}

// --- [PLACEMENT]

auto resolve_candidates(std::span<std::reference_wrapper<Candidate>> board, std::span<const Cover> covers, const View& view) -> void {
    constexpr double barred = 1.0e5;
    constexpr double settled = 14.0;

    struct Covered {
        std::span<const Cover> covers;
        ON_BoundingBox box;
        double cost;
    };

    struct Priced {
        double cost;
        std::uint32_t option;
    };

    const ON_BoundingBox room = room_of(view, view.dpi);
    ON_RTree taken;
    ON_RTree strokes;
    std::ranges::for_each(indices_of(covers), [&](std::uint32_t index) {
        const ON_BoundingBox box = covers[index].line.BoundingBox();
        strokes.Insert2d(box.m_min, box.m_max, static_cast<int>(index));
    });
    const auto clear = [&taken](const ON_BoundingBox& box) {
        bool met = false;
        taken.Search2d(
            box.m_min,
            box.m_max,
            [](void* context, ON__INT_PTR) {
                *static_cast<bool*>(context) = true;
                return false;
            },
            &met);
        return !met;
    };
    const auto covered = [&](const ON_BoundingBox& box) {
        Covered sum{.covers = covers, .box = box, .cost = 0.0};
        strokes.Search2d(
            box.m_min,
            box.m_max,
            [](void* context, ON__INT_PTR id) {
                Covered& held = *static_cast<Covered*>(context);
                const Cover& cover = held.covers[static_cast<std::size_t>(id)];
                double from = 0.0;
                double to = 0.0;
                const bool met = held.box.Intersection(cover.line, &from, &to);
                held.cost += met ? cover.weight * cover.line.Length() * std::fabs(std::clamp(to, 0.0, 1.0) - std::clamp(from, 0.0, 1.0)) : 0.0;
                return true;
            },
            &sum);
        return sum.cost / view.dpi;
    };
    const auto price = [&](const ON_BoundingBox& box) { return (clear(box) && room.Includes(box) ? 0.0 : barred) + covered(box); };
    const auto cheapest = [&](const Candidate& candidate) {
        return std::ranges::min(indices_of(candidate.options) | std::views::transform([&](std::uint32_t index) {
            const Option& option = candidate.options[index];
            return Priced{.cost = option.cost + price(option.anchor.box) - (candidate.chosen == index ? settled : 0.0), .option = index};
        }),
            {},
            &Priced::cost);
    };
    const auto place = [&](Candidate& candidate) {
        const bool stands = candidate.stands;
        const auto choose = [&] {
            const Priced best = cheapest(candidate);
            candidate.anchor = candidate.options[best.option].anchor;
            candidate.chosen = best.option;
            return best.cost;
        };
        const double cost = candidate.options.empty() ? (stands ? 0.0 : price(candidate.anchor.box)) : choose();
        const bool takes = stands || cost <= std::min(candidate.most, 0.5 * barred);
        candidate.verdict = takes && taken.Insert2d(candidate.anchor.box.m_min, candidate.anchor.box.m_max, 0) ? Verdict::accepted : Verdict::refused;
    };
    std::ranges::stable_sort(board, {}, [](const Candidate& candidate) {
        return std::tuple{candidate.claim != Claim::handle, !candidate.stands, -std::int64_t{candidate.priority}, candidate.depth, candidate.part, candidate.primitive, candidate.run};
    });
    std::ranges::for_each(board, place);
}

auto declutter(const Scene& state, List& drawing, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void {
    const auto viewport = unlabeled_frame_of(evaluation) ? values::borrowed(pipeline.GetRhinoVP()) : std::nullopt;
    std::ranges::for_each(viewport, [&](const CRhinoViewport& view) {
        const auto shown = [&](const List& list) {
            return &list != &drawing && !magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden) && hosted(state, list.handle, view, &Host::shows);
        };
        std::vector<std::reference_wrapper<Candidate>> board;
        std::vector<Cover> covers;
        const auto insert = [&](const List& list, Evaluation& held) {
            std::ranges::for_each(unlabeled_frame_of(held), [&](const Frame& frame) { refresh_candidates(list, held, pipeline, frame); });
            board.append_range(held.candidates);
            covers.append_range(held.covers);
        };
        auto neighbors = state.lists.entries() | std::views::values | std::views::transform([](const auto& list) static -> List& { return *list; }) | std::views::filter(shown);
        const auto at = evaluation.frame->at;
        insert(drawing, evaluation);
        std::ranges::for_each(neighbors, [&](List& list) { std::ranges::for_each(prepare_frame(list, pipeline, at), std::bind_front(insert, std::cref(list))); });
        resolve_candidates(board, covers, evaluation.frame->view);
    });
}

auto draw_labels(const List_snapshot& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, viewport::Displays& drawings, const Selection& selection, Clock::time_point now) -> void {
    const auto together = [](const Candidate& left, const Candidate& right) static { return left.part == right.part && left.primitive == right.primitive; };
    const auto selected = [&, parts = parts_of(list, selection)](
                              std::span<const Candidate> alike) { return contains(parts, alike.front().part) && is_selected(Reader{list, evaluation, alike.front().part}, selection); };
    const auto drawn = [&](Claim claim) {
        return std::ranges::equal_range(std::span<const Candidate>{evaluation.candidates}, claim, {}, &Candidate::claim) | std::views::chunk_by(together) | std::views::filter(selected);
    };
    const auto visible_candidates = std::views::filter([](const Candidate& candidate) static { return candidate.verdict == Verdict::accepted; });
    std::ranges::for_each(drawn(Claim::tick), [&](std::span<const Candidate> ticks) {
        const Candidate& first = ticks.front();
        const Reader reader{list, evaluation, first.part};
        const Marks& marks = reader.cache(first.primitive).marks;
        const Look look = look_with(reader, as<rhino_ruler>(reader.rows().primitives[first.primitive])->label_style, reader.placement().state, now);
        std::ranges::for_each(ticks | visible_candidates | std::views::filter([&marks](const Candidate& tick) { return tick.run < marks.labels.size(); }), [&](const Candidate& tick) {
            const Mark& mark = marks.labels[tick.run];
            label(pipeline, *marks.majors->graduations[mark.graduation][mark.major].run, tick.anchor, fade(look, mark.fade), false, drawings);
        });
    });
    std::ranges::for_each(drawn(Claim::readout) | std::views::join | visible_candidates, [&](const Candidate& candidate) {
        const Look look = readout_look_of(Reader{list, evaluation, candidate.part}, now);
        label(pipeline, *evaluation.readouts[candidate.part]->run, candidate.anchor, look, list.interaction.focused == candidate.part, drawings);
    });
}

}
