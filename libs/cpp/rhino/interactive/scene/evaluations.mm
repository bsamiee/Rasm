#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/values/identities.h"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CROWDING]

auto crowd(const List& list, Evaluation& evaluation, const View& view, Clock::time_point now) -> void {
    const Rows& rows = *list.rows;
    auto& standings = evaluation.standings;
    std::ranges::for_each(standings, [&](const auto& held) { evaluation.placements[held.part].crowded = false; });
    const auto standing = [&](std::uint32_t part) {
        const Reader reader{list, evaluation, part};
        const rhino_part& row = reader.row();
        const auto& facts = rows.facts[part];
        const Part_frame& frame = reader.placement().frame;
        const bool drawn = part == row.group && frame.ahead && belongs_to(row, view.id) && evaluate(reader, row.shown) > 0.0
                           && std::ranges::any_of(facts.members, [&](std::uint32_t member) { return !list.marked[member].hidden && belongs_to(rows.parts[member], view.id); });
        const auto placed = [&] {
            const ON_3dPoint origin = facts.points.size() == 1U ? frame.sized * place_of(reader, *as<rhino_place>(rows.primitives[facts.points.front()])) : frame.origin;
            return screen_point(evaluation.screen, origin).transform([&](const ON_2dPoint& at) {
                const Look look = look_of(reader, now);
                const double radius = 0.5 * (facts.points.empty() ? look.width : look.extent) + (visible(look.halo) ? look.halo_width : 0.0);
                return Evaluation::Standing{
                    .at = at, .depth = -(view.projection.camera * origin).z, .radius = std::max(look.row.get().pickbox_radius, radius), .part = part, .rank = row.rank, .waits = !engaged(reader)
                };
            });
        };
        return drawn ? placed() : std::nullopt;
    };
    standings.assign_range(rows.ranked | std::views::transform(standing) | std::views::join);
    std::ranges::sort(standings, {}, [](const auto& held) { return std::tuple{held.waits, held.rank, held.depth, held.part}; });
    std::ranges::for_each(std::views::indices(standings.size()), [&](std::size_t index) {
        const auto& held = standings[index];
        const auto crosses = [&](const auto& stronger) {
            const double distance = stronger.radius + held.radius;
            return !evaluation.placements[stronger.part].crowded && stronger.at.DistanceToSquared(held.at) < distance * distance;
        };
        evaluation.placements[held.part].crowded =
            held.waits && (std::ranges::any_of(std::span{standings}.first(index), crosses) || (held.rank > 1U && faces_eye(Reader{list, evaluation, held.part})));
    });
}

// --- [REFRESHING]

auto sample_values(List& list, Evaluation& evaluation, Clock::time_point now) -> void {
    const auto timed_alike = [](const Value& left, const Value& right) static {
        return (left.duration == 0.0 && right.duration == 0.0) || (identical(left.duration, right.duration) && left.changed == right.changed && identical(left.transition, right.transition));
    };
    const auto sampled = [&](std::span<const Value> alike) {
        const Value& first = alike.front();
        const auto time = evaluation.complete ? std::nullopt : progress(first.transition, first.duration, first.changed, now);
        evaluation.components.append_range(alike | std::views::transform([time](const Value& value) {
            return time ? std::lerp(value.from, value.requested, *time) : value.duration > 0.0 ? value.requested : value.current;
        }));
    };
    evaluation.components.clear();
    evaluation.components.reserve(list.values.size());
    std::ranges::for_each(std::span<const Value>{list.values} | std::views::chunk_by(timed_alike), sampled);
    evaluation.sampled_revision = list.revision;
    std::ranges::copy_n(evaluation.components.begin(), evaluation.complete ? 0 : std::ssize(list.values), (list.values | std::views::transform(&Value::current)).begin());
}

auto build_ghost(const List& list, Evaluation& evaluation, std::uint32_t held) -> void {
    const Reader ghost{list, evaluation, held, Source::initial};
    const rhino_range ghosted = style_of(ghost, ghost.row().style).ghosted_opacity > 0.0 ? ghost.row().primitives : rhino_range{};
    evaluation.ghosted.resize(ghosted.count);
    std::ranges::for_each(indices_of(ghosted), [&ghost](std::uint32_t primitive) { build(ghost, primitive); });
}

