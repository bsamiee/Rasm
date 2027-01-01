#include "evaluations.hxx"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <list>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include <boost/scope/scope_exit.hpp>
#include <boost/scope/scope_fail.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "rhino/identities.h"
#include "rhino/viewport/displays.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/drawing/views.hxx"
#include "rhino/widgets/primitives/shapes.hxx"
#include "rhino/widgets/text/formats.hxx"
#include "rhino/widgets/text/labels.hxx"

#include "display_lists.h"
#include "display_lists.hxx"
#include "motions.hxx"
#include "rows.hxx"
#include "scalars.hxx"

using data::outcomes::borrowed;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [EVALUATIONS]

auto crowd(const List& list, Evaluation& evaluation, const View& view, Clock::time_point now) -> void {
    const Rows& rows = *list.rows;
    auto& standings = evaluation.standings;
    std::ranges::for_each(standings, [&](const auto& held) { evaluation.placements[held.part].crowded = false; });
    const auto standing = [&](std::uint32_t part) {
        const Reader reader{list, evaluation, part};
        const rhino_part& row = reader.row();
        const auto& facts = rows.facts[part];
        const Part_frame& frame = reader.placement().frame;
        const auto presents = [&](std::uint32_t member) {
            const auto& authored = rows.parts[member];
            return !list.marked[member].hidden && belongs_to(authored, view.id) && (!evaluation.complete || outputs(authored));
        };
        const bool drawn = part == row.group && frame.ahead && belongs_to(row, view.id) && evaluate(reader, row.shown) > 0.0 && std::ranges::any_of(facts.members, presents);
        const auto placed = [&] {
            const ON_3dPoint origin = facts.points.size() == 1U ? frame.sized * place_of(reader, *as<rhino_place>(rows.primitives[facts.points.front()])) : frame.origin;
            return screen_point(evaluation.screen, origin).transform([&](const ON_2dPoint& at) {
                const Resolved_style style = resolved_style_of(reader, now);
                const double radius = 0.5 * (facts.points.empty() ? style.width : style.extent) + (visible(style.halo) ? style.halo_width : 0.0);
                return Evaluation::Standing{
                    .at = at, .depth = -(view.projection.camera * origin).z, .radius = std::max(style.row.get().pickbox_radius, radius), .part = part, .rank = row.rank, .waits = !engaged(reader)
                };
            });
        };
        return drawn ? placed() : std::nullopt;
    };
    standings.assign_range(rows.ranked | std::views::transform(standing) | std::views::join);
    std::ranges::sort(standings, {}, [&](const auto& held) { return std::tuple{held.waits, held.rank, held.depth, rows.parts[held.part].id, held.part}; });
    ON_RTree stronger;
    std::ranges::for_each(std::views::indices(standings.size()), [&](std::size_t index) {
        const auto& held = standings[index];
        const ON_2dVector reach{held.radius, held.radius};
        const ON_BoundingBox box{held.at - reach, held.at + reach};
        const auto crosses = [&](std::size_t other) {
            const double distance = standings[other].radius + held.radius;
            return standings[other].at.DistanceToSquared(held.at) < distance * distance;
        };
        const bool crowded = held.waits && (any_overlap(stronger, box, crosses) || (held.rank > 1U && faces_eye(Reader{list, evaluation, held.part})));
        evaluation.placements[held.part].crowded = crowded;
        const auto standing_box = borrowed(crowded ? nullptr : &box);
        std::ranges::for_each(standing_box, [&](const ON_BoundingBox& shown) { stronger.Insert2d(shown.m_min, shown.m_max, static_cast<int>(index)); });
    });
}

auto sample_values(const List_snapshot& list, Evaluation& evaluation, Clock::time_point now) -> void {
    const auto timed_alike = [](const Value& left, const Value& right) static {
        return (left.duration == 0.0 && right.duration == 0.0) || (identical(left.duration, right.duration) && left.changed == right.changed && identical(left.transition, right.transition));
    };
    const auto sampled = [&](std::span<const Value> alike) {
        const Value& first = alike.front();
        const auto time = evaluation.complete ? std::nullopt : progress(first.transition, first.duration, first.changed, now);
        evaluation.components.append_range(alike | std::views::transform([time](const Value& value) { return value.at(time); }));
    };
    evaluation.components.clear();
    evaluation.components.reserve(list.values.size());
    std::ranges::for_each(std::span<const Value>{list.values} | std::views::chunk_by(timed_alike), sampled);
    evaluation.sampled_revision = list.revision;
}

