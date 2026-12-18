#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <ranges>
#include <span>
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
    auto snapping = rulers_of(rows, reader.part(), component) | std::views::filter(reached);
    const auto nearest = [&] -> std::optional<Magnet> {
        const std::span<const rhino_motion> motions = carriers_of(base.rows(), base.part());
        const auto moves = [component](const rhino_motion& motion) { return scene::contains(motion.components, component); };
        const auto first = static_cast<std::size_t>(std::ranges::distance(motions.begin(), std::ranges::find_if(motions, moves)));
        const auto last = static_cast<std::size_t>(std::ranges::distance(std::ranges::find_if(motions | std::views::reverse, moves), motions.rend()));
        const std::span<const rhino_motion> varied = motions.subspan(first, std::max(first, last) - first);
        const ON_Xform before = gauge * placement_of(base, motions.first(first), trial);
        const ON_3dPoint after = placement_of(base, motions.subspan(first + varied.size()), trial) * (drag.inverse * drag.start);
        const double asked = trial[component];
        const auto seen = [&](double value) {
            trial[component] = value;
            return ON_2dPoint{before * (placement_of(base, varied, trial) * after)};
        };
        const ON_2dPoint origin = seen(asked);
        const boost::scope::scope_exit restored{[&] noexcept { trial[component] = asked; }};
        trial[component] = 0.0;
        const Anchor_key key{
            .rows = reader.list().rows,
            .before = before,
            .after = after,
            .limit = limit,
            .component = component,
            .held = digest_of(varied | std::views::transform([trial](const rhino_motion& motion) { return scene::slice(trial, motion.components); }) | std::views::join, 0U),
            .marks = std::ranges::fold_left(snapping, std::uint64_t{}, [&reader](std::uint64_t digest, const Located_ruler& ruler) {
                return digest_of(reader.cache(ruler.primitive).marks.values, scene::mixed(digest, ruler.primitive));
            })
        };
        const Anchors& anchors = scene::current(drag.anchors, key, [&](const Anchor_key&) {
            const auto within = std::views::filter([&limit](const Candidate& candidate) { return limit.Includes(candidate.value); });
            const auto on_side = [&rows](double side) { return [&rows, side](std::uint32_t index) { return Candidate{.value = side * rows.landmarks[index].at, .landmark = index}; }; };
            const rhino_range opposite = scene::scale_of(row).mirrored ? row.landmarks : rhino_range{};
            drag.candidates.assign_range(scene::indices_of(row.landmarks) | std::views::transform(on_side(1.0)) | within);
            drag.candidates.append_range(scene::indices_of(opposite) | std::views::transform(on_side(-1.0)) | within);
            drag.candidates.append_range(rest | std::views::transform([](double value) { return Candidate{.value = value}; }) | within);
            drag.candidates.append_range(snapping | std::views::transform([&reader](const Located_ruler& ruler) {
                return reader.cache(ruler.primitive).marks.values | std::views::transform([ruler](double value) { return Candidate{.value = value, .ruler = ruler}; });
            }) | std::views::join | within);
            return drag.candidates | std::views::transform(&Candidate::value) | std::views::transform(seen) | std::ranges::to<std::vector>();
        });
        const auto distances = anchors.points | std::views::transform([&origin](const ON_2dPoint& point) { return std::fmin(point.DistanceTo(origin), ON_DBL_MAX); });
        const auto found = std::ranges::min_element(distances);
        const auto pulled = [&] {
            const Candidate& pull = drag.candidates[static_cast<std::size_t>(found - distances.begin())];
            return Magnet{
                .rows = reader.list().rows,
                .landmark = pull.landmark,
                .ruler = pull.ruler.transform([](const Located_ruler& ruler) { return ruler.primitive; }),
                .component = component,
                .value = pull.value
            };
        };
        return found == distances.end() || *found > pickbox_radius ? std::nullopt : std::optional{pulled()};
    };
    return row.landmarks.count != 0U || rest.has_value() || snapping.begin() != snapping.end() ? nearest() : std::nullopt;
}

}