auto resolve(const List& list, Evaluation& evaluation, const View& view, const Refresh_rows& due, Clock::time_point now) -> Evaluation& {
    const Rows& rows = *list.rows;
    const auto reader_at = [&](std::uint32_t part) { return Reader{list, evaluation, part}; };
    evaluation.refreshes += 1U;
    evaluation.bounds.reset();
    crowd(list, evaluation, view, now);
    std::ranges::for_each(due.presences, [&](std::uint32_t part) { show(reader_at(part), view, now); });
    std::ranges::for_each(due.primitives, [&](std::uint32_t primitive) { build(reader_at(rows.owners[primitive]), primitive); });
    std::ranges::for_each(list.interaction.held(), std::bind_front(build_ghost, std::cref(list), std::ref(evaluation)));
    evaluation.at = now;
    return evaluation;
}

auto refresh(List& list, Evaluation& evaluation, const View& view, Clock::time_point now) -> Evaluation& {
    const Rows& rows = *list.rows;
    evaluation.dpi = view.dpi * rows.scale;
    evaluation.point_size = view.point_size;
    evaluation.dark = view.dark;
    evaluation.port = view.port;
    evaluation.unproject =
        view.local
        * ON_Xform::TranslationTransformation(ON_3dVector{static_cast<double>(std::min(view.port.left, view.port.right)), static_cast<double>(std::min(view.port.top, view.port.bottom)), 0.0})
        * ON_Xform::DiagonalTransformation(std::abs(view.port.Width()), std::abs(view.port.Height()), 1.0);
    evaluation.screen = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0) * view.device;
    const Refresh_key key{
        .values =
            {.lettering = {.defined = list.defined, .formatting = formatting_of(view.document), .dark = view.dark},
                .revision = list.revision,
                .tick = !evaluation.complete && is_animating(list, evaluation, now) ? now.time_since_epoch().count() : Clock::rep{},
                .sizes = {evaluation.dpi, view.point_size}},
        .view = view.projection,
        .port = view.port,
        .id = view.id
    };
    const std::optional<Refresh_key> prior = std::exchange(evaluation.refreshed, key);
    const bool redefined = !prior || prior->values.lettering.defined != list.defined || prior->id != key.id;
    const auto resolved = [&](const Refresh_rows& due) -> Evaluation& {
        evaluation.revision += 1U;
        std::ranges::for_each(due.frames, [&](std::uint32_t part) {
            Part_frame& frame = evaluation.placements[part].frame;
            frame.inverse = ON_Xform::IdentityTransformation;
            frame = part_frame_of(Reader{list, evaluation, part}, view);
        });
        const auto revision = evaluation.revision;
        take(list, evaluation, view);
        return resolve(list, evaluation, view, !redefined && revision != evaluation.revision ? rows.valued : due, now);
    };
    const auto revalued = [&](const Refresh_rows& due) -> Evaluation& {
        sample_values(list, evaluation, now);
        evaluation.fading = false;
        std::ranges::for_each(indices_of(rows.parts), [&](std::uint32_t part) {
            const rhino_style_state state = state_of(list, part, list.interaction, evaluation.components);
            Placement& placed = evaluation.placements[part];
            const rhino_style_state held = std::exchange(placed.state, state);
            record(list, part, prior && !evaluation.complete ? held : state, state, now);
            const Reader reader{list, evaluation, part};
            placed.previous_state = list.changes[part].from;
            placed.entry = entry_of(reader, style_of(reader, rows.parts[part].style), state, now).value_or(1.0);
        });
        return resolved(due);
    };
    const auto defined = [&] -> Evaluation& {
        std::erase_if(evaluation.taken, [&](const auto& place) { return !rows.places.contains(place); });
        return revalued(rows.defined);
    };
    return redefined ? defined() : prior->values != key.values ? revalued(rows.valued) : prior->port != key.port || prior->view != key.view ? resolved(rows.viewed) : evaluation;
}

}

// --- [EVALUATIONS]

auto evaluation_for(List& list, unsigned int viewport, bool complete) -> Evaluation& {
    const Rows& rows = *list.rows;
    const std::optional<Evaluation&> found = list.evaluation(viewport, complete);
    return found ? *found
                 : list.evaluations.emplace_back(Evaluation{
                       .memos = std::vector<Memo>(rows.programs.size()),
                       .stack = std::vector<double>(std::max(rows.stack, std::size_t{1})),
                       .placements = std::vector<Placement>(rows.parts.size()),
                       .built = std::vector<Primitive_cache>(rows.primitives.size()),
                       .tracks = decltype(Evaluation::tracks)(rows.rails.size()),
                       .readouts = std::vector<std::optional<Text>>(rows.parts.size()),
                       .viewport = viewport,
                       .complete = complete
                   });
}