auto build_ghost(const List& list, Evaluation& evaluation, const View& view, std::uint32_t held) -> void {
    const Reader ghost{list, evaluation, held, Source::initial};
    const rhino_range ghosted = style_of(ghost, ghost.row().style).ghosted_opacity > 0.0 ? ghost.row().primitives : rhino_range{};
    evaluation.ghosted.resize(ghosted.count);
    evaluation.ghost = ghosted.count == 0U ? Part_frame{} : part_frame_of(ghost, view);
    std::ranges::for_each(indices_of(ghosted), [&ghost](std::uint32_t primitive) { build(ghost, primitive); });
}

auto evaluate_parts(const List& list, Evaluation& evaluation, const View& view, const Refresh_rows& due, Clock::time_point now) -> Evaluation& {
    const Rows& rows = *list.rows;
    const auto reader_at = [&](std::uint32_t part) { return Reader{list, evaluation, part}; };
    evaluation.refreshes += 1U;
    evaluation.bounds.reset();
    crowd(list, evaluation, view, now);
    const auto admits = [&](std::uint32_t part) { return !evaluation.complete || outputs(rows.parts[part]); };
    std::ranges::for_each(due.presences, [&](std::uint32_t part) { show(reader_at(part), view, now); });
    std::ranges::for_each(due.primitives | std::views::filter([&](std::uint32_t primitive) { return admits(rows.owners[primitive]); }),
        [&](std::uint32_t primitive) { build(reader_at(rows.owners[primitive]), primitive); });
    const auto held = evaluation.complete ? std::nullopt : list.interaction.held();
    std::ranges::for_each(held, std::bind_front(build_ghost, std::cref(list), std::ref(evaluation), std::cref(view)));
    evaluation.at = now;
    return evaluation;
}

auto interaction_in(const Interaction& shared, unsigned int viewport) -> Interaction {
    const bool hovers = shared.hovered.visible_in(viewport);
    return {
        .pointer = shared.pointer,
        .station = hovers ? shared.station : std::nullopt,
        .modifiers = shared.modifiers,
        .hovered = hovers ? shared.hovered : Interaction::Target{},
        .focused = shared.focused.visible_in(viewport) ? shared.focused : Interaction::Target{},
        .pressed = shared.pressed
    };
}

