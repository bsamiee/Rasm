#include "evaluations.hpp"

#import <Metal/MTLAllocation.h>
#import <Metal/MTLPixelFormat.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <format>
#include <optional>
#include <ranges>
#include <string>
#include <utility>

#include "data/outcomes/traversal.hpp"
#include "graphics/materials/fields/reading.h"
#include "graphics/materials/forming.h"
#include "graphics/scheduling/transients.hpp"

using data::outcomes::each;
using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::Range;
using graphics::scheduling::viewed;

namespace graphics::materials {
namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto contents_of(id<MTLBuffer> held) -> std::span<std::byte> { return viewed(static_cast<std::byte*>(held.contents), held.length); }

auto guides_of(const Part& part, const Record_bytes& record) -> std::vector<Address> {
    return part.definition->parameters
           | std::views::filter([](const material_parameter& held) static { return held.kind == material_parameter_kind_guide; })
           | std::views::transform([&](const material_parameter& held) {
                 return std::views::indices(std::max(held.count, 1U))
                        | std::views::transform([&part, &held](std::size_t entry) { return Address{.list = part.at.list, .offset = part.at.offset + held.offset + entry * sizeof(material_guide)}; });
             })
           | std::views::join
           | std::views::filter([&](const Address& at) { return got<material_guide>(record.at(at)).field != 0U; })
           | std::ranges::to<std::vector>();
}

}

// --- [LOWERING]

auto Evaluations::measurements() const -> std::vector<field_measurement> {
    return std::views::zip(plan.shares, shares_) | std::views::filter([](const auto& entry) static {
        return std::get<1>(entry).found != nullptr;
    }) | std::views::transform([](const auto& entry) static {
        const auto& [share, held] = entry;
        return field_measurement{.field = share.field, .measure = share.measure, .distribution = held.found.get()};
    }) | std::ranges::to<std::vector>();
}

auto Evaluations::refused(const field_lowered& answer) const -> Failure {
    const auto place = answer.field != 0U ? program_->surfaces.fields[answer.field - 1U].place : std::string{"a field"};
    const auto reason = [&]() -> std::string {
        switch (answer.refusal) {
        case field_refusal_none:
            return "is accepted";
        case field_refusal_type:
            return "is of a type no shader evaluates";
        case field_refusal_order:
            return "reads a field or a row that does not stand before it";
        case field_refusal_steps:
            return std::format("needs more than the {} steps one chain holds. Give a field before it as a picture", std::to_underlying(field_steps_limit));
        case field_refusal_places:
            return std::format("needs more than {} earlier results at once. Give one of them as a picture", std::to_underlying(field_places));
        case field_refusal_record:
            return std::format("cannot be laid out for a shader. Entry {} is refused for reason {}", answer.entry, answer.reason);
        case field_refusal_list:
            return std::format("varies, and a control in row {} of a list follows it. A list serves the whole surface, so its controls follow a field_value", answer.part);
        case field_refusal_distribution:
            return "has a knot at a share of the surface and was not measured";
        case field_refusal_capacity:
            return "does not fit the room it measured itself";
        case field_refusal_memory:
            return "ran out of memory";
        }
        __builtin_verbose_trap("field_refusal", "the refusal is no enumerator");
    };
    return failure(answer.refusal == field_refusal_memory ? Cause::out_of_memory : Cause::invalid, std::format("{} {}", place, reason())).error();
}

auto Evaluations::chain_of(std::span<const std::uint32_t> results, const std::map<std::uint32_t, id<MTLTexture>>& maps) const -> std::expected<Chain, field_lowered> {
    static_assert(offsetof(material_shelter, map) == 0U && offsetof(material_curvature, map) == 0U);
    const auto measured = measurements();
    auto fields = nodes_;
    std::vector<std::vector<std::byte>> supplied{};
    supplied.reserve(maps.size());
    std::ranges::for_each(maps, [&](const auto& entry) {
        const auto& [field, map] = entry;
        auto& record = supplied.emplace_back(program_->surfaces.fields[field - 1U].made.record);
        put(std::span{record}, std::bit_cast<std::uint64_t>(map.gpuResourceID));
        fields[field - 1U].record = record.data();
    });
    auto asked = graph_of(fields, measured);
    asked.results = results.data();
    asked.result_count = results.size();
    const field_storage nothing{};
    const auto length = field_graph_lower(&asked, &nothing);
    Chain made{.bytes = std::vector<std::byte>(length.bytes)};
    std::vector<field_picture_slot> slots(length.pictures);
    const field_storage room{.bytes = made.bytes.data(), .capacity = made.bytes.size(), .pictures = slots.data(), .picture_capacity = slots.size()};
    const auto answer = length.refusal == field_refusal_none ? field_graph_lower(&asked, &room) : length;
    made.pictures.assign_range(slots | std::views::transform([](const field_picture_slot& slot) static { return borrowed(slot.texture); }));
    made.handles = made.bytes.size();
    std::vector<std::uint64_t> handles(std::from_range, made.pictures | std::views::transform([](id<MTLTexture> texture) static { return std::bit_cast<std::uint64_t>(texture.gpuResourceID); }));
    handles.resize(std::max(handles.size(), 1UZ));
    made.bytes.append_range(std::as_bytes(std::span{handles}));
    return answer.refusal == field_refusal_none ? std::expected<Chain, field_lowered>{std::move(made)} : std::unexpected{answer};
}