auto is_animating(const List_snapshot& list, const Evaluation& evaluation, Clock::time_point now) -> bool { return now < list.settled || evaluation.fading; }

auto prepare(List& list, const View& view, Clock::time_point now) -> Evaluation& {
    Evaluation& evaluation = evaluation_for(list, view.serial);
    evaluation.frame.reset();
    return refresh(list, evaluation, view, now);
}

auto prepare_frame(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> std::optional<Evaluation&> {
    return view_of(pipeline).and_then([&](const View& view) -> std::optional<Evaluation&> {
        Evaluation& evaluation = evaluation_for(list, view.serial, pipeline.RequiresCompleteDraw());
        const unsigned int serial = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
        const auto alike = [&view, serial](const Frame& held) {
            return held.serial == serial && held.view.id == view.id && held.view.projection == view.projection && held.view.port == view.port && held.view.dark == view.dark
                   && identical(std::array{held.view.dpi, held.view.point_size}, std::array{view.dpi, view.point_size});
        };
        const bool same_frame = evaluation.frame.transform(alike).value_or(false);
        const Clock::time_point at = same_frame ? evaluation.frame->at : now;
        const bool stale = !same_frame || evaluation.frame->list_revision != list.revision;
        const auto advanced = [&] -> Evaluation& {
            refresh(list, evaluation, view, at).frame = Frame{.view = view, .at = at, .list_revision = list.revision, .serial = serial};
            evaluation.sighted.reset();
            return evaluation;
        };
        return stale ? advanced() : evaluation;
    });
}

auto take(const List_snapshot& list, Evaluation& evaluation, const View& view) -> void {
    const ON_Interval across{static_cast<double>(view.port.left), static_cast<double>(view.port.right)};
    const ON_Interval down{static_cast<double>(view.port.top), static_cast<double>(view.port.bottom)};
    const Rows& rows = *list.rows;
    const auto inside = [&](const ON_2dPoint& at) { return across.Includes(at.x) && down.Includes(at.y); };
    std::ranges::for_each(rows.anchors, [&](std::uint32_t part) {
        Placement& placed = evaluation.placements[part];
        placed.fits = placed.frame.ahead && belongs_to(rows.parts[part], view.id) && screen_point(view.device, placed.frame.origin).transform(inside).value_or(false);
    });
    const auto fits = [&](std::uint32_t part) { return evaluation.placements[part].fits; };
    const auto decided = [&](const auto& place) { return fits(place.front()) != fits(place.back()); };
    std::ranges::for_each(rows.places | std::views::filter(decided), [&](const auto& place) {
        const bool changed = fits(place.back()) ? evaluation.taken.insert(place).second : evaluation.taken.erase(place) != 0U;
        evaluation.revision += changed ? 1U : 0U;
    });
}

auto sight(const List& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void {
    const Rows& rows = *list.rows;
    const auto measured = [&](const Frame& frame) -> std::optional<const Frame&> {
        const auto revision = evaluation.revision;
        std::ranges::for_each(rows.sighted, [&](std::uint32_t part) {
            Placement& placement = evaluation.placements[part];
            const bool seen = viewport::seen(pipeline, placement.frame.origin);
            evaluation.revision += std::exchange(placement.seen, seen) == seen ? 0U : 1U;
        });
        return evaluation.revision != revision ? std::optional<const Frame&>{frame} : std::nullopt;
    };
    const auto changed =
        evaluation.frame.and_then([&](const Frame& frame) { return evaluation.complete || std::exchange(evaluation.sighted, frame.serial) == frame.serial ? std::nullopt : measured(frame); });
    std::ranges::for_each(changed, [&](const Frame& frame) { resolve(list, evaluation, frame.view, rows.sighting, frame.at); });
}

auto evaluation_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation& {
    const std::optional<Evaluation&> prepared = prepare_frame(list, pipeline, now);
    return prepared ? *prepared : viewless(list, now);
}

auto viewless(List& list, Clock::time_point now) -> Evaluation& {
    return prepare(list,
        View{
            .projection = {.camera = ON_Xform::IdentityTransformation, .device = {}, .clip = ON_Xform::IdentityTransformation},
            .device = ON_Xform::IdentityTransformation,
            .local = ON_Xform::IdentityTransformation,
            .dpi = 1.0
        },
        now);
}

}
