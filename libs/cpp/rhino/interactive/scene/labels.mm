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

template <typename Alignment, std::size_t Count>
struct Share {
    Alignment alignment;
    std::array<double, Count> weights;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARTS]

template <typename Shape>
auto primitives_of(const Reader& reader) {
    return indices_of(reader.row().primitives) | std::views::filter([&rows = reader.rows().primitives](std::uint32_t primitive) { return as<Shape>(rows[primitive]).has_value(); });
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
    const auto found = candidate.options.empty() ? kept.end() : kept.find(candidate_key_of(candidate));
    candidate.chosen = found == kept.end() ? std::nullopt : std::optional{found->second};
    std::ranges::for_each(candidate.options | std::views::take(1UZ), [&](const Option& first) { candidate.anchor = first.anchor; });
    return candidate.anchor.box.IsValid() && std::isfinite(candidate.depth) ? std::optional{std::move(candidate)} : std::nullopt;
}

constexpr auto horizontal_shares = std::to_array<Share<ON::TextHorizontalAlignment, 2>>(
    {{.alignment = ON::TextHorizontalAlignment::Left, .weights = {1.0, 0.0}},
        {.alignment = ON::TextHorizontalAlignment::Center, .weights = {0.5, 0.5}},
        {.alignment = ON::TextHorizontalAlignment::Right, .weights = {0.0, 1.0}},
        {.alignment = ON::TextHorizontalAlignment::Auto, .weights = {1.0, 0.0}},
        {.alignment = ON::TextHorizontalAlignment::Justify, .weights = {1.0, 0.0}}});
static_assert(indexed(horizontal_shares, &Share<ON::TextHorizontalAlignment, 2>::alignment));

constexpr auto vertical_shares = std::to_array<Share<ON::TextVerticalAlignment, 6>>(
    {{.alignment = ON::TextVerticalAlignment::Top, .weights = {0.0, 0.0, 0.0, 1.0, 0.0, 0.0}},
        {.alignment = ON::TextVerticalAlignment::MiddleOfTop, .weights = {0.0, 0.0, 0.5, 0.5, 0.0, 0.0}},
        {.alignment = ON::TextVerticalAlignment::BottomOfTop, .weights = {0.0, 0.0, 1.0, 0.0, 0.0, 0.0}},
        {.alignment = ON::TextVerticalAlignment::Middle, .weights = {0.5, 0.5, 0.0, 0.0, 0.0, 0.0}},
        {.alignment = ON::TextVerticalAlignment::MiddleOfBottom, .weights = {0.0, 0.0, 0.0, 0.0, 0.5, 0.5}},
        {.alignment = ON::TextVerticalAlignment::Bottom, .weights = {0.0, 0.0, 0.0, 0.0, 1.0, 0.0}},
        {.alignment = ON::TextVerticalAlignment::BottomOfBoundingBox, .weights = {1.0, 0.0, 0.0, 0.0, 0.0, 0.0}}});
static_assert(indexed(vertical_shares, &Share<ON::TextVerticalAlignment, 6>::alignment));