auto Evaluations::chained(std::span<const std::uint32_t> results, const std::map<std::uint32_t, id<MTLTexture>>& maps) const -> Chain {
    auto chain = chain_of(results, maps);
    auto made = chain.value_or(Chain{});
    auto& outcome = recorder.storing.outcome;
    outcome = outcome.and_then([&] { return std::move(chain).transform([](const Chain&) static {}).transform_error([&](const field_lowered& answer) { return refused(answer); }); });
    return made;
}

auto Evaluations::lower(std::size_t evaluation) -> void {
    auto& held = evaluations_[evaluation];
    const auto made = chained(plan.evaluations[evaluation].results, held.maps);
    held.chain = recorder.storing.copy(made.bytes);
    held.textures.assign_range(std::views::concat(made.pictures, std::views::values(held.maps)));
}

// --- [PLANES]

auto Evaluations::plane_over(packed_float2 extent, bool reduced) -> std::expected<Plane, Failure> {
    constexpr auto longest = 2048.0F;
    const auto& bounds = recorder.domain.bounds;
    const auto& [origin, texel, turn] = bounds.placement;
    const simd_float2 whole = recorder.domain.size();
    const simd_float4 stated{turn.x, turn.y, turn.z, turn.w};
    const bool turned = stated.w * stated.w < simd_length_squared(stated);
    const auto way = [&](float across, float down) {
        const simd_float3 at{across * whole.x, down * whole.y, 0.0F};
        return turned ? simd_act(simd_quaternion(stated), at) : at;
    };
    const auto corner = [&](float across, float down) { return simd_float3{origin.x, origin.y, origin.z} + way(across, down); };
    const std::array corners{corner(0.0F, 0.0F), corner(1.0F, 0.0F), corner(0.0F, 1.0F), corner(1.0F, 1.0F)};
    const bool own = extent.x > 0.0F && extent.y > 0.0F;
    const auto repeat = [&](metal_wrap_mode_code wrap, simd_float3 step) {
        const auto along = !own && wrap == metal_wrap_mode_code_periodic ? step : simd_float3{};
        return packed_float3{along.x, along.y, along.z};
    };
    const simd_float2 least =
        own ? simd_float2{-0.5F * extent.x, -0.5F * extent.y} : std::ranges::fold_left(corners, corners.front(), [](simd_float3 a, simd_float3 b) static { return simd_min(a, b); }).xy;
    const simd_float2 most = own ? -least : std::ranges::fold_left(corners, corners.front(), [](simd_float3 a, simd_float3 b) static { return simd_max(a, b); }).xy;
    const simd_float2 size = most - least;
    const auto side = [&](float length) { return static_cast<std::size_t>(std::bit_ceil(static_cast<std::uint32_t>(std::clamp(std::ceil(length / texel), 1.0F, longest)))); };
    const bool spans = own || turned;
    const auto draw_on = [&] {
        const auto columns = side(size.x);
        const auto rows = side(size.y);
        const simd_float2 pitch = size / simd_float2{static_cast<float>(columns), static_cast<float>(rows)};
        const auto levels = reduced ? static_cast<std::size_t>(std::bit_width(std::max(columns, rows))) : 1UZ;
        return scheduling::texture(recorder.storing.memory, {.format = MTLPixelFormatRG32Float, .extent = MTLSizeMake(columns, rows, 1U), .levels = levels}).transform([&](id<MTLTexture> texture) {
            return Plane{
                .grid =
                    {.origin = {least.x + 0.5F * pitch.x, least.y + 0.5F * pitch.y, origin.z},
                        .across = {pitch.x, 0.0F, 0.0F},
                        .down = {0.0F, pitch.y, 0.0F},
                        .extent = {size.x, size.y},
                        .right = repeat(bounds.across, way(1.0F, 0.0F)),
                        .below = repeat(bounds.down, way(0.0F, 1.0F)),
                        .stretch = bounds.stretch},
                .map =
                    {.texture = std::bit_cast<void*>(texture.gpuResourceID),
                        .domain = {.texel_size = {pitch.x, pitch.y}, .across = spans ? metal_wrap_mode_code_clamp : bounds.across, .down = spans ? metal_wrap_mode_code_clamp : bounds.down},
                        .origin = {least.x, least.y}},
                .texture = texture
            };
        });
    };
    return texel > 0.0F && size.x > 0.0F && size.y > 0.0F ? draw_on() : failure(Cause::unsupported, "a guide or a share of the surface is prepared over a plane, and this domain states points alone");
}

