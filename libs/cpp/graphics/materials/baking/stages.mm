#include "stages.hpp"

#import <Metal/MTLTexture.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <iterator>
#include <ranges>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.hpp"

using graphics::scheduling::bytes;
using graphics::scheduling::Digest;

namespace graphics::materials {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto resolve_control(material_varying control, std::vector<id<MTLAllocation>>& reached, std::span<const Relief_field_map> derived) -> material_varying {
    auto& field = control.field;
    const bool sheltered = field.kind == material_field_kind_cavity;
    const auto found = std::ranges::find_if(derived, [&](const Relief_field_map& held) { return held.kind == field.kind && std::is_eq(held.radius <=> field.radius); });
    const id<MTLTexture> texture = found != derived.end() ? found->texture : borrowed(field.image);
    reached.insert(reached.end(), texture != nil ? 1U : 0U, texture);
    const bool unstated = std::is_eq(field.least <=> field.most);
    const std::pair ends{unstated ? 0.0F : field.least, unstated ? 1.0F : field.most};
    field.image = texture != nil ? std::bit_cast<void*>(texture.gpuResourceID) : nullptr;
    field.least = sheltered ? 1.0F - ends.first : ends.first;
    field.most = sheltered ? 1.0F - ends.second : ends.second;
    field.scale = sheltered || field.kind == material_field_kind_curvature ? 0.0F : field.scale;
    field.lane = sheltered ? 3U : field.lane;
    return control;
}

auto varying_words(std::span<const material_varying> controls) -> std::size_t {
    return std::ranges::fold_left(controls, 0UZ, [](std::size_t held, const material_varying& control) static { return held + control.lanes; });
}

auto rounded(double value) -> double {
    int octave{};
    const auto share = std::frexp(value, &octave);
    return std::ldexp(std::rint(share * 8.0), octave);
}

auto workload_of(const Library& library, const Node& node, float texel) -> std::uint64_t {
    const auto add = [](Digest held, double value) static { return held.add(std::bit_cast<std::uint64_t>(value)); };
    auto stated = library.listing(node.stage)->parameters | std::views::transform([&](const material_parameter& parameter) {
        return std::views::indices(std::size_t{parameter.lanes}) | std::views::transform([&, parameter](std::size_t lane) {
            const auto value = loaded(node.record, parameter, lane);
            return parameter.scalar == material_scalar_float32 ? rounded(value) : value;
        });
    }) | std::views::join;
    auto varied = node.varying | std::views::transform([](const material_varying& control) static {
        return std::views::indices(std::size_t{control.lanes})
               | std::views::transform([control](std::size_t lane) { return std::array{static_cast<double>(control.offset), rounded(control.least[lane]), rounded(control.most[lane])}; })
               | std::views::join;
    }) | std::views::join;
    return std::ranges::fold_left(varied, std::ranges::fold_left(stated, add(Digest{}, std::ilogb(texel)), add), add).value();
}

}

// --- [STORAGE]

auto Stages::open(std::shared_ptr<const Program> stated) -> void {
    program = std::move(stated);
    const auto& nodes = program->surfaces.nodes;
    scratch_.clear();
    value_size_ = std::ranges::fold_left(nodes, 0UZ, [](std::size_t held, const Node& node) static { return std::max(held, varying_words(node.varying) * sizeof(std::uint32_t)); });
    workloads.assign_range(nodes | std::views::transform([this](const Node& node) { return workload_of(*program->library, node, recorder.domain.texel()); }));
    buffers_.assign_range(nodes | std::views::transform([this](const Node& node) { return Stage_buffers{.record = recorder.storing.copy(node.record)}; }));
}

auto Stages::resize(std::uint32_t across) -> void {
    side = across;
    scratch_.clear();
    kept_.clear();
}

auto Stages::tile_bytes() const -> std::size_t {
    const auto& library = *program->library;
    const auto copies = recorder.domain.bounds.overlap > 0.0F ? 4U : 1U;
    const auto live = std::ranges::max(program->slots) + 1U;
    const auto exposure = std::ranges::contains(program->surfaces.nodes, weathering_stage, &Node::stage) ? library.state_size : 0U;
    return std::max(copies * live * library.state_size + exposure + value_size_ + library.share_size, 1UZ);
}

auto Stages::scratch_buffer(const std::string& name, std::size_t size) -> id<MTLBuffer> {
    const auto found = scratch_.find(name);
    return found != scratch_.end() ? found->second : scratch_.emplace(name, recorder.storing.room<std::byte>(size)).first->second;
}

auto Stages::forget_controls() -> void {
    std::ranges::for_each(buffers_, [](Stage_buffers& stage) static { stage.controls = nil; });
}

