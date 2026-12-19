#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/lettering.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

template <typename Alignment>
struct Share {
    Alignment alignment;
    std::array<std::size_t, 2> between;
};

struct Flat_rail {
    ON_PolylineCurve path;
    double station;

    auto lifted_at(double abscissa) const {
        const ON_Interval domain = path.Domain();
        const double distance = station + abscissa;
        const double fraction = domain.NormalizedParameterAt(distance);
        const bool closed = path.IsClosed();
        const double parameter = closed ? domain.ParameterAt(fraction - std::floor(fraction)) : std::clamp(distance, domain.Min(), domain.Max());
        const ON_2dVector tangent{path.TangentAt(parameter)};
        const ON_2dPoint base = ON_2dPoint{path.PointAt(parameter)} + ((closed ? 0.0 : distance - parameter) * tangent);
        return
            [base, normal = ON_2dVector{tangent.y, -tangent.x}, angle = std::atan2(-tangent.y, tangent.x)](double ordinate) { return Placed_glyph{.at = base + (ordinate * normal), .angle = angle}; };
    }

    auto anchor_of(const Run& run, const ON_2dPoint& origin, const ON_2dVector& shift, const ON_2dVector& inset) const -> Anchor {
        Anchor anchor{.at = origin};
        std::ranges::for_each(run.lines, [&](const Line& line) {
            ON_BoundingBox box;
            const auto span = [&](const auto& lifted) {
                std::ranges::for_each(std::array{line.box.m_min.y, line.box.m_max.y}, [&](double ordinate) { box.Set(ON_3dPoint{lifted(shift.y + ordinate).at}, true); });
            };
            const auto letter = [&](const ON_2dPoint& point) {
                const auto lifted = lifted_at(shift.x + point.x + line.origin.x);
                anchor.glyphs.push_back(lifted(shift.y + point.y + line.origin.y));
                span(lifted);
            };
            const std::array fallback{ON_2dPoint::Origin};
            std::ranges::for_each(line.positions.empty() ? std::span<const ON_2dPoint>{fallback} : std::span{line.positions}, letter);
            span(lifted_at(shift.x + line.box.m_max.x));
            anchor.box.Union(box);
            anchor.fields.append_range(line.field.count != 0U ? std::optional{Field{.component = line.field.first, .format = line.format, .box = box, .accelerator = line.accelerator}} : std::nullopt);
        });
        anchor.box.m_min -= ON_3dVector{inset};
        anchor.box.m_max += ON_3dVector{inset};
        return anchor;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARTS]

template <typename Shape>
auto primitives_of(const Reader& reader) {
    return indices_of(reader.row().primitives) | std::views::filter([&rows = reader.rows().primitives](std::uint32_t primitive) { return is_shape<Shape>(rows[primitive]); });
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

auto ranked(const Reader& reader, const View& view, const ON_3dPoint& at, Candidate candidate) -> std::optional<Candidate> {
    candidate.stands = candidate.claim == Claim::handle || (candidate.claim == Claim::readout && is_active(reader)) || (candidate.claim == Claim::inset && candidate.options.size() == 1U);
    candidate.part = reader.part();
    candidate.depth = -(view.projection.camera * at).z;
    const auto& kept = reader.evaluation().chosen;
    const auto found = candidate.options.empty() ? kept.end() : kept.find(candidate_key_of(candidate));
    candidate.chosen = found == kept.end() ? std::nullopt : std::optional{found->second};
    const Anchor& anchor = candidate.options.empty() ? candidate.anchor : candidate.options.front().anchor;
    return anchor.box.IsValid() && std::isfinite(candidate.depth) ? std::optional{std::move(candidate)} : std::nullopt;
}

constexpr auto horizontal_shares = std::to_array<Share<ON::TextHorizontalAlignment>>(
    {{.alignment = ON::TextHorizontalAlignment::Left, .between = {0U, 0U}},
        {.alignment = ON::TextHorizontalAlignment::Center, .between = {0U, 1U}},
        {.alignment = ON::TextHorizontalAlignment::Right, .between = {1U, 1U}},
        {.alignment = ON::TextHorizontalAlignment::Auto, .between = {0U, 0U}},
        {.alignment = ON::TextHorizontalAlignment::Justify, .between = {0U, 0U}}});
static_assert(indexed(horizontal_shares, &Share<ON::TextHorizontalAlignment>::alignment));

constexpr auto vertical_shares = std::to_array<Share<ON::TextVerticalAlignment>>(
    {{.alignment = ON::TextVerticalAlignment::Top, .between = {3U, 3U}},
        {.alignment = ON::TextVerticalAlignment::MiddleOfTop, .between = {2U, 3U}},
        {.alignment = ON::TextVerticalAlignment::BottomOfTop, .between = {2U, 2U}},
        {.alignment = ON::TextVerticalAlignment::Middle, .between = {0U, 1U}},
        {.alignment = ON::TextVerticalAlignment::MiddleOfBottom, .between = {4U, 5U}},
        {.alignment = ON::TextVerticalAlignment::Bottom, .between = {4U, 4U}},
        {.alignment = ON::TextVerticalAlignment::BottomOfBoundingBox, .between = {0U, 0U}}});
static_assert(indexed(vertical_shares, &Share<ON::TextVerticalAlignment>::alignment));

auto alignment_of(const std::array<double, 2>& across, const std::array<double, 6>& heights, const rhino_label_place& place) -> ON_2dVector {
    const auto shift = [](const auto& share, const auto& references) static { return -std::midpoint(references[share.between.front()], references[share.between.back()]); };
    return ON_2dVector{shift(horizontal_shares[place.horizontal], across), shift(vertical_shares[place.vertical], heights)};
}

auto lettered(const Reader& reader, std::optional<Text>& held, rhino_range readout, std::uint32_t style, double size, const View& view, bool railed = false) -> const std::optional<Run>& {
    const double dpi = reader.evaluation().dpi;
    const rhino_style& row = style_of(reader, style);
    const Text_key key{.lettering = lettering_of(reader), .values = readout_digest_of(reader, readout), .sizes = {size, dpi}, .font = font_of(row, reader.placement().state)};
    return current(held, key, [&](const Text_key& authored) {
        const std::vector<Word> words = readout_words_of(reader, readout, authored.font, view.document);
        return std::ranges::all_of(words, &ON_wString::IsEmpty, &Word::text) ? std::nullopt : std::optional{measure(words, reader.rows(), row, size, dpi, railed)};
    }).run;
}

auto flat_rail_of(const Track& rail, const ON_Xform& placed, const ON_2dPoint& origin) -> std::optional<Flat_rail> {
    Flat_rail flat{};
    ON_Polyline& points = flat.path.m_pline;
    const bool sampled = RhinoConvertCurveToPolyline(*rail.curve, 0, 0, ON_DEFAULT_ANGLE_TOLERANCE, 0.0, 0.0, 0.0, 0.0, 0.0, flat.path, true, nullptr);
    const auto flattened = [&] {
        std::ranges::transform(points, std::ranges::begin(points), [&placed](const ON_3dPoint& point) {
            return screen_point(placed, point).transform([](const ON_2dPoint& held) static { return ON_3dPoint{held}; }).value_or(ON_3dPoint::UnsetPoint);
        });
        points.Clean(ON_ZERO_TOLERANCE);
        return points.IsValid();
    };
    const auto measured = [&] {
        flat.path.SetArcLengthParameterization(ON_ZERO_TOLERANCE);
        return flat.path.IsValid() && flat.path.GetClosestPoint(ON_3dPoint{origin}, &flat.station);
    };
    return sampled && points.SegmentCount() > 0 && flattened() && measured() ? std::optional{std::move(flat)} : std::nullopt;
}

auto label_of(const Reader& reader, const View& view, std::uint32_t primitive, const rhino_label& label) -> std::optional<Candidate> {
    const double dpi = reader.evaluation().dpi;
    const rhino_style& style = style_of(reader, reader.row().style);
    const ON_Xform placed = view.device * reader.placement().frame.sized;
    const ON_3dPoint at = place_of(reader, label.at);
    const auto place = [&](const Run& run, const ON_2dPoint& origin) {
        const auto along = places_of(reader, label.along);
        const ON_2dVector direction =
            along.empty() ? ON_2dVector::ZeroVector : screen_point(placed, at + along.front()).transform([&origin](const ON_2dPoint& end) { return end - origin; }).value_or(ON_2dVector::ZeroVector);
        const double angle = direction.Length() > ON_ZERO_TOLERANCE ? std::remainder(std::atan2(-direction.y, direction.x), std::numbers::pi) : 0.0;
        auto rows = run.lines | std::views::chunk_by([](const Line& left, const Line& right) static { return equal(left.origin.y, right.origin.y); });
        const auto band = [](const auto& row) static {
            return std::array{row.front().origin.y, std::ranges::max(row | std::views::transform([](const Line& line) static { return line.box.m_max.y; }))};
        };
        const auto [first_base, first_top] = band(rows.front());
        const auto [last_base, last_top] = band(rows.back());
        const std::array heights{run.min.y, run.max.y, first_base, first_top, last_base, last_top};
        const auto rail = label.rail.count != 0U ? track_of(reader, label.rail.first).and_then([&](const Track& track) { return flat_rail_of(track, placed, origin); }) : std::nullopt;
        const auto option_at = [&](const rhino_label_place& stated) {
            const ON_2dVector shift = (dpi * std::bit_cast<ON_2dVector>(stated.offset)) + alignment_of({run.min.x, run.max.x}, heights, stated);
            return Option{
                .anchor = rail ? rail->anchor_of(run, origin, shift, dpi * std::bit_cast<ON_2dVector>(style.inset)) : anchor_of(run, shifted(origin, angle, shift), angle, style, dpi),
                .cost = stated.cost
            };
        };
        return ranked(reader,
            view,
            reader.placement().frame.sized * at,
            {.options = slice(reader.rows().label_places, label.places) | std::views::transform(option_at) | std::ranges::to<std::vector>(),
                .origin = magic_enum::enum_flags_test(label.flags, rhino_label_flags_leads) ? std::optional{origin} : std::nullopt,
                .most = label.most,
                .primitive = primitive,
                .priority = label.priority,
                .claim = Claim::label});
    };
    const double size = evaluate(reader, std::span{style.states}[reader.placement().state].font_size);
    const std::optional<Run>& written = lettered(reader, reader.cache(primitive).text, label.readout, reader.row().style, size, view, label.rail.count != 0U);
    return written && !written->lines.empty() ? screen_point(placed, at).and_then([&](const ON_2dPoint& origin) { return place(*written, origin); }) : std::nullopt;
}

auto ticks_of(const Reader& reader, CRhinoDisplayPipeline& pipeline, const View& drawn, const View& view, std::uint32_t primitive) {
    pipeline.PushModelTransform(pipeline.ModelTransform() * reader.placement().frame.sized);
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
    const std::vector<Mark>& labels = marks_of(reader, primitive, drawn, pipeline).labels;
    return std::views::zip_transform(
               [&reader, &view, primitive](std::uint32_t index, const Mark& mark) {
                   return ranked(reader, view, reader.placement().frame.origin, {.anchor = mark.anchor, .most = 14.0, .primitive = primitive, .run = index, .claim = Claim::tick});
               },
               indices_of(labels),
               labels)
           | std::views::join;
}

auto handles_of(const Reader& reader, const View& view, Clock::time_point now) {
    const double radius = 0.5 * look_of(reader, now).extent * reader.evaluation().dpi;
    const ON_2dVector reach{radius, radius};
    return reader.rows().facts[reader.part()].points | std::views::transform([&reader, &view, reach](std::uint32_t primitive) {
        const ON_3dPoint local = place_of(reader, *as<rhino_place>(reader.rows().primitives[primitive]));
        return std::views::indices(reader.placement().copies) | std::views::transform([&reader, &view, reach, local, primitive](std::uint32_t copy) {
            const ON_3dPoint point = reader.placement().frame.sized * (copy_of(reader.placement(), copy) * local);
            return screen_point(view.device, point).and_then([&](const ON_2dPoint& at) {
                return ranked(reader, view, point, {.anchor = {.at = at, .box = ON_BoundingBox{at - reach, at + reach}}, .primitive = primitive, .run = copy, .claim = Claim::handle});
            });
        }) | std::views::join;
    }) | std::views::join;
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

auto options_around(const Reader& reader, const View& view, ON_2dPoint origin, const ON_2dVector& half, const rhino_style& style) -> std::vector<Option> {
    const double dpi = view.dpi;
    const ON_2dVector pull = pull_of(reader);
    const double gap = std::max(style.gap, style.pickbox_radius) * dpi;
    const double pitch = std::max({dpi, gap, half.y});
    const double extent = std::hypot(view.port.Width(), view.port.Height());
    const auto rings =
        std::views::iota(0) | std::views::transform([pitch](int step) { return std::ldexp(pitch, step) - pitch; }) | std::views::take_while([extent](double ring) { return ring <= extent; });
    const auto around = [&](double ring) {
        const double x = half.x + gap + ring;
        const double y = half.y + gap + ring;
        const std::array centers{ON_2dVector{x, -y}, ON_2dVector{x, y}, ON_2dVector{x, 0.0}, ON_2dVector{-x, -y}, ON_2dVector{-x, y}, ON_2dVector{-x, 0.0}, ON_2dVector{0.0, -y}, ON_2dVector{0.0, y}};
        return std::views::indices(centers.size()) | std::views::transform([&, ring, centers](std::size_t rank) {
            const ON_2dVector& center = centers[rank];
            const double ahead = std::max(0.0, center.UnitVector() * pull);
            return Option{.anchor = {.at = origin + center}, .cost = static_cast<double>(rank) + (ring + pitch * ahead) / dpi};
        });
    };
    return rings | std::views::transform(around) | std::views::join | std::ranges::to<std::vector>();
}

auto readout_beside(const Reader& reader, const Run& run, const View& view) -> std::optional<Candidate> {
    const rhino_style& style = style_of(reader, reader.row().readout_style);
    const double dpi = reader.evaluation().dpi;
    const double clearance = style.gap * dpi;
    const ON_BoundingBox plate = plate_of(run, style, dpi);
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
        const double middle = std::midpoint(evaluate(reader, sector.from), evaluate(reader, sector.to));
        const double outer = evaluate(reader, sector.outer);
        return screen_point(placed, plane.PointAt(outer * std::cos(middle), outer * std::sin(middle))).and_then([&](const ON_2dPoint& rim) {
            return screen_point(placed, plane.origin).and_then([&](const ON_2dPoint& center) {
                const ON_2dVector outward = (rim - center).UnitVector();
                return outward.IsZero() ? std::nullopt : std::optional{fixed(ON_2dPoint{rim.x + (outward.x * (clearance + half.x)), rim.y + (outward.y * (clearance + half.y))})};
            });
        });
    };
    const auto beside_box = [&] {
        const auto place = [&](const ON_BoundingBox& box) {
            const double right = box.m_max.x + clearance + half.x;
            return fixed(ON_2dPoint{right + half.x <= std::max(port.left, port.right) ? right : box.m_min.x - clearance - half.x, box.Center().y});
        };
        return (drawn.IsValid() ? std::optional{drawn} : screen_point(view.device, reader.placement().frame.origin).transform([](const ON_2dPoint& origin) static {
            return ON_BoundingBox{origin, origin};
        })).transform(place);
    };
    const auto around_grip = [&] -> std::optional<std::vector<Option>> {
        const auto& interaction = reader.list().interaction;
        const bool pointing = interaction.hovered == reader.part() && !interaction.held();
        const bool gripped = drag_of(reader.rows(), reader.part()) || reader.row().input.kind == rhino_input_kind_choose;
        const auto place = [&] {
            return (pointing ? reader.pointer() : std::nullopt).or_else([&] { return screen_point(view.device, reader.placement().frame.origin); }).transform([&](const ON_2dPoint& at) {
                return options_around(reader, view, at, half, style);
            });
        };
        return gripped ? place() : std::nullopt;
    };
    const ON_BoundingBox room = room_of(view, dpi);
    const auto within_port = [&](const Option& option) {
        const ON_2dPoint center{
            clamped(ON_Interval{room.m_min.x + half.x, room.m_max.x - half.x}, option.anchor.at.x, option.anchor.at.x),
            clamped(ON_Interval{room.m_min.y + half.y, room.m_max.y - half.y}, option.anchor.at.y, option.anchor.at.y)
        };
        return Option{.anchor = anchor_of(run, shifted(center, 0.0, -ON_2dVector{plate.Center()}), 0.0, style, dpi), .cost = option.cost};
    };
    return (drawn.IsValid() || reader.row().primitives.count == 0U
                ? std::ranges::fold_left(primitives_of<rhino_ruler>(reader) | std::views::transform([&](std::uint32_t ruler) { return margin_of(reader, ruler, view); }) | std::views::join,
                      std::optional<Margin>{},
                      [](const std::optional<Margin>& widest, const Margin& next) { return widest && widest->reach >= next.reach ? widest : std::optional{next}; })
                      .transform(beside_ruler)
                      .or_else([&] {
                          auto sectors = primitives_of<rhino_sector>(reader);
                          return (sectors.empty() ? std::nullopt : as<rhino_sector>(reader.rows().primitives[sectors.front()])).and_then(beyond_sector);
                      })
                      .or_else(around_grip)
                      .or_else(beside_box)
                : std::nullopt)
        .and_then([&](std::vector<Option> options) {
            std::ranges::transform(options, options.begin(), within_port);
            return ranked(
                reader, view, reader.placement().frame.origin, {.options = std::move(options), .priority = std::numeric_limits<decltype(Candidate::priority)>::max(), .claim = Claim::readout});
        });
}

auto readout_of(const Reader& reader, const View& view, Clock::time_point now) -> std::optional<Candidate> {
    const Look look = readout_look_of(reader, now);
    const rhino_range readout = reader.placement().visible && look.opacity > 0.0 ? reader.row().readout : rhino_range{};
    const std::optional<Run>& written = lettered(reader, reader.evaluation().readouts[reader.part()], readout, reader.row().readout_style, look.font_size, view);
    return written.and_then([&](const Run& run) { return readout_beside(reader, run, view); });
}

// --- [INSETS]

auto insets_of(const Reader& reader, const View& view, std::uint32_t primitive, const rhino_inset& inset) -> std::vector<Candidate> {
    const double dpi = reader.evaluation().dpi;
    const double radius = evaluate(reader, inset.radius) * dpi;
    const double limit = evaluate(reader, inset.zoom);
    const auto edge = places_of(reader, inset.edge);
    const double minimum = evaluate(reader, inset.minimum);
    const ON_3dPoint center = place_of(reader, inset.center);
    const ON_3dPoint anchor = inset_anchor(reader, inset);
    const ON_2dVector half{radius, radius};
    const auto places = slice(reader.rows().label_places, inset.places);
    const auto positioned = [&](std::uint32_t copy) -> std::optional<Candidate> {
        const ON_Xform model = reader.placement().frame.sized * copy_of(reader.placement(), copy);
        const ON_Xform placed = view.device * model;
        return screen_point(placed, anchor).and_then([&](const ON_2dPoint& origin) -> std::optional<Candidate> {
            const auto fit = [&] {
                return screen_point(placed, center)
                    .and_then([&](const ON_2dPoint& sample) {
                        return screen_point(placed, edge.front()).transform([&](const ON_2dPoint& end) {
                            const double span = sample.DistanceTo(end);
                            return span > 0.0 ? std::min(limit, radius / (std::numbers::sqrt2 * span)) : limit;
                        });
                    })
                    .value_or(0.0);
            };
            const double zoom = edge.empty() ? limit : fit();
            const auto located = [&] {
                const auto stated = [&](const rhino_label_place& place) {
                    const auto shift = dpi * std::bit_cast<ON_2dVector>(place.offset) + alignment_of({-radius, radius}, {-radius, radius, -radius, radius, -radius, radius}, place);
                    return Option{.anchor = {.at = ON_2dPoint{origin.x + shift.x, origin.y - shift.y}}, .cost = place.cost};
                };
                const rhino_style& style = style_of(reader, reader.row().style);
                auto options = places.empty() ? options_around(reader, view, origin, half, style) : places | std::views::transform(stated) | std::ranges::to<std::vector>();
                const double clearance = style.pickbox_radius * dpi;
                const auto pointer = reader.pointer();
                std::ranges::for_each(options, [&](Option& option) {
                    const ON_2dPoint at = option.anchor.at;
                    option.anchor.box = ON_BoundingBox{at - half, at + half};
                    option.cost += places.empty() && pointer && pointer->DistanceTo(at) <= radius + clearance ? std::numeric_limits<double>::infinity() : 0.0;
                });
                return ranked(reader,
                    view,
                    model * anchor,
                    {.options = std::move(options), .origin = origin, .zoom = zoom, .primitive = primitive, .run = copy, .priority = std::numeric_limits<std::int32_t>::max(), .claim = Claim::inset});
            };
            return ON_IsValidPositiveNumber(zoom) && (edge.empty() || zoom >= minimum) ? located() : std::nullopt;
        });
    };
    const bool viable = radius >= 1.0 && radius <= 0.5 * std::min(std::abs(view.port.Width()), std::abs(view.port.Height())) && ON_IsValidPositiveNumber(limit);
    return std::views::indices(viable ? reader.placement().copies : 0U) | std::views::transform(positioned) | std::views::join | std::views::as_rvalue | std::ranges::to<std::vector>();
}

auto collect_covers(const Reader& reader, const View& view) -> void {
    const Placement& placement = reader.placement();
    const double weight = style_of(reader, reader.row().style).cover;
    std::ranges::for_each(std::views::indices(weight > 0.0 ? placement.copies : 0U), [&](std::uint32_t copy) {
        const ON_Xform placed = view.device * placement.frame.sized * copy_of(placement, copy);
        const auto cover = [&](const ON_Line& line) {
            return screen_line(placed, line).and_then(valid<ON_Line>).transform([weight](const ON_Line& segment) { return Cover{.line = segment, .weight = weight}; });
        };
        std::ranges::for_each(
            reader.rows().facts[reader.part()].strokes_on(copy) | std::views::transform([&reader](std::uint32_t primitive) -> auto& { return reader.cache(primitive).strokes; }) | std::views::join,
            [&](Stroke& stroke) { reader.evaluation().covers.append_range(stroke.lines(stroke.curve->Domain()) | std::views::transform(cover) | std::views::join); });
    });
}

auto unlabeled_frame_of(const Evaluation& held, const ON_Xform& model) -> std::optional<const Frame&> {
    return held.frame && held.labeled != Label_key{.refreshes = held.refreshes, .model = model} ? std::optional<const Frame&>{*held.frame} : std::nullopt;
}

auto refresh_candidates(const List& list, Evaluation& held, CRhinoDisplayPipeline& pipeline, const Frame& frame) -> void {
    const ON_Xform model = pipeline.ModelTransform();
    const View view = view_in(frame.view, model);
    auto drawn = indices_of(list.rows->parts) | std::views::transform([&](std::uint32_t part) { return Reader{list, held, part}; }) | std::views::filter(is_drawn);
    const auto collect = [&]<typename Shape>(std::type_identity<Shape>, const auto& candidates_of) {
        std::ranges::for_each(drawn, [&](const Reader& reader) {
            std::ranges::for_each(primitives_of<Shape>(reader),
                [&](std::uint32_t primitive) { held.candidates.append_range(candidates_of(reader, primitive, *as<Shape>(list.rows->primitives[primitive])) | std::views::as_rvalue); });
        });
    };
    held.remember();
    held.covers.clear();
    collect(std::type_identity<rhino_label>{}, [&](const Reader& reader, std::uint32_t primitive, const rhino_label& label) { return label_of(reader, view, primitive, label); });
    collect(std::type_identity<rhino_ruler>{}, [&](const Reader& reader, std::uint32_t primitive, const rhino_ruler&) { return ticks_of(reader, pipeline, frame.view, view, primitive); });
    std::ranges::for_each(drawn | std::views::filter([](const Reader& reader) static { return reader.row().readout.count != 0U; }),
        [&](const Reader& reader) { held.candidates.append_range(readout_of(reader, view, frame.at) | std::views::as_rvalue); });
    std::ranges::for_each(drawn | std::views::filter(is_active), [&](const Reader& reader) { held.candidates.append_range(handles_of(reader, view, frame.at) | std::views::as_rvalue); });
    collect(std::type_identity<rhino_inset>{}, [&](const Reader& reader, std::uint32_t primitive, const rhino_inset& inset) { return insets_of(reader, view, primitive, inset); });
    std::ranges::for_each(drawn, [&](const Reader& reader) { collect_covers(reader, view); });
    held.labeled = Label_key{.refreshes = held.refreshes, .model = model};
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
                const ON_BoundingBox box = bounds_of(reader, primitive);
                std::array<ON_3dPoint, 8> corners{};
                return box.IsValid() && box.GetCorners(corners.data())
                           ? std::ranges::fold_left(corners | std::views::transform([&transform](const ON_3dPoint& corner) { return screen_point(transform, corner); }) | std::views::join,
                                 ON_BoundingBox::EmptyBoundingBox,
                                 [](const ON_BoundingBox& held, const ON_2dPoint& at) static { return united(held, ON_BoundingBox{ON_3dPoint{at}, ON_3dPoint{at}}); })
                           : ON_BoundingBox::EmptyBoundingBox;
            };
            const auto image = as<rhino_image>(reader.rows().primitives[primitive]);
            return image ? image_box_of(reader, *image, transform) : boxed();
        };
        return std::ranges::fold_left(facts.primitives_on(copy) | std::views::transform(seen), prior, united);
    });
}

