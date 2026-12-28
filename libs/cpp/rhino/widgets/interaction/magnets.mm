#include "magnets.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "drags.hpp"
#include "holds.hpp"
#include "inversions.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/motion/motions.hpp"
#include "rhino/widgets/motion/rails.hpp"
#include "rhino/widgets/primitives/geometry.hpp"
#include "rhino/widgets/primitives/rulers.hpp"
#include "rhino/widgets/text/formats.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "steps.hpp"

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto calibration_of(const Reader& reader, const rhino_ruler& ruler, std::uint32_t component) -> std::optional<const rhino_motion&> {
    const auto motions = drag_motions(reader.rows(), reader.part());
    const auto found =
        std::ranges::find_if(motions, [&](const rhino_motion& motion) { return motion.kind == rhino_motion_kind_along && motion.rail == ruler.rail && contains(motion.components, component); });
    return found == motions.end() ? std::nullopt : std::optional<const rhino_motion&>{*found};
}

auto ruler_label(const Reader& reader, const rhino_ruler& ruler, double value, std::optional<const CRhinoDoc&> document, ON::active_space space) -> std::optional<ON_wString> {
    const Rows& rows = reader.rows();
    auto labels = slice(rows.graduations, ruler.graduations) | std::views::reverse | std::views::transform([&](const rhino_graduation& graduation) {
        return rung_of(reader, ruler, graduation)(value).transform([&](double index) { return tick_writer_of(rows, graduation, document, space)({.value = value, .index = index}); });
    }) | std::views::join;
    const auto match = labels.begin();
    return match == labels.end() ? std::nullopt : std::optional{*match};
}

auto digest_of(std::ranges::input_range auto&& values, std::uint64_t seed) -> std::uint64_t {
    return std::ranges::fold_left(values, seed, [](std::uint64_t digest, double value) static { return mixed(digest, std::bit_cast<std::uint64_t>(value)); });
}

}

auto name_of(const Reader& reader, const Magnet& magnet, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const Rows& rows = reader.rows();
    const auto space = format_space(reader.evaluation().viewport);
    const auto labelled = magnet.landmark.transform([&rows](std::uint32_t landmark) { return text_of(rows, rows.landmarks[landmark].name); }).or_else([&] {
        return magnet.ruler.and_then([&](std::uint32_t primitive) {
            const rhino_ruler& ruler = *as<rhino_ruler>(rows.primitives[primitive]);
            const double station = calibration_of(reader, ruler, magnet.component)
                                       .transform([&](const rhino_motion& motion) { return motion_value_of(reader, motion, magnet.component - motion.components.first, magnet.value); })
                                       .value_or(magnet.value);
            return ruler_label(reader.at(rows.owners[primitive]), ruler, station, document, space);
        });
    });
    return labelled ? *labelled : format(rows, rows.formats[rows.components[magnet.component].format], magnet.value, document, space);
}