auto Stages::forget() -> void {
    kept_.clear();
    scratch_.clear();
    placement.reset();
    keeping = false;
}

// --- [KEPT_SURFACES]

auto Stages::live_at(std::size_t cut) const -> std::vector<std::size_t> {
    const auto& nodes = program->surfaces.nodes;
    auto read = program->upstream[nodes.size()]
                | std::views::filter([=](std::size_t index) { return index >= cut; })
                | std::views::transform([&](std::size_t index) {
                      const auto& node = nodes[index];
                      return std::array{std::size_t{node.before}, node.second != 0U ? std::size_t{node.second} : std::size_t{node.before}};
                  })
                | std::views::join
                | std::views::filter([=](std::size_t surface) { return surface <= cut; })
                | std::ranges::to<std::vector>();
    std::ranges::sort(read);
    read.erase(std::ranges::unique(read).begin(), read.end());
    return read;
}

auto Stages::keep(const Window& source, std::uint32_t reduction, double room) -> void {
    const std::array place{source.first.x, source.first.y, source.size.x, source.size.y, std::int64_t{reduction}};
    const auto surfaces = std::ranges::fold_left(kept_, 0UZ, [&](std::size_t held, const Surface_cut& cut) { return held + live_at(cut.at).size(); });
    const auto size = static_cast<double>(surfaces * program->library->state_size) * source.texels();
    const bool moved = std::exchange(kept_place_, place) != place;
    std::ranges::for_each(kept_ | std::views::filter([=](const Surface_cut&) { return moved; }), [](Surface_cut& cut) static { cut.tiles.clear(); });
    std::erase_if(kept_, [&](const Surface_cut&) { return size > room; });
}

auto Stages::keep_before(std::size_t unchanged) -> void {
    std::erase_if(kept_, [&](const Surface_cut& cut) { return cut.at > unchanged; });
    kept_.insert(kept_.end(), unchanged < program->surfaces.nodes.size() && (kept_.empty() || kept_.back().at < unchanged) ? 1U : 0U, Surface_cut{.at = unchanged});
}

auto Stages::finish_keeping() -> void { kept_.erase(kept_.begin(), kept_.empty() ? kept_.begin() : std::prev(kept_.end())); }

// --- [FORMING]

auto Stages::region_within(const Tile& tile, const Relief_survey& survey) const -> Material_region {
    const auto& domain = recorder.domain;
    auto settings = domain.region(tile, side);
    const auto place = [&](int axis, std::uint32_t first) { return survey.mapped.spans(axis, domain.extent) ? first : static_cast<std::uint32_t>(tile.lattice[axis] - survey.mapped.first[axis]); };
    settings.mapped = {.x = place(0, tile.first.x), .y = place(1, tile.first.y)};
    settings.measured = domain.over(survey.mapped);
    return settings;
}

auto Stages::encode(const Tile& tile, std::size_t index, id<MTLBuffer> before, id<MTLBuffer> _Nullable second, id<MTLBuffer> after, std::optional<const Relief_survey&> measured) -> void {
    const auto& node = program->surfaces.nodes[index];
    const auto derived = measured.transform([](const Relief_survey& survey) static { return std::span<const Relief_field_map>{survey.derived}; }).value_or(std::span<const Relief_field_map>{});
    auto settings = measured ? region_within(tile, *measured) : recorder.domain.region(tile, side);
    settings.windowed = measured ? 1U : 0U;
    settings.words = static_cast<std::uint32_t>(varying_words(node.varying));
    settings.controls = static_cast<std::uint32_t>(node.varying.size());
    const id<MTLBuffer> values = settings.words > 0U ? scratch_buffer("values", value_size_ * tile_texels()) : nil;
    const id<MTLBuffer> shares = settings.words > 0U ? scratch_buffer("shares", program->library->share_size * tile_texels()) : nil;
    auto own = settings;
    std::vector<material_varying> controls{};
    controls.reserve(node.varying.size());
    std::ranges::for_each(node.varying, [&](const material_varying& control) {
        own.led = control.offset == 0U ? 1U : 0U;
        auto varying = Recorder::pass({.name = "material_varied"}, tile, {}, {{3U, before}, {5U, values}, {6U, shares}}, own);
        const auto& bound = controls.emplace_back(resolve_control(control, varying.reached, derived));
        varying.arguments.push_back({.slot = 4U, .value = bytes(bound)});
        recorder.enqueue(varying);
        own.word += control.lanes;
    });
    settings.led = std::ranges::contains(controls, 0U, &material_varying::offset) ? 1U : 0U;
    auto& stage = buffers_[index];
    const bool reuse = stage.controls != nil && stage.fields == derived.data();
    stage.controls = controls.empty() || reuse ? stage.controls : recorder.storing.copy(controls);
    stage.fields = derived.data();
    auto operation = Recorder::pass(
        stage_kernel(node.stage, !controls.empty()), tile, {}, {{0U, stage.record}, {1U, stage.controls}, {3U, before}, {4U, after}, {5U, second}, {6U, shares}, {7U, values}}, settings);
    operation.workload = workloads[index];
    recorder.enqueue(operation);
}