// --- [PLACEMENT]

auto resolve_candidates(std::span<std::reference_wrapper<Candidate>> board, std::span<const Cover> covers, const View& view) -> void {
    constexpr double settled = 14.0;

    struct Priced {
        double cost;
        std::uint32_t option;
        bool blocked;
    };

    const ON_BoundingBox room = room_of(view, view.dpi);
    ON_RTree taken;
    ON_RTree strokes;
    std::ranges::for_each(indices_of(covers), [&](std::uint32_t index) {
        const ON_BoundingBox box = covers[index].line.BoundingBox();
        strokes.Insert2d(box.m_min, box.m_max, static_cast<int>(index));
    });
    const auto search = [](const ON_RTree& tree, const ON_BoundingBox& box, auto visit) static {
        tree.Search2d(box.m_min, box.m_max, [](void* context, ON__INT_PTR id) { return std::invoke(*static_cast<decltype(visit)*>(context), static_cast<std::size_t>(id)); }, &visit);
    };
    const auto clear = [&](const ON_BoundingBox& box) {
        bool met = false;
        search(taken, box, [&met](std::size_t) {
            met = true;
            return false;
        });
        return !met;
    };
    const auto covered = [&](const ON_BoundingBox& box) {
        double cost = 0.0;
        search(strokes, box, [&](std::size_t index) {
            const Cover& cover = covers[index];
            double from = 0.0;
            double to = 0.0;
            ON_3dPoint point;
            const bool met = box.GetClosestPoint(cover.line, point, &from, &to) == 3;
            cost += met ? cover.weight * cover.line.Length() * (to - from) : 0.0;
            return true;
        });
        return cost / view.dpi;
    };
    const auto blocked = [&](const ON_BoundingBox& box) { return !room.Includes(box) || !clear(box); };
    const auto place = [&](Candidate& candidate) {
        const auto price = [&](std::uint32_t index) {
            const Option& option = candidate.options[index];
            return Priced{.cost = option.cost + covered(option.anchor.box), .option = index, .blocked = blocked(option.anchor.box)};
        };
        const auto affordable = [&](double cost) { return std::isfinite(cost) && cost <= candidate.most; };
        const auto choose = [&] {
            const Priced best = std::ranges::min(indices_of(candidate.options) | std::views::transform(price), {}, [&](const Priced& option) {
                return std::tuple{option.blocked, !candidate.stands && !affordable(option.cost), option.cost - (candidate.chosen == option.option ? settled : 0.0)};
            });
            candidate.anchor = candidate.options[best.option].anchor;
            candidate.chosen = best.option;
            return candidate.stands || (!best.blocked && affordable(best.cost));
        };
        const bool takes = candidate.options.empty() ? candidate.stands || (!blocked(candidate.anchor.box) && affordable(covered(candidate.anchor.box))) : choose();
        candidate.verdict = takes && taken.Insert2d(candidate.anchor.box.m_min, candidate.anchor.box.m_max, 0) ? Verdict::accepted : Verdict::refused;
    };
    std::ranges::stable_sort(board, {}, [](const Candidate& candidate) {
        return std::tuple{candidate.claim != Claim::handle, !candidate.stands, -std::int64_t{candidate.priority}, candidate.depth, candidate.part, candidate.primitive, candidate.run};
    });
    std::ranges::for_each(board, place);
}