auto attract(const Reader& reader, const Reader& base, Drag& drag, std::uint32_t component, std::span<double> trial, const ON_Interval& limit) -> std::optional<Magnet> {
    const Rows& rows = reader.rows();
    const rhino_component& row = rows.components[component];
    const ON_Xform& gauge = reader.evaluation().screen;
    const double pickbox_radius = style_of(reader, reader.row().style).pickbox_radius;
    const ON_2dPoint at{gauge * drag.sampled};
    const auto rest = rest_of(reader.list(), component);
    const auto reached = [&](const Located_ruler& ruler) {
        const ON_Xform placed = gauge * reader.at(rows.owners[ruler.primitive]).placement().frame.sized;
        return magic_enum::enum_flags_test(ruler.row.get().flags, rhino_ruler_flags_snaps) && std::ranges::any_of(reader.cache(ruler.primitive).marks.lines, [&](const ON_Line& line) {
            return ON_Line{ON_2dPoint{placed * line.from}, ON_2dPoint{placed * line.to}}.MinimumDistanceTo(at) <= pickbox_radius;
        });
    };
    drag.candidates.assign_range(rulers_of(rows, reader.part(), component) | std::views::filter(reached) | std::views::transform([](const Located_ruler& ruler) { return ruler.primitive; }));
    const auto nearest = [&] -> std::optional<Magnet> {
        const std::span<const rhino_motion> motions = carriers_of(base.rows(), base.part());
        const auto moves = [component](const rhino_motion& motion) { return contains(motion.components, component); };
        const auto first = static_cast<std::size_t>(std::ranges::distance(motions.begin(), std::ranges::find_if(motions, moves)));
        const auto last = static_cast<std::size_t>(std::ranges::distance(std::ranges::find_if(motions | std::views::reverse, moves), motions.rend()));
        const std::span<const rhino_motion> varied = motions.subspan(first, std::max(first, last) - first);
        const ON_Xform before = gauge * motion_xform_of(base, motions.first(first), trial);
        const ON_3dPoint after = motion_xform_of(base, motions.subspan(first + varied.size()), trial) * (drag.inverse * drag.start);
        const auto projected = [&](const ON_Xform& change) { return ON_2dPoint{before * (change * after)}; };
        const ON_2dPoint origin = projected(motion_xform_of(base, varied, trial));
        const Anchor_key key{
            .rows = reader.list().rows,
            .before = before,
            .after = after,
            .limit = limit,
            .component = component,
            .held = digest_of(
                varied | std::views::transform([](const rhino_motion& motion) { return indices_of(motion.components); }) | std::views::join | std::views::filter([component](std::uint32_t index) {
                    return index != component;
                }) | std::views::transform([trial](std::uint32_t index) { return trial[index]; }),
                0U),
            .marks = std::ranges::fold_left(drag.candidates, std::uint64_t{}, [&reader](std::uint64_t digest, std::uint32_t primitive) {
                const auto& stations = reader.cache(primitive).marks.stations;
                return digest_of(stations | std::views::transform(&Ruler_station::value), mixed(mixed(digest, primitive), stations.size()));
            })
        };
        const Anchors& anchors = current(drag.anchors, key, [&](const Anchor_key&) {
            const auto landmarks = [&rows](rhino_range range, double side) {
                return indices_of(range) | std::views::transform([&rows, side](std::uint32_t index) { return Snap_candidate{.value = side * rows.landmarks[index].at, .landmark = index}; });
            };
            const auto opposite = scale_of(row).mirrored ? row.landmarks : rhino_range{};
            const auto marks = [&](std::uint32_t primitive) {
                const auto& cache = reader.cache(primitive);
                const rhino_ruler& ruler = *as<rhino_ruler>(rows.primitives[primitive]);
                const auto motion = calibration_of(base, ruler, component);
                const auto available = cache.marks.key && cache.marks.key->ruler == cache.key ? std::span{cache.marks.stations} : std::span<const Ruler_station>{};
                return available | std::views::transform([&, motion, primitive](const Ruler_station& station) {
                    const auto value = motion.transform([&](const rhino_motion& placed) { return motion_input_of(base, placed, component - placed.components.first, station.value); })
                                           .value_or(std::optional{station.value});
                    return value.transform([primitive](double target) { return Snap_candidate{.value = target, .ruler = primitive}; });
                }) | std::views::join;
            };
            const auto locate = [&](Snap_candidate candidate) {
                const auto changed = [&](const rhino_motion& motion) {
                    std::array<double, plane_components> values{};
                    const auto read = indices_of(motion.components) | std::views::take(values.size());
                    std::ranges::transform(read, values.begin(), [&](std::uint32_t index) { return index == component ? candidate.value : trial[index]; });
                    return motion_of(base, motion, std::span{values}.first(read.size()));
                };
                return Snap_candidate{.value = candidate.value, .landmark = candidate.landmark, .ruler = candidate.ruler, .point = projected(motion_xform_of(varied, changed))};
            };
            return std::views::concat(landmarks(row.landmarks, 1.0),
                       landmarks(opposite, -1.0),
                       rest | std::views::transform([](double value) { return Snap_candidate{.value = value}; }),
                       drag.candidates | std::views::transform(marks) | std::views::join)
                   | std::views::filter([&limit](const Snap_candidate& candidate) { return limit.Includes(candidate.value); })
                   | std::views::transform(locate)
                   | std::ranges::to<std::vector>();
        });
        const double aperture = pickbox_radius * pickbox_radius;
        const auto closest =
            std::ranges::fold_left(anchors.points, std::optional<std::pair<double, std::reference_wrapper<const Snap_candidate>>>{}, [&](const auto& best, const Snap_candidate& candidate) {
                const double distance = candidate.point.DistanceToSquared(origin);
                return distance <= aperture && (!best || distance < best->first) ? std::optional{std::pair{distance, std::cref(candidate)}} : best;
            });
        return closest.transform([&](const auto& found) {
            const Snap_candidate& pull = found.second;
            return Magnet{.rows = key.rows, .landmark = pull.landmark, .ruler = pull.ruler, .component = component, .value = pull.value};
        });
    };
    return row.landmarks.count != 0U || rest.has_value() || !drag.candidates.empty() ? nearest() : std::nullopt;
}

}
