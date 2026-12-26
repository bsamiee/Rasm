#include "rhino/interactive/scene/evaluations.hpp"

#include <boost/scope/scope_fail.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/interactive/hosts/overlay.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/identities.h"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::scene {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr auto channel_stages = values::Correspondence{
    values::Row{.encoded = CSupportChannels::SC_DRAWBACKGROUND, .decoded = rhino_pipeline_stage_flags_background},
    values::Row{.encoded = CSupportChannels::SC_PREDRAWMIDDLEGROUND, .decoded = rhino_pipeline_stage_flags_middleground},
    values::Row{.encoded = CSupportChannels::SC_PREDRAWOBJECTS, .decoded = rhino_pipeline_stage_flags_middleground},
    values::Row{.encoded = CSupportChannels::SC_PREDRAWTRANSPARENTOBJECTS, .decoded = rhino_pipeline_stage_flags_middleground},
    values::Row{.encoded = CSupportChannels::SC_POSTDRAWOBJECTS, .decoded = rhino_pipeline_stage_flags_middleground},
    values::Row{.encoded = CSupportChannels::SC_DRAWFOREGROUND, .decoded = rhino_pipeline_stage_flags_foreground},
    values::Row{.encoded = CSupportChannels::SC_DRAWOVERLAY, .decoded = rhino_pipeline_stage_flags_overlays},
    values::Row{.encoded = CSupportChannels::SC_POSTPROCESSFRAMEBUFFER, .decoded = rhino_pipeline_stage_flags_post_process}
};

}

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Decisions {
    decltype(Evaluation::chosen) chosen{};
    decltype(Evaluation::taken) taken{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EVALUATIONS]

namespace {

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
            return !list.marked[member].hidden && belongs_to(authored, view.id) && (!evaluation.complete || outputs(rows, authored));
        };
        const bool drawn = part == row.group && frame.ahead && belongs_to(row, view.id) && evaluate(reader, row.shown) > 0.0 && std::ranges::any_of(facts.members, presents);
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
    std::ranges::sort(standings, {}, [&](const auto& held) { return std::tuple{held.waits, held.rank, held.depth, rows.parts[held.part].id, held.part}; });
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
    const auto drawn = [&ghost](std::uint32_t primitive) { return !is_shape<Aperture_marker>(ghost.rows().primitives[primitive]); };
    std::ranges::for_each(indices_of(ghosted) | std::views::filter(drawn), [&ghost](std::uint32_t primitive) { build(ghost, primitive); });
}

auto resolve(const List& list, Evaluation& evaluation, const View& view, const Refresh_rows& due, Clock::time_point now) -> Evaluation& {
    const Rows& rows = *list.rows;
    const auto reader_at = [&](std::uint32_t part) { return Reader{list, evaluation, part}; };
    evaluation.refreshes += 1U;
    evaluation.bounds.reset();
    crowd(list, evaluation, view, now);
    const auto admits = [&](std::uint32_t part) { return !evaluation.complete || outputs(rows, rows.parts[part]); };
    std::ranges::for_each(due.presences, [&](std::uint32_t part) { show(reader_at(part), view, now); });
    std::ranges::for_each(due.primitives | std::views::filter([&](std::uint32_t primitive) { return admits(rows.owners[primitive]); }),
        [&](std::uint32_t primitive) { build(reader_at(rows.owners[primitive]), primitive); });
    const auto held = evaluation.complete ? std::nullopt : list.interaction.held();
    std::ranges::for_each(held, std::bind_front(build_ghost, std::cref(list), std::ref(evaluation), std::cref(view)));
    evaluation.at = now;
    return evaluation;
}

auto decisions_for(List& list, const Evaluation& evaluation, const View& view, bool different_view) -> std::optional<Decisions> {
    const auto shown = !evaluation.complete && !evaluation.measuring && evaluation.read_level == 0U ? list.evaluation(view.serial) : std::nullopt;
    const bool shared = shown && &*shown != &evaluation && shown->view.id == view.id && shown->view.document == view.document;
    return shared ? std::optional{Decisions{.chosen = shown->choices(), .taken = shown->taken}} : different_view ? std::optional{Decisions{}} : std::nullopt;
}

