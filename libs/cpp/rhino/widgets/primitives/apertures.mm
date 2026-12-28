#include "apertures.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "picking.hpp"
#include "rhino/arguments.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/pipelines.h"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/hosts/overlay.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/lists/selections.hpp"
#include "rhino/widgets/lists/states.hpp"
#include "rhino/widgets/styles/transitions.hpp"

using data::outcomes::borrowed;

namespace rhino::widgets {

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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto port_origin(const View& view) -> ON_2dVector {
    return ON_2dVector{static_cast<double>(std::min(view.port.left, view.port.right)), static_cast<double>(std::min(view.port.top, view.port.bottom))};
}

auto viewport_contains(const CRhinoViewport& viewport, const View& view, ON_2dPoint pointer) -> bool {
    const auto [left, right] = std::minmax(view.port.left, view.port.right);
    const auto [top, bottom] = std::minmax(view.port.top, view.port.bottom);
    return pointer.IsValid() && pointer.x >= left && pointer.x < right && pointer.y >= top && pointer.y < bottom && is_in_viewport(viewport, ON_2fPoint{pointer});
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
    const auto channel = borrowed(pipeline.ChannelAttrs()).transform(&CChannelAttributes::m_nActiveChannel).value_or(0U);
    const bool live = !output_pass(pipeline) && !pipeline.InQuickDrawSurface() && !pipeline.IsCloned();
    return values::require(live && channel_stages.decode(channel) == stage, values::Rhino_error::declined)
        .and_then([&] { return state.lists.copy(handle); })
        .and_then([&](const std::shared_ptr<List>& list) {
            return values::require(list->current(definition) && list->read_depth() == 0U, values::Rhino_error::mismatched).and_then([&] {
                return list->read(now, [&] {
                    return values::present(prepare_frame(*list, pipeline, now), values::Rhino_error::declined).and_then([&](Evaluation& evaluation) {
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

namespace {

auto barycentric(const ON_Triangle& triangle, ON_2dPoint pointer) -> std::optional<std::array<double, 3>> {
    double along{};
    double across{};
    const bool projected = pointer.IsValid() && !triangle.IsDegenerate() && triangle.GetBarycentricCoordinates(ON_3dPoint{pointer}, false, &along, &across);
    return projected ? std::optional{std::array{1.0 - along - across, along, across}} : std::nullopt;
}

auto perspective_weights(const Aperture_map& map, const std::array<double, 3>& linear) -> std::optional<std::array<double, 3>> {
    const double magnitude = std::ranges::max(map.reciprocal_w);
    const auto weight = [&](std::size_t at) { return linear[at] * (map.reciprocal_w[at] / magnitude); };
    const std::array weights{weight(0U), weight(1U), weight(2U)};
    const double total = std::ranges::fold_left(weights, 0.0, std::plus{});
    return ON_IsValidPositiveNumber(total) ? std::optional{std::array{weights[0] / total, weights[1] / total, weights[2] / total}} : std::nullopt;
}

auto source_at(const Aperture_map& map, const std::array<double, 3>& weights) -> std::optional<ON_2dPoint> {
    const auto terms = std::views::zip_transform([](const ON_2dPoint& point, double weight) static { return weight * ON_2dVector{point}; }, map.source, weights);
    return valid(ON_2dPoint{std::ranges::fold_left(terms, ON_2dVector::ZeroVector, std::plus{})});
}

}

auto Aperture_map::at(ON_2dPoint local_device) const -> std::optional<ON_2dPoint> {
    return barycentric(device, local_device)
        .and_then([this](const std::array<double, 3>& linear) { return perspective_weights(*this, linear); })
        .and_then([this](const std::array<double, 3>& weights) { return source_at(*this, weights); });
}

auto aperture_sample(const rhino_display_aperture& row, std::span<const rhino_display_aperture_vertex> polygon, ON_2dPoint pointer, const ON_Viewport& camera) -> std::optional<Hit> {
    const bool world = magic_enum::enum_flags_test(row.flags, rhino_display_aperture_flags_world);
    const bool depth = magic_enum::enum_flags_test(row.flags, rhino_display_aperture_flags_depth);
    const auto triangle_at = [&](const rhino_display_aperture_vertex& from, const rhino_display_aperture_vertex& to) {
        const std::array triangle{polygon.front(), from, to};
        const auto device = [](const rhino_display_aperture_vertex& value) static { return ON_3dPoint{std::bit_cast<ON_2dPoint>(value.device)}; };
        const auto source = [](const rhino_display_aperture_vertex& value) static { return std::bit_cast<ON_2dPoint>(value.source); };
        const Aperture_map map{
            .device = ON_Triangle{device(triangle[0]), device(triangle[1]), device(triangle[2])},
            .source = {source(triangle[0]), source(triangle[1]), source(triangle[2])},
            .reciprocal_w = {triangle[0].reciprocal_w, triangle[1].reciprocal_w, triangle[2].reciprocal_w},
            .primitive = row.primitive
        };
        const auto linear = barycentric(map.device, pointer);
        const auto coordinate = [&](const std::array<double, 3>& weights) -> std::optional<Hit> {
            const auto contact = [&] {
                const auto points =
                    std::views::zip_transform([](const rhino_display_aperture_vertex& value, double weight) static { return weight * std::bit_cast<ON_3dVector>(value.world); }, triangle, weights);
                return valid(ON_3dPoint{std::ranges::fold_left(points, ON_3dVector::ZeroVector, std::plus{})});
            };
            const auto point = world ? contact() : std::nullopt;
            const auto camera_depth = [&] {
                const auto samples = std::views::zip_transform([](const auto& value, double weight) static { return weight * value.depth; }, triangle, *linear);
                const double fraction = std::ranges::fold_left(samples, 0.0, std::plus{});
                const double near = camera.FrustumNear();
                const double far = camera.FrustumFar();
                return camera.IsPerspectiveProjection() ? 1.0 / std::lerp(1.0 / near, 1.0 / far, fraction) : std::lerp(near, far, fraction);
            };
            const double rank = depth ? camera_depth() : point ? (camera.CameraLocation() - *point) * camera.CameraZ() : 0.0;
            return (world && !point) || !ON_IsValid(rank) ? std::nullopt : source_at(map, weights).transform([&](ON_2dPoint uv) {
                const auto contact_point = point.value_or(ON_3dPoint::UnsetPoint);
                return Hit{
                    .distance = 0.0,
                    .depth = rank,
                    .origin = contact_point,
                    .selection_point = contact_point,
                    .part = row.part,
                    .background = true,
                    .identity = row.part_id,
                    .source = uv,
                    .contact_world = point,
                    .aperture = map
                };
            });
        };
        return linear && std::ranges::min(*linear) >= -ON_EPSILON ? perspective_weights(map, *linear).and_then(coordinate) : std::nullopt;
    };
    auto samples = polygon | std::views::drop(1U) | std::views::pairwise_transform(triangle_at) | std::views::join;
    const auto sample = samples.begin();
    return sample == samples.end() ? std::nullopt : std::optional{*sample};
}

}