auto declutter(const Scene& state, List& drawing, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void {
    const ON_Xform model = pipeline.ModelTransform();
    const auto viewport = unlabeled_frame_of(evaluation, model) ? values::borrowed(pipeline.GetRhinoVP()) : std::nullopt;
    std::ranges::for_each(viewport, [&](const CRhinoViewport& view) {
        const auto shown = [&](const List& list) {
            return &list != &drawing && !magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden) && hosted(state, list.handle, view, &Host::shows);
        };
        std::vector<std::reference_wrapper<Candidate>> board;
        std::vector<Cover> covers;
        const auto insert = [&](const List& list, Evaluation& held) {
            std::ranges::for_each(unlabeled_frame_of(held, model), [&](const Frame& frame) { refresh_candidates(list, held, pipeline, frame); });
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

auto draw_labels(const List_snapshot& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> void {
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
            label(pipeline, *marks.majors->graduations[mark.graduation][mark.major].run, tick.anchor, fade(look, mark.fade), false, reader.rows());
        });
    });
    std::ranges::for_each(drawn(Claim::readout) | std::views::join | visible_candidates, [&](const Candidate& candidate) {
        const Look look = readout_look_of(Reader{list, evaluation, candidate.part}, now);
        label(pipeline, *evaluation.readouts[candidate.part]->run, candidate.anchor, look, list.interaction.focused == candidate.part, *list.rows);
    });
}

}
