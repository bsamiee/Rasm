#include "evaluations.hxx"

#import <Metal/MTLAllocation.h>
#import <Metal/MTLPixelFormat.h>
#include <glaze/core/meta.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <optional>
#include <ranges>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/materials/fields/reading.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/scheduling/transients.hxx"

using data::outcomes::each;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Range;

namespace graphics::materials {
namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto fit_bonds(Recorder& recorder, const Domain& domain, const Definition& definition, const Record_bytes& record, std::span<const field_control> controls, id<MTLBuffer> buffer) -> void {
    const auto fixed = [&](const Part& part) {
        const auto varies = [&](const field_control& control) {
            const auto offset = control.rows != 0U ? control.rows - 1U : control.offset;
            return offset >= part.at.offset && offset - part.at.offset < offsetof(material_units, zones);
        };
        const auto coursed = [&] {
            const auto bond = got<material_bond>(record.at(part.at).subspan(offsetof(material_units, bond)));
            return bond.tiling.outlines.count == 0U && !material_interlocking(bond.tiling) && bond.divisions.count > 0U;
        };
        return part.definition->name == glz::name_v<material_units> && coursed() && std::ranges::none_of(controls, varies);
    };
    const auto parts = parts_of(definition, {}, {}, {});
    std::ranges::for_each(parts | std::views::filter(fixed), [&](const Part& part) {
        recorder.enqueue(
            {.kernel = {.name = "material_bond_fitted"},
                .grid = MTLSizeMake(1U, 1U, 1U),
                .arguments = {{.slot = 0U, .value = Range{.buffer = buffer, .offset = part.at.offset}}, {.slot = 1U, .value = bytes(domain.region({}, 0U))}},
                .written = {buffer}});
    });
}

auto plane_side(float length, float texel) -> std::size_t {
    constexpr auto longest = 2048.0F;
    return static_cast<std::size_t>(std::bit_ceil(static_cast<std::uint32_t>(std::clamp(std::ceil(length / texel), 1.0F, longest))));
}

auto frame_of(const Domain& domain, packed_float2 extent, const Program& program) -> field_grid {
    const auto& [origin, texel, turn] = domain.bounds.placement;
    const bool own = extent.x > 0.0F && extent.y > 0.0F;
    const auto width = texel > 0.0F ? 0.0F : program.width();
    const auto size = texel > 0.0F ? domain.size() : simd_float2{width, width};
    const simd_float4 stated{turn.x, turn.y, turn.z, turn.w};
    const simd_float3 right{size.x, 0.0F, 0.0F};
    const auto along = stated.w * stated.w < simd_length_squared(stated) ? simd_act(simd_quaternion(stated), right) : right;
    return {
        .extent = own ? extent : packed_float2{size.x, size.y},
        .corner = own ? packed_float2{-0.5F * extent.x, -0.5F * extent.y} : packed_float2{origin.x, origin.y},
        .along = own ? packed_float2{} : packed_float2{along.x, along.y},
        .stretch = domain.bounds.stretch
    };
}

auto contents_of(id<MTLBuffer> held) -> std::span<std::byte> { return data::outcomes::borrowed(static_cast<std::byte*>(held.contents), held.length); }

}

// --- [LOWERING]

auto Evaluations::measurements() const -> std::vector<field_measurement> {
    return std::views::zip(plan_.shares, shares_) | std::views::filter([](const auto& entry) static { return std::get<1>(entry) != nullptr; }) | std::views::transform([](const auto& entry) static {
        const auto& [share, held] = entry;
        return field_measurement{.field = share.field, .measure = share.measure, .distribution = held.get()};
    }) | std::ranges::to<std::vector>();
}