auto interaction_in(const Interaction& shared, unsigned int viewport) -> Interaction {
    const auto elsewhere = [viewport](unsigned int stated) { return stated != 0U && stated != viewport; };
    const bool hovers_elsewhere = elsewhere(shared.hover_viewport);
    const bool focuses_elsewhere = elsewhere(shared.focus_viewport);
    return {
        .pointer = shared.pointer,
        .station = hovers_elsewhere ? std::nullopt : shared.station,
        .modifiers = shared.modifiers,
        .hovered = hovers_elsewhere ? std::nullopt : shared.hovered,
        .hover_viewport = hovers_elsewhere ? 0U : shared.hover_viewport,
        .focused = focuses_elsewhere ? std::nullopt : shared.focused,
        .focus_viewport = focuses_elsewhere ? 0U : shared.focus_viewport,
        .pressed = shared.pressed
    };
}

auto refresh(List& list, Evaluation& evaluation, const View& view, Clock::time_point now, bool advances) -> Evaluation& {
    const auto failed = boost::scope::make_scope_fail([&evaluation] noexcept {
        evaluation.refreshed.reset();
        evaluation.prepared.reset();
    });
    const Rows& rows = *list.rows;
    const bool viewed = !evaluation.view.matches(view);
    const bool different_view = evaluation.view.id != view.id || evaluation.view.document != view.document;
    evaluation.view = view;
    evaluation.dpi = view.dpi * rows.scale;
    evaluation.dark = view.dark;
    evaluation.unproject =
        view.local
        * ON_Xform::TranslationTransformation(ON_3dVector{static_cast<double>(std::min(view.port.left, view.port.right)), static_cast<double>(std::min(view.port.top, view.port.bottom)), 0.0})
        * ON_Xform::DiagonalTransformation(std::abs(view.port.Width()), std::abs(view.port.Height()), 1.0);
    evaluation.screen = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0) * view.device;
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
            List_snapshot snapshot = list.snapshot();
            snapshot.interaction = interaction;
            return std::make_shared<const List_snapshot>(std::move(snapshot));
        };
        evaluation.prepared = view.viewport ? frozen() : nullptr;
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
        const bool accepted = advances && !evaluation.complete && now >= list.sampled_at;
        const auto observed = values::borrowed(accepted ? &list : nullptr);
        std::ranges::for_each(observed, [&](List& live) {
            live.sampled_at = now;
            std::ranges::copy(evaluation.components, (live.values | std::views::transform(&Value::current)).begin());
        });
        std::ranges::for_each(indices_of(rows.parts), [&](std::uint32_t part) {
            const rhino_style_state state = state_of(list, part, interaction, evaluation.components);
            Placement& placed = evaluation.placements[part];
            std::ranges::for_each(observed, [&](List& live) {
                const auto current = interaction.hovered == live.interaction.hovered ? state : state_of(live, part, live.interaction, evaluation.components);
                record(live, part, prior ? live.changes[part].to : current, current, now);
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
        evaluation.prepared.reset();
        std::ranges::for_each(decisions_for(list, evaluation, view, different_view), [&evaluation](Decisions& held) {
            evaluation.chosen = std::move(held.chosen);
            evaluation.taken = std::move(held.taken);
            evaluation.candidates.clear();
        });
        return redefined ? defined() : revaluing ? revalued(rows.valued) : resolved(rows.viewed);
    };
    return revaluing || viewed ? renewed() : evaluation;
}

auto evaluations_of(List& list, bool measuring) -> std::list<Evaluation>& { return list.read_depth() > 1U ? list.nested_evaluations : measuring ? list.measurements : list.evaluations; }

auto slots_of(List& list, unsigned int viewport, bool complete, bool measuring) {
    const auto level = list.read_depth() > 1U ? list.read_depth() : 0U;
    return evaluations_of(list, measuring)
           | std::views::filter([=](const Evaluation& held) { return held.viewport == viewport && held.complete == complete && held.measuring == measuring && held.read_level == level; });
}

auto workspace(List& list, unsigned int viewport, bool complete, bool measuring) -> Evaluation& {
    const Rows& rows = *list.rows;
    auto slots = slots_of(list, viewport, complete, measuring);
    const auto available = std::ranges::find_if(slots, [](const Evaluation& held) static { return !held.published; });
    Evaluation& working = available != slots.end()
                              ? *available
                              : evaluations_of(list, measuring)
                                    .emplace_back(Evaluation{.read_level = list.read_depth() > 1U ? list.read_depth() : 0U, .viewport = viewport, .complete = complete, .measuring = measuring});
    const auto sized = [&] -> Evaluation& {
        working.memos.resize(rows.programs.size());
        working.stack.resize(std::max(rows.stack, std::size_t{1}));
        working.placements.assign(rows.parts.size(), Placement{});
        working.standings.clear();
        working.built.resize(rows.primitives.size());
        working.tracks.resize(rows.rails.size());
        working.readouts.resize(rows.parts.size());
        return working;
    };
    return working.refreshed && working.refreshed->lettering.defined == list.defined ? working : sized();
}

auto frame_of(const CRhinoDisplayPipeline& pipeline, Clock::time_point at) -> Frame {
    return {
        .at = at,
        .serial = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber(),
        .pipeline = pipeline.RuntimeSerialNumber(),
        .model = pipeline.ModelTransform(),
        .sections = clip_planes(pipeline) | std::ranges::to<std::vector>()
    };
}

auto in_frame(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now, bool complete, bool measuring) -> std::optional<Evaluation&> {
    return view_of(pipeline).and_then([&](const View& view) -> std::optional<Evaluation&> {
        Frame frame = frame_of(pipeline, now);
        auto slots = slots_of(list, view.serial, complete, measuring);
        const auto same_frame = [&](const Evaluation& held) { return held.frame && held.frame->serial == frame.serial && held.frame->pipeline == frame.pipeline && held.view.matches(view); };
        const auto current = std::ranges::find_if(slots, [&](const Evaluation& held) {
            return same_frame(held) && held.frame->model == frame.model && held.frame->sections == frame.sections && held.refreshed && held.refreshed->revision == list.revision;
        });
        const auto prior = std::ranges::find_if(slots, [](const Evaluation& held) static { return !held.apertures.empty(); });
        const auto* const channel = pipeline.ChannelAttrs();
        const bool retained = channel != nullptr && channel->m_nActiveChannel == CSupportChannels::SC_DRAWOVERLAY && !channel->m_bFramebufferCleared;
        const auto carried = [&] {
            auto batches = std::exchange(prior->apertures, {});
            const bool same_view = prior->frame && prior->frame->pipeline == frame.pipeline && prior->view.matches(view) && prior->prepared && prior->prepared->defined == list.defined;
            const bool same_buffer = same_view && prior->frame->serial == frame.serial;
            const bool carries = same_view && retained;
            std::erase_if(batches, [=](const Aperture_batch& batch) { return !same_buffer && (!carries || batch.stage == rhino_pipeline_stage_flags_overlays); });
            return batches;
        };
        const auto advanced = [&] -> Evaluation& {
            const auto existing = std::ranges::find_if(slots, same_frame);
            frame.at = existing != slots.end() ? existing->frame->at : now;
            Evaluation& evaluation = workspace(list, view.serial, complete, measuring);
            refresh(list, evaluation, view, frame.at, !measuring && evaluation.read_level == 0U).frame = std::move(frame);
            evaluation.sighted.reset();
            return evaluation;
        };
        auto apertures = prior == slots.end() ? std::vector<Aperture_batch>{} : carried();
        Evaluation& evaluation = current != slots.end() ? *current : advanced();
        evaluation.apertures = std::move(apertures);
        return evaluation;
    });
}

}

auto View::matches(const View& other) const -> bool {
    return serial == other.serial && id == other.id && document == other.document && projection == other.projection && device == other.device && local == other.local && port == other.port
           && dark == other.dark && viewport.has_value() == other.viewport.has_value() && identical(std::array{dpi, point_size}, std::array{other.dpi, other.point_size});
}

auto document_of(const View& view) -> std::optional<const CRhinoDoc&> { return values::borrowed<const CRhinoDoc>(CRhinoDoc::FromRuntimeSerialNumber(view.document)); }

auto evaluation_for(List& list, unsigned int viewport, bool complete) -> Evaluation& { return workspace(list, viewport, complete, false); }

auto is_animating(const List_snapshot& list, const Evaluation& evaluation, Clock::time_point now) -> bool { return now < list.settled || evaluation.fading; }

auto prepare(List& list, const View& view, Clock::time_point now) -> Evaluation& {
    const bool measured = view.serial != 0U;
    Evaluation& evaluation = workspace(list, view.serial, false, measured);
    evaluation.frame.reset();
    return refresh(list, evaluation, view, now, !measured && evaluation.read_level == 0U);
}

auto output_pass(const CRhinoDisplayPipeline& pipeline) -> bool { return pipeline.RequiresCompleteDraw() || pipeline.InViewCapture() || CRhinoPrintInfo::GetActiveDrawPrintInfo() != nullptr; }

auto screen_pipeline_of(const CRhinoViewport& viewport) -> std::optional<CRhinoDisplayPipeline&> {
    return values::borrowed(viewport.DisplayPipeline()).and_then([&](CRhinoDisplayPipeline& pipeline) {
        const auto active = rhino::viewport::active_viewport_of(pipeline);
        return values::borrowed(active && &*active == &viewport && !output_pass(pipeline) ? &pipeline : nullptr);
    });
}

auto prepare_frame(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> std::optional<Evaluation&> { return in_frame(list, pipeline, now, output_pass(pipeline), false); }

auto prepare_bounds(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> std::optional<Evaluation&> { return in_frame(list, pipeline, now, output_pass(pipeline), true); }

auto publish(List& list, Evaluation& evaluation) -> void {
    const auto publication = values::borrowed(evaluation.prepared && !evaluation.complete && evaluation.read_level == 0U && !evaluation.published ? &evaluation : nullptr);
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
        placed.fits = (!evaluation.complete || outputs(rows, rows.parts[part])) && placed.frame.ahead && belongs_to(rows.parts[part], view.id)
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
    std::ranges::for_each(changed, [&](const Frame& frame) { resolve(list, evaluation, evaluation.view, rows.sighting, frame.at); });
}

auto evaluation_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation& {
    const auto view = view_of(pipeline);
    return view ? refresh(list, workspace(list, view->serial, false, true), *view, now, true) : viewless(list, now);
}

auto viewless(List& list, Clock::time_point now) -> Evaluation& {
    return prepare(list, View{.projection = {.camera = ON_Xform::IdentityTransformation}, .device = ON_Xform::IdentityTransformation, .local = ON_Xform::IdentityTransformation, .dpi = 1.0}, now);
}

// --- [APERTURES]

namespace {

auto port_origin(const View& view) -> ON_2dVector {
    return ON_2dVector{static_cast<double>(std::min(view.port.left, view.port.right)), static_cast<double>(std::min(view.port.top, view.port.bottom))};
}

auto viewport_contains(const CRhinoViewport& viewport, const View& view, ON_2dPoint pointer) -> bool {
    const auto [left, right] = std::minmax(view.port.left, view.port.right);
    const auto [top, bottom] = std::minmax(view.port.top, view.port.bottom);
    return pointer.IsValid() && pointer.x >= left && pointer.x < right && pointer.y >= top && pointer.y < bottom && hosts::contains(viewport, ON_2fPoint{pointer});
}

auto usable(const Rows& rows, const rhino_display_aperture& row, std::span<const rhino_display_aperture_vertex> vertices) -> bool {
    const bool world = magic_enum::enum_flags_test(row.flags, rhino_display_aperture_flags_world);
    const bool depth = magic_enum::enum_flags_test(row.flags, rhino_display_aperture_flags_depth);
    const auto vertex = [=](const rhino_display_aperture_vertex& point) {
        const auto source = std::bit_cast<ON_2dPoint>(point.source);
        return std::bit_cast<ON_2dPoint>(point.device).IsValid() && source.IsValid() && ON_IsValidPositiveNumber(point.reciprocal_w) && (!world || std::bit_cast<ON_3dPoint>(point.world).IsValid())
               && (!depth || ON_Interval::ZeroToOne.Includes(point.depth));
    };
    return row.part < rows.parts.size() && rows.parts[row.part].id == row.part_id && row.primitive < rows.primitives.size() && contains(rows.parts[row.part].primitives, row.primitive)
           && is_shape<Aperture_marker>(rows.primitives[row.primitive]) && row.vertices.count >= 3U && holds(vertices.size(), row.vertices) && values::flag_set_of(row.flags)
           && std::ranges::all_of(slice(vertices, row.vertices), vertex);
}

auto sample_apertures(List& list, const CRhinoViewport& viewport, std::optional<ON_2dPoint> pointer, const Selection& selection) -> std::optional<Hit> {
    const auto state = lock_scene(list.state);
    const auto pipeline = screen_pipeline_of(viewport);
    const auto current = pipeline.and_then(view_of);
    const bool live = state && current && hosted(*state, list.handle, viewport, &Host::shows) && !magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden);
    const auto same = [&](const Evaluation& evaluation) {
        return !evaluation.apertures.empty() && evaluation.frame && evaluation.frame->pipeline == pipeline->RuntimeSerialNumber() && evaluation.view.matches(*current) && evaluation.prepared
               && evaluation.prepared->defined == list.defined;
    };
    const bool admitted = live && (!pointer || viewport_contains(viewport, *current, *pointer));
    const auto found = admitted ? std::ranges::find_if(list.evaluations, same) : list.evaluations.end();
    const auto sampled = [&](const Evaluation& shown) {
        const ON_Viewport& camera = *current->viewport;
        const auto offset = port_origin(*current);
        const auto centroid = [](std::span<const rhino_display_aperture_vertex> polygon) static {
            const auto points = polygon | std::views::transform([](const rhino_display_aperture_vertex& vertex) static { return std::bit_cast<ON_2dVector>(vertex.device); });
            return ON_2dPoint{std::ranges::fold_left(points, ON_2dVector::ZeroVector, std::plus{}) / static_cast<double>(polygon.size())};
        };
        const auto depth_point = [&](ON_2dPoint screen, double depth) -> std::optional<ON_3dPoint> {
            ON_Line ray;
            const ON_Interval range{camera.FrustumNear(), camera.FrustumFar()};
            return range.IsIncreasing() && camera.GetFrustumLine(screen.x, screen.y, ray) ? valid(ray.PointAt(range.NormalizedParameterAt(depth))) : std::nullopt;
        };
        const auto exposed = [&](const ON_3dPoint& point) { return rhino::viewport::seen(*pipeline, pipeline->ModelTransform().Inverse() * point); };
        const auto part_range = parts_of(list, selection);
        const auto rank = [](const Hit& hit) static { return std::tuple{hit.passive, hit.priority, hit.distance, hit.depth}; };
        const auto frontmost = [&](std::ranges::input_range auto&& entries, auto sample) {
            const auto winning = [&](const std::optional<Hit>& prior, const std::optional<Hit>& next) { return next && (!prior || rank(*next) < rank(*prior)) ? next : prior; };
            return std::ranges::fold_left(std::forward<decltype(entries)>(entries) | std::views::transform(sample), std::optional<Hit>{}, winning);
        };
        const auto sample_batch = [&](const Aperture_batch& batch) {
            const auto sample = [&](const rhino_display_aperture& row) -> std::optional<Hit> {
                const bool tested = magic_enum::enum_flags_test(row.flags, rhino_display_aperture_flags_depth);
                const bool layer = selection.depth == Depth::every || (selection.depth == Depth::tested) == tested;
                const auto& part = list.rows->parts[row.part];
                const bool input = !selection.inputs || ((*selection.inputs >> std::to_underlying(part.input.kind)) & 1U) != 0U;
                const bool responsive = !selection.responsive || list.rows->facts[row.part].responsive;
                const bool enabled = contains(part_range, row.part) && shown.placements[row.part].shown > 0.0 && !std::ranges::binary_search(selection.culled, row.part) && !is_disabled(list, row.part)
                                     && !list.marked[row.part].hidden;
                const auto sample_at = [&] {
                    const auto polygon = slice(batch.vertices, row.vertices);
                    const ON_2dPoint at = pointer ? *pointer - offset : centroid(polygon);
                    const ON_2dPoint screen = pointer.value_or(at + offset);
                    const auto measured = [&] {
                        return aperture_sample(row, polygon, at, camera).and_then([&](Hit hit) -> std::optional<Hit> {
                            const auto seen = [&] { return hit.contact_world.or_else([&] { return depth_point(screen, hit.depth); }).transform(exposed).value_or(false); };
                            hit.passive = part.input.kind == rhino_input_kind_passive;
                            hit.priority = part.rank == 0U ? std::numeric_limits<std::uint32_t>::max() : part.rank;
                            return !tested || seen() ? std::optional{hit} : std::nullopt;
                        });
                    };
                    return pointer || viewport_contains(viewport, *current, screen) ? measured() : std::nullopt;
                };
                return layer && input && responsive && enabled && belongs_to(part, current->id) ? sample_at() : std::nullopt;
            };
            return frontmost(batch.rows | std::views::reverse, sample);
        };
        return frontmost(shown.apertures | std::views::reverse, sample_batch);
    };
    return found != list.evaluations.end() ? sampled(*found) : std::nullopt;
}

}

auto set_apertures(Scene& state,
    rhino_handle handle,
    std::uint64_t definition,
    CRhinoDisplayPipeline& pipeline,
    rhino_pipeline_stage_flags stage,
    std::span<const rhino_display_aperture> apertures,
    std::span<const rhino_display_aperture_vertex> vertices,
    Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const auto channel = values::borrowed(pipeline.ChannelAttrs()).transform(&CChannelAttributes::m_nActiveChannel).value_or(0U);
    const bool live = !output_pass(pipeline) && !pipeline.InQuickDrawSurface() && !pipeline.IsCloned();
    return values::require(live && channel_stages.decode(channel) == stage, values::Rhino_error::declined)
        .and_then([&] { return state.lists.copy(handle); })
        .and_then([&](const std::shared_ptr<List>& list) {
            return values::require(list->current(definition) && list->read_depth() == 0U, values::Rhino_error::mismatched).and_then([&] {
                return list->read(now, [&] {
                    return values::present(in_frame(*list, pipeline, now, false, false), values::Rhino_error::declined).and_then([&](Evaluation& evaluation) {
                        std::erase_if(evaluation.apertures, [channel](const Aperture_batch& batch) { return batch.channel == channel; });
                        const auto copy = [&] {
                            const auto target = viewport::viewport_of(evaluation.viewport);
                            const bool visible = target && target->ViewportId() == evaluation.view.id && target->DocumentRuntimeSerialNumber() == evaluation.view.document
                                                 && !magic_enum::enum_flags_test(list->rows->presence, rhino_presence_flags_hidden) && hosted(state, list->handle, *target, &Host::shows);
                            return values::require(visible && std::ranges::all_of(apertures, [&](const auto& row) { return usable(*list->rows, row, vertices); }), values::Rhino_error::mismatched)
                                .transform([&] { evaluation.apertures.emplace_back(apertures | std::ranges::to<std::vector>(), vertices | std::ranges::to<std::vector>(), stage, channel); });
                        };
                        return apertures.empty() ? values::all() : copy();
                    });
                });
            });
        });
}

auto aperture_hit(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection) -> std::optional<Hit> { return sample_apertures(list, viewport, pointer, selection); }

auto aperture_admitted(List& list, const CRhinoViewport& viewport, std::uint32_t part) -> bool {
    return sample_apertures(list, viewport, std::nullopt, {.parts = rhino_range{.first = part, .count = 1U}, .responsive = true}).has_value();
}

auto Scale::warped(double value, bool inverse) const -> double {
    switch (curve.kind) {
    case rhino_scale_curve_kind_linear:
    case rhino_scale_curve_kind_periodic:
        return value;
    case rhino_scale_curve_kind_logarithmic:
        return inverse ? std::exp(value) : std::log(value);
    case rhino_scale_curve_kind_symmetric_logarithmic:
        return std::copysign(inverse ? curve.parameter * std::expm1(std::fabs(value)) : std::log1p(std::fabs(value) / curve.parameter), value);
    case rhino_scale_curve_kind_power:
        return std::copysign(std::pow(std::fabs(value), inverse ? 1.0 / curve.parameter : curve.parameter), value);
    }
    __builtin_verbose_trap("scene", "scale curve outside rhino_scale_curve_kind");
}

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

}