auto refresh(List& list, Evaluation& evaluation, const View& view, Clock::time_point now, bool advances, std::optional<Frame> frame = {}) -> Evaluation& {
    const auto failed = boost::scope::make_scope_fail([&evaluation] noexcept {
        evaluation.frame.reset();
        evaluation.refreshed.reset();
        evaluation.prepared.reset();
    });
    const Rows& rows = *list.rows;
    const ON_Xform& model = frame ? frame->model : ON_Xform::IdentityTransformation;
    const bool viewed = !evaluation.view.matches(view) || model != (evaluation.frame ? evaluation.frame->model : ON_Xform::IdentityTransformation);
    const bool different_view = evaluation.view.id != view.id || evaluation.view.document != view.document;
    const auto transformed = model.IsIdentity() ? std::nullopt : std::optional{view_in(view, model)};
    const View& projected = transformed ? *transformed : view;
    evaluation.frame = std::move(frame);
    evaluation.view = view;
    evaluation.dpi = view.dpi * rows.scale;
    evaluation.dark = view.dark;
    evaluation.unproject =
        projected.local
        * ON_Xform::TranslationTransformation(ON_3dVector{static_cast<double>(std::min(view.port.left, view.port.right)), static_cast<double>(std::min(view.port.top, view.port.bottom)), 0.0})
        * ON_Xform::DiagonalTransformation(std::abs(view.port.Width()), std::abs(view.port.Height()), 1.0);
    evaluation.screen = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0) * projected.device;
    evaluation.pinned_depth =
        view.viewport
            .transform([&view](const ON_Viewport& camera) { return (view.device * (camera.CameraLocation() - std::midpoint(camera.FrustumNear(), camera.FrustumFar()) * camera.CameraZ())).z; })
            .value_or(0.0);
    const Values_key key{
        .lettering = {.defined = list.defined, .formatting = formatting_of(document_of(view), format_space(view.serial)), .dark = view.dark},
        .revision = list.revision,
        .tick = !evaluation.complete && is_animating(list, evaluation, now) ? now.time_since_epoch().count() : Clock::rep{},
        .sizes = {evaluation.dpi, view.point_size}
    };
    const auto prior = std::exchange(evaluation.refreshed, key);
    const bool redefined = !prior || prior->lettering.defined != list.defined || different_view;
    const bool revaluing = redefined || *prior != key;
    const Interaction interaction = evaluation.complete ? Interaction{} : interaction_in(list.interaction, view.serial);
    const auto resolved = [&](const Refresh_rows& due) -> Evaluation& {
        const auto frozen = [&] {
            auto snapshot = std::make_shared<List_snapshot>(list.snapshot());
            snapshot->interaction = interaction;
            return snapshot;
        };
        const bool retained = evaluation.prepared && evaluation.prepared->interaction == interaction && evaluation.prepared->settled == list.settled;
        evaluation.prepared = !view.viewport ? nullptr : retained ? evaluation.prepared : frozen();
        evaluation.revision += 1U;
        std::ranges::for_each(due.frames, [&](std::uint32_t part) { evaluation.placements[part].frame = part_frame_of(Reader{list, evaluation, part}, projected); });
        const auto revision = evaluation.revision;
        take(list, evaluation, projected);
        return evaluate_parts(list, evaluation, projected, !redefined && revision != evaluation.revision ? rows.valued : due, now);
    };
    const auto revalued = [&](const Refresh_rows& due) -> Evaluation& {
        evaluation.prepared.reset();
        sample_values(list, evaluation, now);
        evaluation.fading = false;
        const bool accepted = advances && !evaluation.complete && now >= list.sampled_at;
        const auto observed = borrowed(accepted ? &list : nullptr);
        std::ranges::for_each(observed, [&](List& live) {
            live.sampled_at = now;
            std::ranges::copy(evaluation.components, (live.values | std::views::transform(&Value::current)).begin());
        });
        std::ranges::for_each(indices_of(rows.parts), [&](std::uint32_t part) {
            const rhino_style_state state = state_of(list, part, interaction, evaluation.components);
            Placement& placed = evaluation.placements[part];
            std::ranges::for_each(observed, [&](List& live) {
                const auto current = interaction.hovered.part == live.interaction.hovered.part ? state : state_of(live, part, live.interaction, evaluation.components);
                change_state(live, part, prior ? live.changes[part].to : current, current, now);
            });
            placed.state = state;
            const Reader reader{list, evaluation, part};
            placed.previous_state = evaluation.complete ? state : list.changes[part].from;
            placed.entry = evaluation.complete ? 1.0 : entry_of(reader, style_of(reader, rows.parts[part].style), state, now).value_or(1.0);
        });
        return resolved(due);
    };
    const auto defined = [&] -> Evaluation& {
        std::erase_if(evaluation.taken, [&](const auto& place) { return !rows.places.contains(place); });
        return revalued(rows.defined);
    };
    const auto renewed = [&] -> Evaluation& {
        const auto shown = !evaluation.complete && !evaluation.measuring && evaluation.read_level == 0U ? list.evaluation(view.serial) : std::nullopt;
        const bool shared = shown && &*shown != &evaluation && shown->view.id == view.id && shown->view.document == view.document;
        const auto inherited = [&] { return std::pair{shown->choices(), shown->taken}; };
        auto decisions = shared ? std::optional{inherited()} : different_view ? std::optional{decltype(inherited()){}} : std::nullopt;
        std::ranges::for_each(decisions, [&evaluation](auto& next) {
            std::tie(evaluation.chosen, evaluation.taken) = std::move(next);
            evaluation.candidates.clear();
        });
        return redefined ? defined() : revaluing ? revalued(rows.valued) : resolved(rows.viewed);
    };
    return revaluing || viewed ? renewed() : evaluation;
}

struct Workspaces {
    std::reference_wrapper<List> owner;
    std::size_t level;
    std::reference_wrapper<std::list<Evaluation>> evaluations;
    unsigned int viewport;
    bool complete;
    bool measuring;

    Workspaces(List& list [[clang::lifetimebound]], unsigned int serial, bool output, bool measure)
        : owner{list},
          level{list.read_depth() > 1U ? list.read_depth() : 0U},
          evaluations{
              level != 0U ? list.nested_evaluations
              : measure   ? list.measurements
                          : list.evaluations
          },
          viewport{serial},
          complete{output},
          measuring{measure} {}

    auto slots() const {
        return evaluations.get()
               | std::views::filter([this](const Evaluation& held) { return held.viewport == viewport && held.complete == complete && held.measuring == measuring && held.read_level == level; });
    }