auto Evaluations::chained(std::span<const std::uint32_t> results, const std::map<std::uint32_t, Field_maps>& maps) const -> Chain {
    static_assert(offsetof(material_shelter, map) == offsetof(material_curvature, map) && offsetof(material_shelter, pieces) == offsetof(material_curvature, pieces));
    const auto handle = [](id<MTLTexture> _Nullable map) static {
        return filled(map).transform([](id<MTLTexture> held) static { return std::bit_cast<std::uint64_t>(held.gpuResourceID); }).value_or(0U);
    };
    const auto measured = measurements();
    auto fields = nodes_;
    std::vector<std::vector<std::byte>> supplied{};
    supplied.reserve(maps.size());
    std::ranges::for_each(maps, [&](const auto& entry) {
        const auto& [field, map] = entry;
        auto& record = supplied.emplace_back(program_->surfaces.fields[field - 1U].made.record);
        put(std::span{record}.subspan(offsetof(material_shelter, map)), handle(map.relief));
        put(std::span{record}.subspan(offsetof(material_shelter, pieces)), handle(map.pieces));
        fields[field - 1U].record = record.data();
    });
    const auto asked = graph_of(fields, measured);
    const field_storage nothing{};
    const auto length = lowered(asked, {}, results, nothing);
    Chain made{.bytes = std::vector<std::byte>(length.bytes)};
    std::vector<field_picture_slot> slots(length.pictures);
    const field_storage room{.bytes = made.bytes.data(), .capacity = made.bytes.size(), .pictures = slots.data(), .picture_capacity = slots.size()};
    const auto answer = length.refusal == field_refusal_none ? lowered(asked, {}, results, room) : length;
    auto& outcome = recorder_.storing.outcome;
    outcome = std::move(outcome).and_then(
        [&] -> std::expected<void, Failure> { return answer.refusal == field_refusal_none ? std::expected<void, Failure>{} : std::unexpected{field_failure(program_->surfaces.fields, answer)}; });
    return outcome
        .transform([&] {
            struct Steps {
                std::size_t offset = sizeof(field_chain_header);
                std::uint32_t kinds = field_kind_bit(field_kind_value);
            };
            made.kinds = std::ranges::fold_left(std::views::indices(answer.steps), Steps{}, [&](Steps held, std::uint32_t) {
                const auto step = got<field_step>(std::span{made.bytes}.subspan(held.offset));
                return Steps{.offset = held.offset + step.stride, .kinds = held.kinds | field_kind_bit(step.type)};
            }).kinds;
            made.pictures.assign_range(slots | std::views::transform([](const field_picture_slot& slot) static { return texture_of(slot); }));
            const std::vector<std::uint64_t> handles(std::from_range, made.pictures | std::views::transform(handle));
            made.bytes.append_range(std::as_bytes(std::span{handles}));
            return std::move(made);
        })
        .value_or(Chain{});
}

auto Evaluations::lower(std::size_t evaluation) -> void {
    auto& held = evaluations_[evaluation];
    const auto made = chained(plan_.evaluations[evaluation].results, held.maps);
    held.kinds = made.kinds;
    held.chain = recorder_.storing.copy(made.bytes);
    held.textures.assign_range(made.pictures);
    std::ranges::for_each(std::views::values(held.maps), [&](const Field_maps& maps) { held.textures.append_range(std::array{filled(maps.relief), filled(maps.pieces)} | std::views::join); });
}

// --- [PLANES]

