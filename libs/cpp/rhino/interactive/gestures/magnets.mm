#include "rhino/interactive/gestures/solvers.hpp"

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

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::gestures {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ruler_label(const scene::Reader& reader, const rasm_rhino_ruler& ruler, double value, std::optional<const CRhinoDoc&> document) -> std::optional<ON_wString> {
    const scene::Rows& rows = reader.rows();
    const auto index_of = [&](const rasm_rhino_graduation& graduation) -> std::optional<double> {
        const std::span<const rasm_rhino_scalar> marks = scene::slice(rows.scalars, graduation.marks);
        const auto marked = [&] -> std::optional<double> {
            const auto found = std::ranges::find_if(marks, [&](const rasm_rhino_scalar& mark) { return scene::equal(evaluate(reader, mark), value); });
            return found == marks.end() ? std::nullopt : std::optional{static_cast<double>(found - marks.begin())};
        };
        const auto tick = [&] { return std::round((value - evaluate(reader, rows.rails[ruler.rail].from)) / graduation.step); };
        return marks.empty() ? (scene::equal(value, value - std::remainder(value, graduation.step)) ? std::optional{tick()} : std::nullopt) : marked();
    };
    const auto label = [&](const rasm_rhino_graduation& graduation) {
        return index_of(graduation).transform([&](double index) { return scene::tick_writer_of(rows, graduation, document)({.value = value, .index = index}); });
    };
    auto labels = scene::slice(rows.graduations, ruler.graduations) | std::views::reverse | std::views::transform(label) | std::views::join;
    const auto match = labels.begin();
    return match == labels.end() ? std::nullopt : std::optional{*match};
}

auto gather(
    std::vector<Candidate>& candidates, const scene::Reader& reader, std::uint32_t component, std::span<const std::uint32_t> members, const ON_Interval& limit, const ON_2dPoint& at, double radius)
    -> void {
    const scene::Rows& rows = reader.rows();
    const ON_Xform& gauge = gauge_of(reader);
    const auto within = std::views::filter([&limit](const Candidate& candidate) { return limit.Includes(candidate.value); });
    const auto reached = [&](const Located_ruler& ruler) {
        const ON_Xform placed = gauge * reader.at(rows.owners[ruler.primitive]).placement().frame.sized;
        return magic_enum::enum_flags_test(ruler.row.get().flags, rasm_rhino_ruler_flags_snaps) && std::ranges::any_of(reader.cache(ruler.primitive).marks.lines, [&](const ON_Line& line) {
            return ON_Line{ON_2dPoint{placed * line.from}, ON_2dPoint{placed * line.to}}.MinimumDistanceTo(at) <= radius;
        });
    };
    const auto moves = [component, members](const rasm_rhino_operation& operation) {
        return (operation.kind == rasm_rhino_operation_kind_component || operation.kind == rasm_rhino_operation_kind_requested)
               && (operation.component == component || std::ranges::contains(members, operation.component));
    };
    const auto rests = [&](const rasm_rhino_scalar& snap) { return std::ranges::none_of(scene::slice(rows.operations, snap.program), moves); };
    candidates.assign_range(scene::drag_slice(rows, reader.part(), rows.scalars, &rasm_rhino_drag::snaps) | std::views::filter(rests) | std::views::transform([&reader](const rasm_rhino_scalar& snap) {
        return Candidate{.value = evaluate(reader, snap)};
    }) | within);
    candidates.append_range(rest_of(reader.list(), component) | std::views::transform([](double rest) { return Candidate{.value = rest}; }) | within);
    candidates.append_range(rulers_of(rows, reader.part(), component) | std::views::filter(reached) | std::views::transform([&reader](const Located_ruler& ruler) {
        return reader.cache(ruler.primitive).marks.values | std::views::transform([ruler](double value) { return Candidate{.value = value, .ruler = ruler}; });
    }) | std::views::join | within);
}

auto digest_of(std::ranges::input_range auto&& values) -> std::uint64_t {
    return std::ranges::fold_left(values, std::uint64_t{}, [](std::uint64_t digest, double value) static { return scene::mixed(digest, std::bit_cast<std::uint64_t>(value)); });
}

}

// --- [MAGNETS]

auto name_of(const scene::Reader& reader, const Magnet& magnet, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const scene::Rows& rows = reader.rows();
    const auto labelled = magnet.ruler.and_then(
        [&](std::uint32_t primitive) { return ruler_label(reader.at(rows.owners[primitive]), *scene::as<rasm_rhino_ruler>(rows.primitives[primitive]), magnet.value, document); });
    return labelled ? *labelled : scene::format(rows, rows.formats[rows.components[magnet.component].format], magnet.value, document);
}

auto attract(const scene::Reader& reader, const scene::Reader& base, Drag& drag, std::uint32_t component, std::span<const std::uint32_t> members, std::span<double> trial, const ON_Interval& limit)
    -> std::optional<Magnet> {
    const ON_Xform& gauge = gauge_of(reader);
    const double pickbox_radius = style_of(reader, reader.row().style).pickbox_radius;
    gather(drag.candidates, reader, component, members, limit, ON_2dPoint{gauge * drag.sampled}, pickbox_radius);
    const auto nearest = [&] -> std::optional<Magnet> {
        const std::span<const rasm_rhino_motion> motions = scene::slice(base.rows().motions, base.row().motions);
        const auto moves = [component](const rasm_rhino_motion& motion) { return scene::contains(motion.components, component); };
        const auto first = static_cast<std::size_t>(std::ranges::distance(motions.begin(), std::ranges::find_if(motions, moves)));
        const auto last = static_cast<std::size_t>(std::ranges::distance(std::ranges::find_if(motions | std::views::reverse, moves), motions.rend()));
        const std::span<const rasm_rhino_motion> varied = motions.subspan(first, std::max(first, last) - first);
        const ON_Xform before = gauge * placement_of(base, motions.first(first), trial);
        const ON_3dPoint after = placement_of(base, motions.subspan(first + varied.size()), trial) * (drag.inverse * drag.start);
        const double asked = trial[component];
        const auto seen = [&](double value) {
            trial[component] = value;
            return ON_2dPoint{before * (placement_of(base, varied, trial) * after)};
        };
        const ON_2dPoint origin = seen(asked);
        trial[component] = 0.0;
        const Anchor_key key{
            .before = before,
            .after = after,
            .held = digest_of(varied | std::views::transform([trial](const rasm_rhino_motion& motion) { return scene::slice(trial, motion.components); }) | std::views::join),
            .candidates = digest_of(drag.candidates | std::views::transform(&Candidate::value))
        };
        const Anchors& anchors = scene::current(
            drag.anchors, key, [&](const Anchor_key&) { return drag.candidates | std::views::transform(&Candidate::value) | std::views::transform(seen) | std::ranges::to<std::vector>(); });
        trial[component] = asked;
        const auto distances = anchors.points | std::views::transform([&origin](const ON_2dPoint& point) { return std::fmin(point.DistanceTo(origin), ON_DBL_MAX); });
        const auto found = std::ranges::min_element(distances);
        const Candidate& pull = drag.candidates[static_cast<std::size_t>(found - distances.begin())];
        return *found > pickbox_radius
                   ? std::nullopt
                   : std::optional{
                         Magnet{.rows = reader.list().rows, .ruler = pull.ruler.transform([](const Located_ruler& ruler) { return ruler.primitive; }), .component = component, .value = pull.value}
                     };
    };
    return drag.candidates.empty() ? std::nullopt : nearest();
}

}