    auto acquire() const -> Evaluation& {
        auto matching = slots();
        const auto available = std::ranges::find_if(matching, [](const Evaluation& held) static { return !held.published; });
        Evaluation& working =
            available != matching.end() ? *available : evaluations.get().emplace_back(Evaluation{.read_level = level, .viewport = viewport, .complete = complete, .measuring = measuring});
        const auto sized = [&] -> Evaluation& {
            const Rows& source = *owner.get().rows;
            working.memos.resize(source.programs.size());
            working.stack.resize(std::max(source.stack, std::size_t{1}));
            working.placements.assign(source.parts.size(), Placement{});
            working.standings.clear();
            working.built.resize(source.primitives.size());
            working.tracks.resize(source.tracks.size());
            working.readouts.resize(source.parts.size());
            return working;
        };
        return working.refreshed && working.refreshed->lettering.defined == owner.get().defined ? working : sized();
    }
};

auto frame_of(const CRhinoDisplayPipeline& pipeline, Clock::time_point at) -> Frame {
    return {
        .at = at,
        .serial = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber(),
        .pipeline = pipeline.RuntimeSerialNumber(),
        .model = pipeline.ModelTransform(),
        .sections = viewport::clip_planes(pipeline) | std::ranges::to<std::vector>()
    };
}

}

auto evaluation_for(List& list, unsigned int viewport, bool complete) -> Evaluation& { return Workspaces{list, viewport, complete, false}.acquire(); }

auto prepare(List& list, const View& view, Clock::time_point now) -> Evaluation& {
    const bool measured = view.serial != 0U;
    Evaluation& evaluation = Workspaces{list, view.serial, false, measured}.acquire();
    return refresh(list, evaluation, view, now, !measured && evaluation.read_level == 0U);
}

auto prepare_frame(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now, bool measuring) -> std::optional<Evaluation&> {
    const bool complete = viewport::output_pass(pipeline);
    return view_of(pipeline).and_then([&](const View& view) -> std::optional<Evaluation&> {
        Frame frame = frame_of(pipeline, now);
        const auto same_frame = [&](const Evaluation& held) { return held.frame && held.frame->serial == frame.serial && held.frame->pipeline == frame.pipeline && held.view.matches(view); };
        const Workspaces work{list, view.serial, complete, measuring};
        auto matching = work.slots() | std::views::filter(same_frame);
        const auto current = std::ranges::find_if(matching,
            [&](const Evaluation& held) { return held.frame->model == frame.model && held.frame->sections == frame.sections && held.refreshed && held.refreshed->revision == list.revision; });
        const auto advanced = [&] -> Evaluation& {
            frame.at = matching.empty() ? now : matching.front().frame->at;
            Evaluation& evaluation = work.acquire();
            const auto at = frame.at;
            refresh(list, evaluation, view, at, !measuring && evaluation.read_level == 0U, std::move(frame));
            evaluation.sighted.reset();
            return evaluation;
        };
        return current != matching.end() ? *current : advanced();
    });
}

auto publish(List& list, Evaluation& evaluation) -> void {
    const auto publication = borrowed(evaluation.prepared && !evaluation.complete && !evaluation.measuring && evaluation.read_level == 0U && !evaluation.published ? &evaluation : nullptr);
    std::ranges::for_each(publication, [&](Evaluation& shown) {
        const auto previous = list.evaluation(shown.viewport);
        std::ranges::for_each(previous, [](Evaluation& held) static { held.published.reset(); });
        shown.published = shown.prepared;
    });
}