auto Evaluations::plane_over(std::optional<packed_float2> frame) -> std::expected<Plane, Failure> {
    const auto& bounds = domain_.bounds;
    const auto& [origin, texel, turn] = bounds.placement;
    const simd_float2 whole = domain_.size();
    const simd_float4 stated{turn.x, turn.y, turn.z, turn.w};
    const bool turned = stated.w * stated.w < simd_length_squared(stated);
    const auto way = [&](float across, float down) {
        const simd_float3 at{across * whole.x, down * whole.y, 0.0F};
        return turned ? simd_act(simd_quaternion(stated), at) : at;
    };
    const simd_float3 first{origin.x, origin.y, origin.z};
    const std::array corners{first, first + way(1.0F, 0.0F), first + way(0.0F, 1.0F), first + way(1.0F, 1.0F)};
    const auto extent = frame.value_or(packed_float2{});
    const bool own = extent.x > 0.0F && extent.y > 0.0F;
    const auto packed = [](simd_float3 step) static { return packed_float3{.x = step.x, .y = step.y, .z = step.z}; };
    const auto repeat = [&](shading_texture_wrap wrap, simd_float3 step) { return !own && wrap == shading_texture_wrap_periodic ? packed(step) : packed_float3{}; };
    const simd_float2 least =
        own ? simd_float2{-0.5F * extent.x, -0.5F * extent.y} : std::ranges::fold_left(corners, first, [](simd_float3 held, simd_float3 next) static { return simd_min(held, next); }).xy;
    const simd_float2 most = own ? -least : std::ranges::fold_left(corners, first, [](simd_float3 held, simd_float3 next) static { return simd_max(held, next); }).xy;
    const simd_float2 size = frame ? most - least : whole;
    const bool spans = own || turned;
    const auto draw_on = [&] {
        const auto columns = plane_side(size.x, texel);
        const auto rows = plane_side(size.y, texel);
        const simd_float2 pitch = size / simd_float2{static_cast<float>(columns), static_cast<float>(rows)};
        const simd_float3 across = frame ? simd_float3{pitch.x, 0.0F, 0.0F} : way(1.0F / static_cast<float>(columns), 0.0F);
        const simd_float3 down = frame ? simd_float3{0.0F, pitch.y, 0.0F} : way(0.0F, 1.0F / static_cast<float>(rows));
        const simd_float3 corner = frame ? simd_float3{least.x, least.y, origin.z} : first;
        const auto levels = frame ? static_cast<std::size_t>(std::bit_width(std::max(columns, rows))) : 1UZ;
        return scheduling::texture(recorder_.storing.memory, {.format = MTLPixelFormatRG32Float, .extent = MTLSizeMake(columns, rows, 1U), .levels = levels}).transform([&](id<MTLTexture> texture) {
            auto grid = frame_of(domain_, extent, *program_);
            grid.origin = packed(corner + 0.5F * (across + down));
            grid.across = packed(across);
            grid.down = packed(down);
            grid.right = repeat(bounds.across, way(1.0F, 0.0F));
            grid.below = repeat(bounds.down, way(0.0F, 1.0F));
            return Plane{
                .grid = grid,
                .map =
                    {.domain = {.texel_size = {pitch.x, pitch.y}, .across = spans ? shading_texture_wrap_clamp : bounds.across, .down = spans ? shading_texture_wrap_clamp : bounds.down},
                        .origin = {least.x, least.y}},
                .texture = texture
            };
        });
    };
    return texel > 0.0F && size.x > 0.0F && size.y > 0.0F ? draw_on() : failure(Cause::unsupported, "a prepared map or rank distribution needs a plane with a positive pitch");
}

auto Evaluations::draw(const Plane& plane, std::uint32_t field, field_lane lane) -> void {
    const auto made = chained(std::span{&field, 1UZ}, {});
    const std::array output{field_output{.texture = std::bit_cast<std::uint64_t>(plane.texture.gpuResourceID), .holds = field_texel_moments, .lane = lane}};
    const auto grid = [&](std::size_t level) { return MTLSizeMake(std::max(plane.texture.width >> level, 1UZ), std::max(plane.texture.height >> level, 1UZ), 1U); };
    scheduling::Pass pass{
        .kernel = {.name = "material_fields_plane", .constants = {{.index = field_kinds_constant, .value = made.kinds}}},
        .grid = grid(0U),
        .arguments = {{.slot = 0U, .value = Range{.buffer = recorder_.storing.copy(made.bytes)}}, {.slot = 1U, .value = bytes(plane.grid)}, {.slot = 2U, .value = bytes(output)}},
        .written = {plane.texture},
    };
    pass.reached.append_range(made.pictures);
    recorder_.enqueue(pass);
    std::ranges::for_each(std::views::iota(1UZ, plane.texture.mipmapLevelCount), [&](std::size_t level) {
        recorder_.enqueue({.kernel = {.name = "shading_moments_reduced"}, .grid = grid(level), .textures = {levels_of(plane.texture, level - 1U), levels_of(plane.texture, level)}});
    });
}

auto Evaluations::guide_for(const material_guide& stated) -> std::expected<std::size_t, Failure> {
    const auto same = [&](const Guide& held) {
        const auto& fields = program_->surfaces.fields;
        return alike(fields[held.field - 1U], fields[stated.field - 1U]) && (domain_.spatial || held.lane == stated.lane) && std::is_eq(held.extent.x <=> stated.extent.x)
               && std::is_eq(held.extent.y <=> stated.extent.y);
    };
    const auto held = std::ranges::find_if(guides_, same);
    const auto index = static_cast<std::size_t>(held - guides_.begin());
    const auto add = [&](std::optional<Plane> plane) {
        guides_.push_back({.field = stated.field, .lane = stated.lane, .extent = stated.extent, .plane = std::move(plane)});
        return index;
    };
    return held != guides_.end() ? std::expected<std::size_t, Failure>{index} : domain_.spatial ? std::expected<std::size_t, Failure>{add(std::nullopt)} : plane_over(stated.extent).transform(add);
}

