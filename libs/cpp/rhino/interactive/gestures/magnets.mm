#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::gestures {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ruler_label(const scene::Reader& reader, const rhino_ruler& ruler, double value, std::optional<const CRhinoDoc&> document) -> std::optional<ON_wString> {
    const scene::Rows& rows = reader.rows();
    const double start = evaluate(reader, rows.rails[ruler.rail].from);
    const auto index_of = [&](const rhino_graduation& graduation) -> std::optional<double> {
        const std::span<const rhino_scalar> marks = scene::slice(rows.scalars, graduation.marks);
        const auto marked = [&] -> std::optional<double> {
            const auto found = std::ranges::find_if(marks, [&](const rhino_scalar& mark) { return scene::equal(evaluate(reader, mark), value); });
            return found == marks.end() ? std::nullopt : std::optional{static_cast<double>(found - marks.begin())};
        };
        const auto tick = [&] -> std::optional<double> {
            const double nearest = std::round(value / graduation.step) * graduation.step;
            return scene::equal(value, nearest) ? std::optional{std::round((nearest - start) / graduation.step)} : std::nullopt;
        };
        return marks.empty() ? tick() : marked();
    };
    const auto label = [&](const rhino_graduation& graduation) {
        return index_of(graduation).transform([&](double index) { return scene::tick_writer_of(rows, graduation, document)({.value = value, .index = index}); });
    };
    auto labels = scene::slice(rows.graduations, ruler.graduations) | std::views::reverse | std::views::transform(label) | std::views::join;
    const auto match = labels.begin();
    return match == labels.end() ? std::nullopt : std::optional{*match};
}

auto digest_of(std::ranges::input_range auto&& values, std::uint64_t seed) -> std::uint64_t {
    return std::ranges::fold_left(values, seed, [](std::uint64_t digest, double value) static { return scene::mixed(digest, std::bit_cast<std::uint64_t>(value)); });
}

}

// --- [MAGNETS]

auto name_of(const scene::Reader& reader, const Magnet& magnet, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const scene::Rows& rows = reader.rows();
    const auto labelled = magnet.landmark.transform([&rows](std::uint32_t landmark) { return scene::text_of(rows, rows.landmarks[landmark].name); }).or_else([&] {
        return magnet.ruler.and_then(
            [&](std::uint32_t primitive) { return ruler_label(reader.at(rows.owners[primitive]), *scene::as<rhino_ruler>(rows.primitives[primitive]), magnet.value, document); });
    });
    return labelled ? *labelled : scene::format(rows, rows.formats[rows.components[magnet.component].format], magnet.value, document);
}

auto attract(const scene::Reader& reader, const scene::Reader& base, Drag& drag, std::uint32_t component, std::span<double> trial, const ON_Interval& limit) -> std::optional<Magnet> {
    const scene::Rows& rows = reader.rows();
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
        const auto moves = [component](const rhino_motion& motion) { return scene::contains(motion.components, component); };
        const auto first = static_cast<std::size_t>(std::ranges::distance(motions.begin(), std::ranges::find_if(motions, moves)));
        const auto last = static_cast<std::size_t>(std::ranges::distance(std::ranges::find_if(motions | std::views::reverse, moves), motions.rend()));
        const std::span<const rhino_motion> varied = motions.subspan(first, std::max(first, last) - first);
        const ON_Xform before = gauge * placement_of(base, motions.first(first), trial);
        const ON_3dPoint after = placement_of(base, motions.subspan(first + varied.size()), trial) * (drag.inverse * drag.start);
        const auto projected = [&](const ON_Xform& change) { return ON_2dPoint{before * (change * after)}; };
        const ON_2dPoint origin = projected(placement_of(base, varied, trial));
        const auto other = [component](std::uint32_t index) { return index != component; };
        const Anchor_key key{
            .rows = reader.list().rows,
            .before = before,
            .after = after,
            .limit = limit,
            .component = component,
            .held = digest_of(varied
                                  | std::views::transform([](const rhino_motion& motion) { return scene::indices_of(motion.components); })
                                  | std::views::join
                                  | std::views::filter(other)
                                  | std::views::transform([trial](std::uint32_t index) { return trial[index]; }),
                0U),
            .marks = std::ranges::fold_left(drag.candidates, std::uint64_t{}, [&reader](std::uint64_t digest, std::uint32_t primitive) {
                const auto& values = reader.cache(primitive).marks.values;
                return digest_of(values, scene::mixed(scene::mixed(digest, primitive), values.size()));
            })
        };
        const Anchors& anchors = scene::current(drag.anchors, key, [&](const Anchor_key&) {
            const auto landmarks = [&rows](rhino_range range, double side) {
                return scene::indices_of(range) | std::views::transform([&rows, side](std::uint32_t index) { return Candidate{.value = side * rows.landmarks[index].at, .landmark = index}; });
            };
            const auto opposite = scene::scale_of(row).mirrored ? row.landmarks : rhino_range{};
            const auto marks = [&reader](std::uint32_t primitive) {
                return reader.cache(primitive).marks.values | std::views::transform([primitive](double value) { return Candidate{.value = value, .ruler = primitive}; });
            };
            const auto locate = [&](Candidate candidate) {
                const auto changed = [&](const rhino_motion& motion) {
                    std::array<double, scene::plane_components> values{};
                    const auto read = scene::indices_of(motion.components) | std::views::take(values.size());
                    std::ranges::transform(read, values.begin(), [&](std::uint32_t index) { return index == component ? candidate.value : trial[index]; });
                    return motion_of(base, motion, std::span{values}.first(read.size()));
                };
                return Candidate{.value = candidate.value, .landmark = candidate.landmark, .ruler = candidate.ruler, .point = projected(placement_of(varied, changed))};
            };
            return std::views::concat(landmarks(row.landmarks, 1.0),
                       landmarks(opposite, -1.0),
                       rest | std::views::transform([](double value) { return Candidate{.value = value}; }),
                       drag.candidates | std::views::transform(marks) | std::views::join)
                   | std::views::filter([&limit](const Candidate& candidate) { return limit.Includes(candidate.value); })
                   | std::views::transform(locate)
                   | std::ranges::to<std::vector>();
        });
        const auto closest = std::ranges::fold_left(anchors.points, std::optional<std::pair<double, const Candidate*>>{}, [&](const auto& best, const Candidate& candidate) {
            const double distance = candidate.point.DistanceTo(origin);
            return distance <= pickbox_radius && (!best || distance < best->first) ? std::optional{std::pair{distance, &candidate}} : best;
        });
        return closest.transform([&](const auto& found) {
            const Candidate& pull = *found.second;
            return Magnet{.rows = key.rows, .landmark = pull.landmark, .ruler = pull.ruler, .component = component, .value = pull.value};
        });
    };
    return row.landmarks.count != 0U || rest.has_value() || !drag.candidates.empty() ? nearest() : std::nullopt;
}

}