auto Evaluations::draw(const Plane& plane, std::uint32_t field, field_lane lane) -> void {
    const auto made = chained(std::span{&field, 1UZ}, {});
    const auto chain = recorder.storing.copy(made.bytes);
    const std::array output{field_output{.texture = std::bit_cast<std::uint64_t>(plane.texture.gpuResourceID), .holds = field_texel_moments, .lane = lane}};
    const auto grid = [&](std::size_t level) { return MTLSizeMake(std::max(plane.texture.width >> level, 1UZ), std::max(plane.texture.height >> level, 1UZ), 1U); };
    scheduling::Pass pass{
        .kernel = {.name = "material_fields_plane"},
        .grid = grid(0U),
        .arguments =
            {{.slot = 0U, .value = Range{.buffer = chain}},
                {.slot = 1U, .value = bytes(plane.grid)},
                {.slot = 2U, .value = Range{.buffer = chain, .offset = made.handles}},
                {.slot = 3U, .value = bytes(output)}},
        .written = {plane.texture},
    };
    pass.reached.append_range(made.pictures);
    recorder.enqueue(pass);
    std::ranges::for_each(std::views::iota(1UZ, plane.texture.mipmapLevelCount), [&](std::size_t level) {
        recorder.enqueue({.kernel = {.name = "shading_moments_reduced"}, .grid = grid(level), .textures = {levels_of(plane.texture, level - 1U), levels_of(plane.texture, level)}});
    });
}

auto Evaluations::guide_for(const material_guide& stated) -> std::expected<std::reference_wrapper<const Guide>, Failure> {
    const auto same = [&](const Guide& held) {
        const auto& fields = program_->surfaces.fields;
        return alike(fields[held.field - 1U], fields[stated.field - 1U]) && held.lane == stated.lane && std::is_eq(held.extent.x <=> stated.extent.x) && std::is_eq(held.extent.y <=> stated.extent.y);
    };
    const auto held = std::ranges::find_if(guides_, same);
    const auto& place = program_->surfaces.fields[stated.field - 1U].place;
    const auto add = [&] {
        return plane_over(stated.extent, true).transform([&](Plane plane) {
            return std::cref(std::as_const(guides_.emplace_back(Guide{.field = stated.field, .lane = stated.lane, .extent = stated.extent, .plane = std::move(plane)})));
        });
    };
    return held != guides_.end()                                ? std::expected<std::reference_wrapper<const Guide>, Failure>{std::cref(*held)}
           : std::ranges::contains(plan.surfaced, stated.field) ? failure(Cause::unsupported, place + " reads the surface or its pieces, and a guide is prepared before there are any")
                                                                : add();
}

// --- [STORAGE]

auto Evaluations::keep_stage(const Node& node, const Followed_stage& followed) -> std::expected<void, Failure> {
    static_assert(offsetof(material_guide, map) == 0U);
    const auto& library = *program_->library;
    const auto& definition = *library.catalog->record(node.stage);
    auto stated = settled(nodes_, followed.settled, node.made);
    const auto guided = parts_of(definition, stated, {}, {}) | std::views::transform([&](const Part& part) { return guides_of(part, stated); }) | std::views::join | std::ranges::to<std::vector>();
    return with_made_lists(definition, std::move(stated), node.place).and_then([&](const Record_bytes& record) {
        return uploaded(library.queue->memory(), record).and_then([&](id<MTLBuffer> made) {
            auto& stage = stages_.emplace_back(Stage{.record = made});
            std::ranges::for_each(record.pictures, [&](const Picture_slot& held) {
                const auto texture = borrowed(got<field_picture_slot>(record.at(held.at)).texture);
                stage.textures.insert(stage.textures.end(), texture != nil ? 1U : 0U, texture);
            });
            return each(guided, [&](const Address& at) {
                return guide_for(got<material_guide>(record.at(at))).transform([&](const Guide& guide) {
                    put(contents_of(made).subspan(record.laid_at(at)), guide.plane.map);
                    stage.textures.push_back(guide.plane.texture);
                });
            });
        });
    });
}