auto Evaluations::prepare_guide(Guide& guide) -> void {
    const auto plane = [&](const Plane& over) {
        draw(over, guide.field, guide.lane);
        guide.pictures = {over.texture};
        return recorder_.storing.copy(std::array{over.texture.gpuResourceID});
    };
    const auto body = [&] {
        static_assert(sizeof(field_grid) % field_alignment == 0U);
        auto made = chained(std::span{&guide.field, 1UZ}, {});
        const auto frame = frame_of(domain_, guide.extent, *program_);
        made.bytes.insert_range(made.bytes.begin(), std::as_bytes(std::span{&frame, 1UZ}));
        guide.kinds = made.kinds;
        guide.pictures = std::move(made.pictures);
        return recorder_.storing.copy(made.bytes);
    };
    guide.source = guide.plane ? plane(*guide.plane) : body();
}

// --- [STORAGE]

auto Evaluations::keep_stage(const Node& node, const Followed_stage& followed) -> std::expected<void, Failure> {
    static_assert(offsetof(material_guide, map) == 0U);
    const auto& library = *program_->library;
    const auto& definition = *library.catalog->record(node.stage);
    const auto keep = [&](std::span<const Address> addresses, const Record_bytes& record) {
        return uploaded(library.queue->memory(), record).and_then([&](const Uploaded& made) {
            auto& stage = stages_.emplace_back(Stage{.record = made.buffer});
            std::ranges::for_each(record.pictures, [&](const Picture_slot& held) {
                const auto texture = texture_of(got<field_picture_slot>(record.at(held.at)));
                stage.textures.insert(stage.textures.end(), texture != nil ? 1U : 0U, texture);
            });
            return each(
                addresses, [&](const Address& at) { return guide_for(got<material_guide>(record.at(at))).transform([&](std::size_t index) { stage.guides[index].push_back(made.offset(at)); }); });
        });
    };
    return settled(nodes_, followed.settled, node.made).and_then([&](Record_bytes stated) {
        const auto addresses = guides_in(definition, stated);
        return with_made_lists(definition, std::move(stated), node.place).and_then([&](const Record_bytes& record) { return keep(addresses, record); });
    });
}

auto Evaluations::open(std::shared_ptr<const Program> stated) -> void {
    program_ = std::move(stated);
    const auto& surfaces = program_->surfaces;
    auto& storing = recorder_.storing;
    sample_size_ = program_->library->stride("material_fields", 4U);
    nodes_ = field_nodes(data::outcomes::borrowed(surfaces.graph.fields, surfaces.graph.field_count));
    prepared_ = false;
    plan_ = {.stages = std::vector<Followed_stage>(surfaces.nodes.size())};
    evaluations_.clear();
    stages_.clear();
    guides_.clear();
    shares_.clear();
    storing.outcome = storing.outcome.and_then([&] {
        return plan_fields(nodes_, data::outcomes::borrowed(surfaces.graph.nodes, surfaces.graph.count))
            .transform_error([&](const field_lowered& answer) { return field_failure(surfaces.fields, answer); })
            .and_then([&](Field_plan made) {
                plan_ = std::move(made);
                evaluations_.resize(plan_.evaluations.size());
                shares_.resize(plan_.shares.size());
                return each(std::views::zip(surfaces.nodes, plan_.stages), [&](const auto& entry) { return keep_stage(std::get<0>(entry), std::get<1>(entry)); });
            });
    });
}

// --- [PREPARATION]

auto Evaluations::counted(std::size_t share) -> id<MTLBuffer> {
    auto& storing = recorder_.storing;
    const id<MTLBuffer> found = storing.copy(std::array{field_distribution{}});
    const auto plane = plane_over(std::nullopt);
    storing.outcome = storing.outcome.and_then([&] { return plane.transform([](const Plane&) static {}); });
    std::ranges::for_each(std::views::indices(plane ? 1 : 0), [&](int) {
        const auto& drawn = *plane;
        draw(drawn, plan_.shares[share].field, field_lane_x);
        std::ranges::for_each(std::array{"shading_area_reached", "shading_area_counted"}, [&](const char* kernel) {
            recorder_.enqueue(
                {.kernel = {.name = kernel},
                    .grid = MTLSizeMake(drawn.texture.width, drawn.texture.height, 1U),
                    .textures = {drawn.texture},
                    .arguments = {{.slot = 0U, .value = Range{.buffer = found}}}});
        });
    });
    return found;
}