auto Stages::form(const Tile& tile, metal_grid_origin continued, std::size_t count) -> id<MTLBuffer> {
    const auto& nodes = program->surfaces.nodes;
    const auto& bounds = recorder.domain.bounds;
    const auto state_size = program->library->state_size;
    const std::array key{tile.first.x, tile.first.y, tile.width, tile.height, continued.x, continued.y};
    const bool finishes = keeping && count == nodes.size();
    const auto resumed = std::ranges::find_last_if(kept_, [&](const Surface_cut& cut) { return finishes && cut.tiles.contains(key); });
    const auto start = resumed.empty() ? std::nullopt : std::optional{resumed.front().at};
    auto owned = start ? resumed.front().tiles.at(key) : std::map<std::size_t, id<MTLBuffer>>{};
    auto taking = kept_ | std::views::filter([&](const Surface_cut& cut) { return finishes && (!start || cut.at > *start); });
    std::ranges::for_each(taking, [&](const Surface_cut& cut) {
        std::ranges::for_each(live_at(cut.at) | std::views::filter([&](std::size_t surface) { return !start || surface > *start; }),
            [&](std::size_t surface) { owned.try_emplace(surface, recorder.storing.room<std::byte>(state_size * side * tile.height)); });
    });
    const auto state = [&](std::size_t surface) {
        const auto held = owned.find(surface);
        return held != owned.end() ? held->second
                                   : scratch_buffer("state " + std::to_string(continued.x + 2U * continued.y) + ' ' + std::to_string(program->slots[surface]), state_size * tile_texels());
    };
    const auto surround = [&](const Relief_survey& survey, id<MTLBuffer> _Nullable before, id<MTLBuffer> after) {
        std::ranges::for_each(data::outcomes::borrowed(survey.around ? &*survey.around : nullptr), [&](const Exposure_maps& held) {
            auto settings = region_within(tile, survey);
            settings.finest = held.finest;
            settings.lane = held.lane;
            settings.windowed = held.windowed;
            recorder.enqueue(Recorder::pass({.name = "material_surrounded"},
                tile,
                {held.sky, held.curvature, held.ground, held.runoff, held.regions, held.heights, held.washed, borrowed(environment.given.mesh)},
                {{3U, before}, {4U, after}},
                settings));
        });
    };
    const auto apply = [&](std::size_t surface) {
        std::ranges::for_each(surveys.measured ? surveys.at(surveys.sites[surface].output) : std::nullopt, [&](const Relief_survey& survey) { surround(survey, nil, state(surface)); });
    };
    const auto maps = placement.value_or(Placement_maps{});
    std::ranges::for_each(start ? std::nullopt : std::optional{recorder.domain.region(tile, side, continued)}, [&](const Material_region& settings) {
        recorder.enqueue(Recorder::pass({.name = "material_placed"},
            tile,
            {borrowed(bounds.positions), borrowed(bounds.charts), maps.relief, maps.distances, maps.units, borrowed(environment.given.mesh)},
            {{3U, maps.stock}, {4U, state(0U)}, {5U, maps.rows}, {6U, maps.outlines}},
            settings));
        apply(0U);
    });
    std::ranges::for_each(program->upstream[count] | std::views::filter([&](std::size_t index) { return !start || index >= *start; }), [&](std::size_t index) {
        const auto& node = nodes[index];
        const auto site = surveys.measured ? surveys.sites[index + 1U] : Stage_surveys{};
        const auto input = surveys.at(site.input).and_then([](const Relief_survey& survey) static { return survey.around ? std::optional<const Relief_survey&>{survey} : std::nullopt; });
        const auto scoped = [&] {
            const id<MTLBuffer> buffer = scratch_buffer("exposure input", state_size * tile_texels());
            surround(*input, state(node.before), buffer);
            return buffer;
        };
        encode(tile, index, input ? scoped() : state(node.before), node.second != 0U ? state(node.second) : nil, state(index + 1U), surveys.at(site.fields));
        apply(index + 1U);
    });
    std::ranges::for_each(taking, [&](Surface_cut& cut) { std::ranges::for_each(live_at(cut.at), [&](std::size_t surface) { cut.tiles[key].emplace(surface, state(surface)); }); });
    return state(count);
}

}