auto take(const List_snapshot& list, Evaluation& evaluation, const View& view) -> void {
    const auto [left, right] = std::minmax(view.port.left, view.port.right);
    const auto [top, bottom] = std::minmax(view.port.top, view.port.bottom);
    const ON_Interval across{static_cast<double>(left), static_cast<double>(right)};
    const ON_Interval down{static_cast<double>(top), static_cast<double>(bottom)};
    const Rows& rows = *list.rows;
    const auto inside = [&](const ON_2dPoint& at) { return across.Includes(at.x) && down.Includes(at.y); };
    std::ranges::for_each(rows.anchors, [&](std::uint32_t part) {
        Placement& placed = evaluation.placements[part];
        placed.fits = (!evaluation.complete || outputs(rows.parts[part])) && placed.frame.ahead && belongs_to(rows.parts[part], view.id)
                      && screen_point(view.device, placed.frame.origin).transform(inside).value_or(false);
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
        const auto origins = rows.sighted | std::views::transform([&](std::uint32_t part) { return evaluation.placements[part].frame.origin; }) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::zip(rows.sighted, viewport::seen(pipeline, origins)), [&](const auto& answer) {
            const auto [part, seen] = answer;
            evaluation.revision += std::exchange(evaluation.placements[part].seen, seen) == seen ? 0U : 1U;
        });
        return evaluation.revision != revision ? std::optional<const Frame&>{frame} : std::nullopt;
    };
    const auto changed =
        evaluation.frame.and_then([&](const Frame& frame) { return evaluation.complete || std::exchange(evaluation.sighted, frame.serial) == frame.serial ? std::nullopt : measured(frame); });
    std::ranges::for_each(changed, [&](const Frame& frame) {
        const auto refreshed = [&](const View& view) { evaluate_parts(list, evaluation, view, rows.sighting, frame.at); };
        frame.model.IsIdentity() ? refreshed(evaluation.view) : refreshed(view_in(evaluation.view, frame.model));
    });
}

auto evaluation_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation& {
    const auto view = view_of(pipeline);
    return view ? refresh(list, Workspaces{list, view->serial, false, true}.acquire(), *view, now, true) : viewless(list, now);
}

auto viewless(List& list, Clock::time_point now) -> Evaluation& {
    return prepare(list, View{.projection = {.camera = ON_Xform::IdentityTransformation}, .device = ON_Xform::IdentityTransformation, .local = ON_Xform::IdentityTransformation, .dpi = 1.0}, now);
}

auto shown_in(List& list, const CRhinoViewport& viewport, std::optional<Clock::time_point> unseen, View_source source) -> std::optional<Evaluation&> {
    const auto pipeline = screen_pipeline_of(viewport);
    const auto displayed = [&](const View& view) -> std::optional<Evaluation&> {
        const auto held = list.evaluation(view.serial);
        const auto at = source == View_source::published ? std::nullopt : unseen.or_else([&] { return held.transform([](const Evaluation& previous) static { return previous.at; }); });
        return held && held->published && held->frame && held->frame->pipeline == pipeline->RuntimeSerialNumber() && held->view.matches(view)
                   ? held
                   : at.transform([&](Clock::time_point now) -> Evaluation& { return prepare(list, view, now); });
    };
    const auto measured = [&] -> std::optional<Evaluation&> {
        const ON_Viewport& camera = viewport.VP();
        const auto current = [&](const Evaluation& sample) {
            const View& view = sample.view;
            return !sample.complete && !sample.frame && sample.prepared && view.serial == viewport.RuntimeSerialNumber() && view.id == viewport.ViewportId()
                   && view.document == viewport.DocumentRuntimeSerialNumber() && view.viewport && view.viewport->ViewProjectionContentHash() == camera.ViewProjectionContentHash()
                   && view.viewport->ClipModXform() == camera.ClipModXform();
        };
        return data::outcomes::find(list.measurements, current).transform([&](const Evaluation& held) -> Evaluation& { return prepare(list, held.view, unseen.value_or(held.at)); });
    };
    return pipeline.and_then(view_of).and_then(displayed).or_else([&] { return source == View_source::sampled && viewport.DisplayPipeline() == nullptr ? measured() : std::nullopt; });
}

// --- [CHOICES]

auto Evaluation::accepted_choices() const -> std::optional<decltype(chosen)> {
    const auto accepted = [&] {
        decltype(chosen) options;
        std::ranges::for_each(candidates | std::views::filter([](const Candidate& candidate) static { return candidate.verdict == Verdict::accepted; }),
            [&](const Candidate& candidate) { std::ranges::for_each(candidate.chosen, [&](std::uint32_t option) { options.insert_or_assign(candidate_key_of(candidate), option); }); });
        return options;
    };
    return candidates.empty() ? std::nullopt : std::optional{accepted()};
}

auto Evaluation::choices() const -> decltype(chosen) { return accepted_choices().value_or(chosen); }

auto Evaluation::remember() -> void {
    std::ranges::for_each(accepted_choices(), [this](decltype(chosen)& options) { chosen = std::move(options); });
    candidates.clear();
}

// --- [STATES]

auto is_animating(const List_snapshot& list, const Evaluation& evaluation, Clock::time_point now) -> bool { return now < list.settled || evaluation.fading; }

}