auto Evaluations::prepare() -> void {
    const auto counted_fields = data::outcomes::iterate(measurements(), [this](const std::vector<field_measurement>& measured) {
        const auto asked = graph_of(nodes_, measured);
        const auto ready = [&](std::size_t share) {
            return recorder_.storing.outcome && shares_[share] == nullptr && lowered(asked, {}, std::span{&plan_.shares[share].field, 1UZ}).refusal != field_refusal_distribution;
        };
        const auto next = std::views::indices(shares_.size()) | std::views::filter(ready) | std::ranges::to<std::vector>();
        const auto counts = next | std::views::transform(std::bind_front(&Evaluations::counted, this)) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::zip(next, counts), [this](const auto& entry) {
            const auto found = recorder_.landed<field_distribution>(std::get<1>(entry));
            shares_[std::get<0>(entry)] = found.empty() ? nullptr : std::make_unique<field_distribution>(found.front());
        });
        return next.empty() ? std::nullopt : std::optional{measurements()};
    });
    prepared_ = recorder_.storing.outcome && counted_fields.size() == shares_.size();
    std::ranges::for_each(std::views::indices(evaluations_.size()), std::bind_front(&Evaluations::lower, this));
    std::ranges::for_each(guides_, std::bind_front(&Evaluations::prepare_guide, this));
    std::ranges::for_each(std::views::zip(stages_, program_->surfaces.nodes, plan_.stages), [this](const auto& row) {
        const auto& [stage, node, followed] = row;
        fit_bonds(recorder_, domain_, *program_->library->catalog->record(node.stage), node.made, followed.controls, stage.record);
        std::ranges::for_each(stage.guides, [&](const auto& entry) {
            const auto& [index, offsets] = entry;
            const auto& guide = guides_[index];
            auto map = guide.plane ? guide.plane->map : material_field_map{};
            map.source = guide.source.gpuAddress;
            std::ranges::for_each(offsets, [&](std::size_t offset) { put(contents_of(stage.record).subspan(offset), map); });
        });
    });
    follow();
}

auto Evaluations::forget() -> void {
    prepared_ = false;
    std::ranges::for_each(shares_, [](std::unique_ptr<field_distribution>& held) static { held.reset(); });
}

auto Evaluations::follow() -> void {
    const auto measured = measurements();
    const auto samples = std::views::zip(plan_.evaluations, evaluations_) | std::views::transform([this](const auto& entry) {
        const auto& [stated, held] = entry;
        return Field_samples{.address = held.samples.gpuAddress, .stride = sample_size_ * stated.samples(texels_), .each = stated.reach == field_reach_surface ? 0U : 1U};
    }) | std::ranges::to<std::vector>();
    auto followers = std::views::zip(stages_, plan_.stages) | std::views::filter([&](const auto& entry) { return prepared_ && texels_ > 0U && !std::get<1>(entry).controls.empty(); });
    std::ranges::for_each(followers, [&](auto entry) {
        auto& [stage, followed] = entry;
        stage.following =
            recorder_.storing.kept([&] { return uploaded(recorder_.storing.memory, followed_record(followed, samples, measured)).transform([](const Uploaded& held) static { return held.buffer; }); });
    });
}

auto Evaluations::resize(std::uint32_t across) -> void {
    texels_ = std::size_t{across} * across;
    std::ranges::for_each(std::views::zip(plan_.evaluations, evaluations_), [&](auto entry) {
        auto& [stated, held] = entry;
        held.samples = recorder_.storing.room<std::byte>(sample_size_ * stated.results.size() * stated.samples(texels_));
    });
    follow();
}

auto Evaluations::supply(std::size_t evaluation, std::map<std::uint32_t, Field_maps> maps) -> void {
    auto& held = evaluations_[evaluation];
    const bool changed = maps != held.maps;
    held.maps = std::move(maps);
    std::ranges::for_each(std::views::indices(changed ? 1 : 0), [this, evaluation](int) { lower(evaluation); });
}