auto alignment_of(const std::array<double, 2>& across, const std::array<double, 6>& heights, const rhino_label_place& place) -> ON_2dVector {
    const auto shift = [](const auto& weights, const auto& references) static { return -std::ranges::fold_left(std::views::zip_transform(std::multiplies{}, weights, references), 0.0, std::plus{}); };
    return ON_2dVector{shift(horizontal_shares[place.horizontal].weights, across), shift(vertical_shares[place.vertical].weights, heights)};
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

auto screen_point(const ON_Xform& screen, const ON_3dPoint& point) -> std::optional<ON_2dPoint> {
    const ON_4dPoint projected = point.IsValid() ? screen * ON_4dPoint{point} : ON_4dPoint::Zero;
    const auto divided = [&] {
        const ON_2dPoint at{ON_3dPoint{projected}};
        return at.IsValid() ? std::optional{at} : std::nullopt;
    };
    return projected.w > 0.0 ? divided() : std::nullopt;
}

auto label_at(const Reader& reader, const View& view, std::uint32_t primitive, const rhino_label& label, const Run& run) -> std::optional<Candidate> {
    const double dpi = reader.evaluation().dpi;
    const rhino_style& style = style_of(reader, reader.row().style);
    const ON_Xform placed = view.device * reader.placement().frame.sized;
    const ON_3dPoint at = place_of(reader, label.at);
    return screen_point(placed, at).and_then([&](const ON_2dPoint& origin) {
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
        ON_PolylineCurve path;
        double station{};
        const auto project = [&](const Track& rail) {
            const bool sampled = RhinoConvertCurveToPolyline(*rail.curve, 0, 0, ON_DEFAULT_ANGLE_TOLERANCE, 0.0, 0.0, 0.0, 0.0, 0.0, path, true, nullptr);
            const auto flatten = [&] {
                const auto projected = path.m_pline | std::views::transform([&placed](const ON_3dPoint& point) { return screen_point(placed, point); }) | std::ranges::to<std::vector>();
                const auto apply = [&] {
                    std::ranges::copy(projected | std::views::transform([](const std::optional<ON_2dPoint>& point) static { return ON_3dPoint{*point}; }), path.m_pline.begin());
                    path.m_pline.Clean(ON_ZERO_TOLERANCE);
                    path.SetArcLengthParameterization(ON_ZERO_TOLERANCE);
                    return path.IsValid() && path.GetClosestPoint(ON_3dPoint{origin}, &station);
                };
                return std::ranges::all_of(projected, &std::optional<ON_2dPoint>::has_value) && apply();
            };
            return sampled && flatten();
        };
        const bool follows = label.rail.count != 0U && track_of(reader, label.rail.first).transform(project).value_or(false);
        const auto curved = [&](ON_2dVector shift) {
            const ON_Interval domain = path.Domain();
            const ON_2dVector inset = dpi * std::bit_cast<ON_2dVector>(style.inset);
            const auto station_at = [&](double abscissa) {
                const double distance = station + shift.x + abscissa;
                const double fraction = domain.NormalizedParameterAt(distance);
                const double parameter = path.IsClosed() ? domain.ParameterAt(fraction - std::floor(fraction)) : std::clamp(distance, domain.Min(), domain.Max());
                const ON_2dVector tangent{path.TangentAt(parameter)};
                const ON_2dPoint base = ON_2dPoint{path.PointAt(parameter)} + ((path.IsClosed() ? 0.0 : distance - parameter) * tangent);
                const ON_2dVector normal{tangent.y, -tangent.x};
                return [base, normal, lift = shift.y, turned = std::atan2(-tangent.y, tangent.x)](double ordinate) { return Placed_glyph{.at = base + ((lift + ordinate) * normal), .angle = turned}; };
            };
            Anchor anchor{.at = origin};
            std::ranges::for_each(run.lines, [&](const Line& line) {
                ON_BoundingBox box;
                const auto spanned = [&box, &line](const auto& lifted) {
                    box.Set(ON_3dPoint{lifted(line.box.m_min.y).at}, true);
                    box.Set(ON_3dPoint{lifted(line.box.m_max.y).at}, true);
                };
                const std::array origin_point{ON_2dPoint::Origin};
                std::ranges::for_each(line.positions.empty() ? std::span<const ON_2dPoint>{origin_point} : std::span<const ON_2dPoint>{line.positions}, [&](ON_2dPoint point) {
                    const auto lifted = station_at(point.x + line.origin.x);
                    anchor.glyphs.push_back(lifted(point.y + line.origin.y));
                    spanned(lifted);
                });
                spanned(station_at(line.box.m_max.x));
                anchor.box.Union(box);
                const auto mark = [&] { anchor.fields.emplace_back(line.field.first, line.format, box); };
                line.field.count != 0U ? mark() : skip();
            });
            anchor.box.m_min -= ON_3dVector{inset};
            anchor.box.m_max += ON_3dVector{inset};
            return anchor;
        };
        const auto placed_at = [&](const rhino_label_place& place) {
            const ON_2dVector shift = (dpi * std::bit_cast<ON_2dVector>(place.offset)) + alignment_of({run.min.x, run.max.x}, heights, place);
            return Option{.anchor = follows ? curved(shift) : anchor_of(run, shifted(origin, angle, shift), angle, style, dpi), .cost = place.cost};
        };
        return ranked(reader,
            view,
            {.options = slice(reader.rows().label_places, label.places) | std::views::transform(placed_at) | std::ranges::to<std::vector>(),
                .origin = magic_enum::enum_flags_test(label.flags, rhino_label_flags_leads) ? std::optional{origin} : std::nullopt,
                .most = label.most,
                .primitive = primitive,
                .priority = label.priority,
                .claim = Claim::label});
    });
}

auto add_labels(const Reader& reader, const View& view, std::uint32_t primitive) -> void {
    const std::uint32_t style = reader.row().style;
    const auto label = as<rhino_label>(reader.rows().primitives[primitive]);
    const double size = evaluate(reader, std::span{style_of(reader, style).states}[reader.placement().state].font_size);
    const std::optional<Run>& run = lettered(reader, reader.cache(primitive).text, label->readout, style, size, view, label->rail.count != 0U);
    reader.evaluation().candidates.append_range(run.and_then([&](const Run& written) { return label_at(reader, view, primitive, *label, written); }));
}

auto add_ticks(const Reader& reader, CRhinoDisplayPipeline& pipeline, const View& drawn, const View& view, std::uint32_t primitive) -> void {
    pipeline.PushModelTransform(pipeline.ModelTransform() * reader.placement().frame.sized);
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
    const std::vector<Mark>& labels = marks_of(reader, primitive, drawn, pipeline).labels;
    reader.evaluation().candidates.append_range(
        std::views::zip_transform(
            [&](std::uint32_t index, const Mark& mark) { return ranked(reader, view, {.anchor = mark.anchor, .most = 14.0, .primitive = primitive, .run = index, .claim = Claim::tick}); },
            indices_of(labels),
            labels)
        | std::views::join);
}

auto add_handles(const Reader& reader, const View& view, Clock::time_point now) -> void {
    const double radius = 0.5 * look_of(reader, now).extent * reader.evaluation().dpi;
    const ON_2dVector reach{radius, radius};
    const ON_Xform placed = view.device * reader.placement().frame.sized;
    reader.evaluation().candidates.append_range(primitives_of<rhino_place>(reader) | std::views::transform([&](std::uint32_t primitive) {
        return screen_point(placed, place_of(reader, *as<rhino_place>(reader.rows().primitives[primitive]))).and_then([&](const ON_2dPoint& at) {
            return ranked(reader, view, {.anchor = {.at = at, .box = ON_BoundingBox{at - reach, at + reach}}, .primitive = primitive, .claim = Claim::handle});
        });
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
        const double middle = 0.5 * (evaluate(reader, sector.from) + evaluate(reader, sector.to));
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
            return (pointing ? interaction.pointer : std::optional<ON_2dPoint>{})
                .or_else([&] { return screen_point(view.device, reader.placement().frame.origin); })
                .transform([&](const ON_2dPoint& at) { return options_around(reader, at, half, style.gap); });
        };
        return gripped ? place() : std::nullopt;
    };
    const auto within_port = [&](const Option& option) {
        const ON_BoundingBox room = room_of(view, dpi);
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

auto add_insets(const Reader& reader, const View& view, std::uint32_t primitive) -> void {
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
        const ON_Xform placed = view.device * reader.placement().frame.sized * copy_of(reader.placement(), copy);
        return screen_point(placed, inset_anchor(reader, inset)).and_then([&](const ON_2dPoint& origin) -> std::optional<Candidate> {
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
            return ON_IsValidPositiveNumber(zoom) && (edge.empty() || zoom >= minimum) ? located() : std::nullopt;
        });
    };
    const bool viable = radius >= 1.0 && radius <= 0.5 * std::min(std::abs(view.port.Width()), std::abs(view.port.Height())) && ON_IsValidPositiveNumber(limit);
    reader.evaluation().candidates.append_range(std::views::indices(viable ? reader.placement().copies : 0U) | std::views::transform(positioned) | std::views::join);
}

auto add_covers(const Reader& reader, const View& view) -> void {
    const Placement& placement = reader.placement();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    const double weight = style_of(reader, reader.row().style).cover;
    const ON_Xform base = view.device * placement.frame.sized;
    std::ranges::for_each(std::views::indices(weight > 0.0 ? placement.copies : 0U), [&](std::uint32_t copy) {
        const ON_Xform placed = base * copy_of(placement, copy);
        const auto cover = [&](Stroke& stroke) {
            reader.evaluation().covers.append_range(stroke.lines(stroke.curve->Domain()) | std::views::transform([&placed, weight](const ON_Line& line) {
                return screen_point(placed, line.from).and_then([&](const ON_2dPoint& from) {
                    return screen_point(placed, line.to).and_then([&](const ON_2dPoint& to) {
                        const ON_Line segment{ON_3dPoint{from}, ON_3dPoint{to}};
                        return segment.IsValid() ? std::optional{Cover{.line = segment, .weight = weight}} : std::nullopt;
                    });
                });
            }) | std::views::join);
        };
        std::ranges::for_each(facts.strokes_on(copy), [&](std::uint32_t primitive) { std::ranges::for_each(reader.cache(primitive).strokes, cover); });
    });
}

auto unlabeled_frame_of(const Evaluation& held, const ON_Xform& model) -> std::optional<const Frame&> {
    return held.frame && held.labeled != Label_key{.refreshes = held.refreshes, .model = model} ? std::optional<const Frame&>{*held.frame} : std::nullopt;
}

auto refresh_candidates(const List& list, Evaluation& held, CRhinoDisplayPipeline& pipeline, const Frame& frame) -> void {
    const ON_Xform model = pipeline.ModelTransform();
    const View view = view_in(frame.view, model);
    auto drawn = indices_of(list.rows->parts) | std::views::transform([&](std::uint32_t part) { return Reader{list, held, part}; }) | std::views::filter(is_drawn);
    const auto every = [&drawn]<typename Shape>(std::type_identity<Shape>, const auto& add) {
        std::ranges::for_each(drawn, [&add](const Reader& reader) { std::ranges::for_each(primitives_of<Shape>(reader), [&](std::uint32_t primitive) { add(reader, primitive); }); });
    };
    held.remember();
    held.covers.clear();
    every(std::type_identity<rhino_label>{}, [&](const Reader& reader, std::uint32_t primitive) { add_labels(reader, view, primitive); });
    every(std::type_identity<rhino_ruler>{}, [&](const Reader& reader, std::uint32_t primitive) { add_ticks(reader, pipeline, frame.view, view, primitive); });
    std::ranges::for_each(drawn | std::views::filter([](const Reader& reader) static { return reader.row().readout.count != 0U; }), [&](const Reader& reader) { add_readout(reader, view, frame.at); });
    std::ranges::for_each(drawn | std::views::filter(is_active), [&](const Reader& reader) { add_handles(reader, view, frame.at); });
    every(std::type_identity<rhino_inset>{}, [&](const Reader& reader, std::uint32_t primitive) { add_insets(reader, view, primitive); });
    std::ranges::for_each(drawn, [&view](const Reader& reader) { add_covers(reader, view); });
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
    const auto cheapest = [&](const Candidate& candidate, double budget) {
        return std::ranges::min(indices_of(candidate.options) | std::views::transform([&](std::uint32_t index) {
            const Option& option = candidate.options[index];
            return Priced{.cost = option.cost + price(option.anchor.box), .option = index};
        }),
            {},
            [&](const Priced& option) { return std::pair{!candidate.stands && option.cost > budget, option.cost - (candidate.chosen == option.option ? settled : 0.0)}; });
    };
    const auto place = [&](Candidate& candidate) {
        const bool stands = candidate.stands;
        const double budget = std::min(candidate.most, 0.5 * barred);
        const auto choose = [&] {
            const Priced best = cheapest(candidate, budget);
            candidate.anchor = candidate.options[best.option].anchor;
            candidate.chosen = best.option;
            return best.cost;
        };
        const double cost = candidate.options.empty() ? (stands ? 0.0 : price(candidate.anchor.box)) : choose();
        const bool takes = stands || cost <= budget;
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