auto Evaluations::open(std::shared_ptr<const Program> stated) -> void {
    program_ = std::move(stated);
    const auto& surfaces = program_->surfaces;
    auto& storing = recorder.storing;
    sample_size_ = program_->library->stride("material_fields", 4U);
    nodes_ = field_nodes(viewed(surfaces.graph.fields, surfaces.graph.field_count));
    prepared_ = false;
    plan = {.stages = std::vector<Followed_stage>(surfaces.nodes.size())};
    evaluations_.clear();
    stages_.clear();
    guides_.clear();
    shares_.clear();
    const auto countable = [&](const Field_share& share) -> std::expected<void, Failure> {
        const auto& place = surfaces.fields[share.field - 1U].place;
        return share.measure == field_measure_piece                ? failure(Cause::unsupported, place + " has a knot at a share of the pieces, which no bake counts yet")
               : std::ranges::contains(plan.surfaced, share.field) ? failure(Cause::unsupported, place + " reads the surface, and a share of the surface is measured before there is one")
                                                                   : std::expected<void, Failure>{};
    };
    const auto even = [&](const Field_evaluation& evaluation) -> std::expected<void, Failure> {
        const auto found = std::ranges::find_if(evaluation.results, [&](std::uint32_t field) { return std::ranges::contains(plan.surfaced, field); });
        return evaluation.reach == field_reach_surface && found != evaluation.results.end()
                   ? failure(Cause::unsupported, surfaces.fields[*found - 1U].place + " reads the surface or its pieces, and a pattern laid across all of them takes one length and one direction")
                   : std::expected<void, Failure>{};
    };
    storing.outcome = storing.outcome.and_then([&] {
        return plan_fields(nodes_, viewed(surfaces.graph.nodes, surfaces.graph.count))
            .transform_error([&](const field_lowered& answer) { return refused(answer); })
            .and_then([&](Field_plan made) {
                plan = std::move(made);
                evaluations_.resize(plan.evaluations.size());
                shares_.resize(plan.shares.size());
                return each(plan.shares, countable);
            })
            .and_then([&] { return each(plan.evaluations, even); })
            .and_then([&] { return each(std::views::zip(surfaces.nodes, plan.stages), [&](const auto& entry) { return keep_stage(std::get<0>(entry), std::get<1>(entry)); }); });
    });
}

// --- [PREPARATION]

auto Evaluations::count(std::size_t share) -> void {
    auto& held = shares_[share];
    const auto field = plan.shares[share].field;
    const auto plane = plane_over({0.0F, 0.0F}, false);
    recorder.storing.outcome = recorder.storing.outcome.and_then([&] { return plane.transform([](const Plane&) static {}); });
    held.counted = recorder.storing.copy(std::array{field_distribution{}});
    std::ranges::for_each(viewed(plane ? &*plane : nullptr, 1UZ), [&](const Plane& drawn) {
        draw(drawn, field, field_lane_x);
        std::ranges::for_each(std::array{"shading_area_reached", "shading_area_counted"}, [&](const char* kernel) {
            recorder.enqueue(
                {.kernel = {.name = kernel},
                    .grid = MTLSizeMake(drawn.texture.width, drawn.texture.height, 1U),
                    .textures = {drawn.texture},
                    .arguments = {{.slot = 0U, .value = Range{.buffer = held.counted}}}});
        });
    });
}

auto Evaluations::prepare() -> bool {
    std::ranges::for_each(shares_ | std::views::filter([](const Share& held) static { return held.counted != nil && held.found == nullptr; }),
        [](Share& held) static { held.found = std::make_unique<field_distribution>(got<field_distribution>(contents_of(held.counted))); });
    const auto waits = [&](std::size_t share) {
        const auto ready = [&] {
            const auto chain = chain_of(std::span{&plan.shares[share].field, 1UZ}, {});
            return chain || chain.error().refusal != field_refusal_distribution;
        };
        return shares_[share].found == nullptr && ready();
    };
    const auto next = recorder.storing.outcome ? std::views::indices(shares_.size()) | std::views::filter(waits) | std::ranges::to<std::vector>() : std::vector<std::size_t>{};
    const bool finishes = next.empty() && !std::exchange(prepared_, prepared_ || next.empty());
    std::ranges::for_each(next, std::bind_front(&Evaluations::count, this));
    std::ranges::for_each(std::views::indices(finishes ? evaluations_.size() : 0UZ), std::bind_front(&Evaluations::lower, this));
    std::ranges::for_each(guides_ | std::views::take(finishes ? guides_.size() : 0UZ), [&](const Guide& guide) { draw(guide.plane, guide.field, guide.lane); });
    follow();
    return !next.empty();
}