auto Evaluations::held_bytes() const -> Held_bytes {
    const auto texel = domain_.bounds.placement.texel;
    const auto plane = texel > 0.0F ? static_cast<double>(plane_side(domain_.size().x, texel) * plane_side(domain_.size().y, texel) * sizeof(simd_float2)) : 0.0;
    const auto drawn = std::ranges::fold_left(
        guides_, std::uint64_t{}, [](std::uint64_t held, const Guide& guide) static { return held + guide.source.allocatedSize + (guide.plane ? guide.plane->texture.allocatedSize : 0U); });
    return {.kept = static_cast<double>(drawn), .working = plane * static_cast<double>(shares_.size())};
}

// --- [PASSES]

auto Evaluations::evaluating(bool losing, const Tile& tile, const material_region& region, std::size_t evaluation, const std::function<id<MTLBuffer>(std::size_t)>& state) const -> scheduling::Pass {
    const auto& stated = plan_.evaluations[evaluation];
    const auto& own = evaluations_[evaluation];
    const auto held = stated.surfaces | std::views::transform([&](std::uint32_t node) { return state(node); }) | std::ranges::to<std::vector>();
    std::vector<material_held_surface> surfaces(stated.surfaces.empty() ? 1U : stated.surfaces.back());
    std::ranges::for_each(std::views::zip(stated.surfaces, held), [&](const auto& entry) {
        const auto& [node, texels] = entry;
        surfaces[node - 1U].texels = texels.gpuAddress;
    });
    const scheduling::Kernel kernel{
        .name = "material_fields", .constants = {{.index = 3U, .value = static_cast<std::uint32_t>(losing), .type = scheduling_constant_type_bool}, {.index = field_kinds_constant, .value = own.kinds}}
    };
    auto pass = Recorder::pass(kernel, tile, {}, {{0U, own.chain}, {3U, state(stated.before)}, {4U, own.samples}}, region);
    pass.grid = stated.reach == field_reach_surface ? MTLSizeMake(1U, 1U, 1U) : MTLSizeMake(tile.width, tile.height, 1U);
    pass.arguments.push_back({.slot = 1U, .value = bytes(stated.reach)});
    pass.arguments.push_back({.slot = 5U, .value = std::as_bytes(std::span{surfaces}) | std::ranges::to<std::vector>()});
    pass.reached.append_range(own.textures);
    pass.reached.append_range(held);
    return pass;
}

auto Evaluations::record(std::size_t stage) const -> std::span<const std::byte> { return stage < stages_.size() ? contents_of(stages_[stage].record) : std::span<const std::byte>{}; }

auto Evaluations::needed(std::size_t stage) const -> std::vector<std::size_t> {
    auto read = plan_.stages[stage].followed | std::views::transform(&Followed_result::evaluation) | std::ranges::to<std::vector>();
    std::ranges::sort(read);
    read.erase(std::ranges::unique(read).begin(), read.end());
    return read;
}

auto Evaluations::bind(scheduling::Pass& pass, std::size_t stage) const -> void {
    const auto& held = stages_[stage];
    pass.arguments.push_back({.slot = 0U, .value = Range{.buffer = held.record}});
    pass.arguments.push_back(held.following != nil ? scheduling::Argument{.slot = 1U, .value = Range{.buffer = static_cast<id<MTLBuffer> _Nonnull>(held.following)}}
                                                   : scheduling::Argument{.slot = 1U, .value = bytes(material_following{})});
    const bool spatial = domain_.spatial && !held.guides.empty();
    pass.kernel.constants.insert(pass.kernel.constants.end(), spatial ? 1U : 0U, {.index = material_spatial_guides_constant, .value = 1U, .type = scheduling_constant_type_bool});
    const auto kinds = std::ranges::fold_left(std::views::keys(held.guides), 0U, [this](std::uint32_t seen, std::size_t index) { return seen | guides_[index].kinds; });
    pass.kernel.direct.insert(pass.kernel.direct.end(), spatial ? 1U : 0U, scheduling::Function{.name = "material_guide_sample", .constants = {{.index = field_kinds_constant, .value = kinds}}});
    std::ranges::for_each(std::views::keys(held.guides), [&](std::size_t index) {
        const auto& guide = guides_[index];
        pass.reached.append_range(filled(guide.source));
        pass.reached.append_range(guide.pictures);
    });
    pass.reached.append_range(held.textures);
    pass.reached.append_range(needed(stage) | std::views::transform([this](std::size_t evaluation) { return evaluations_[evaluation].samples; }));
}

}