auto Evaluations::preparing(Forming_queue& queue, bool waits) -> Forming_task {
    return {
        .run = [this, &queue] { queue.add(std::vector<Forming_task>(prepare() ? 1U : 0U, preparing(queue, true))); },
        .undone = [this] { forget(); },
        .lasts = true,
        .waits = waits,
    };
}

auto Evaluations::forget() -> void {
    prepared_ = false;
    std::ranges::for_each(shares_, [](Share& held) static { held = {}; });
}

auto Evaluations::follow() -> void {
    const auto measured = measurements();
    const auto addresses = evaluations_ | std::views::transform([](const Evaluation& held) static { return std::uint64_t{held.samples.gpuAddress}; }) | std::ranges::to<std::vector>();
    const auto followers = std::views::zip(stages_, plan.stages) | std::views::filter([&](const auto& entry) { return prepared_ && texels_ > 0U && !std::get<1>(entry).controls.empty(); });
    std::ranges::for_each(followers, [&](const auto& entry) {
        auto& [stage, followed] = entry;
        stage.following = recorder.storing.kept([&] { return uploaded(recorder.storing.memory, followed_record(followed, addresses, sample_size_ * texels_, measured)); });
    });
}

auto Evaluations::resize(std::uint32_t across) -> void {
    texels_ = std::size_t{across} * across;
    std::ranges::for_each(
        std::views::indices(evaluations_.size()), [&](std::size_t evaluation) { evaluations_[evaluation].samples = recorder.storing.room<std::byte>(texel_bytes(evaluation) * texels_); });
    follow();
}

auto Evaluations::supply(std::size_t evaluation, std::map<std::uint32_t, id<MTLTexture>> maps) -> void {
    auto& held = evaluations_[evaluation];
    std::ranges::for_each(maps != held.maps ? std::optional{std::move(maps)} : std::nullopt, [&](std::map<std::uint32_t, id<MTLTexture>>& next) {
        held.maps = std::move(next);
        lower(evaluation);
    });
}

// --- [PASSES]

auto Evaluations::evaluating(const scheduling::Kernel& kernel, const Tile& tile, const Material_region& region, std::size_t evaluation, const std::function<id<MTLBuffer>(std::size_t)>& state) const
    -> scheduling::Pass {
    const auto& stated = plan.evaluations[evaluation];
    const auto& own = evaluations_[evaluation];
    const auto held = stated.surfaces | std::views::transform([&](std::uint32_t node) { return state(node); }) | std::ranges::to<std::vector>();
    std::vector<material_held_surface> surfaces(stated.surfaces.empty() ? 1U : stated.surfaces.back());
    std::ranges::for_each(std::views::zip(stated.surfaces, held), [&](const auto& entry) {
        const auto& [node, texels] = entry;
        surfaces[node - 1U].texels = texels.gpuAddress;
    });
    auto pass = Recorder::pass(kernel, tile, {}, {{0U, own.chain}, {3U, state(stated.before)}, {4U, own.samples}}, region);
    pass.arguments.push_back({.slot = 1U, .value = bytes(stated.reach)});
    pass.arguments.push_back({.slot = 5U, .value = std::as_bytes(std::span{surfaces}) | std::ranges::to<std::vector>()});
    pass.reached.append_range(own.textures);
    pass.reached.append_range(held);
    return pass;
}

auto Evaluations::record(std::size_t stage) const -> std::span<const std::byte> { return stage < stages_.size() ? contents_of(stages_[stage].record) : std::span<const std::byte>{}; }

auto Evaluations::needed(std::size_t stage) const -> std::vector<std::size_t> {
    auto read = plan.stages[stage].followed | std::views::transform(&Followed_result::evaluation) | std::ranges::to<std::vector>();
    std::ranges::sort(read);
    read.erase(std::ranges::unique(read).begin(), read.end());
    return read;
}

auto Evaluations::bind(scheduling::Pass& pass, std::size_t stage) const -> void {
    const auto& held = stages_[stage];
    pass.arguments.push_back({.slot = 0U, .value = Range{.buffer = held.record}});
    pass.arguments.insert(pass.arguments.end(), held.following != nil ? 1U : 0U, Argument{.slot = 1U, .value = Range{.buffer = held.following}});
    pass.reached.append_range(held.textures);
    pass.reached.append_range(needed(stage) | std::views::transform([this](std::size_t evaluation) { return evaluations_[evaluation].samples; }));
}

}
