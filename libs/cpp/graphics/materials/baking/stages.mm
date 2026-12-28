#include "stages.hpp"

#import <Metal/MTLTexture.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <functional>
#include <iterator>
#include <limits>
#include <ranges>
#include <tuple>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "graphics/materials/coatings/films.h"
#include "graphics/materials/loss.h"
#include "graphics/materials/sampling/pages.h"
#include "graphics/scheduling/plan.hpp"

using graphics::scheduling::bytes;
using graphics::scheduling::Digest;
using graphics::scheduling::filled;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::viewed;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto depth_size = sizeof(packed_float3);
constexpr Texels sample_size{.x = 64, .y = 64};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rounded(double value) -> double {
    int octave{};
    const auto share = std::frexp(value, &octave);
    return std::ldexp(std::rint(share * 8.0), octave);
}

auto workload_of(const Catalog& catalog, const Node& node, float texel) -> std::uint64_t {
    const auto add = [](Digest held, double value) static { return held.add(std::bit_cast<std::uint64_t>(value)); };
    const auto answered_by = [&](Digest held, const field_response& response) {
        return std::ranges::fold_left(viewed(response.knots.first, response.knots.count), add(held, response.knots.count), [&](Digest sum, const field_knot& knot) {
            return std::ranges::fold_left(
                std::array{knot.value.x, knot.value.y, knot.value.z, knot.value.w}, sum, [&](Digest total, float lane) { return add(total, rounded(static_cast<double>(lane))); });
        });
    };
    const auto stated = [&](this const auto& self, Digest held, const Definition& of, std::span<const std::byte> record) -> Digest {
        return std::ranges::fold_left(std::views::zip(of.parameters, of.parts), held, [&](Digest sum, const auto& row) -> Digest {
            const auto& [parameter, part] = row;
            const auto own = record.subspan(parameter.offset);
            const auto entries = [&](Digest begun, std::span<const std::byte> rows, std::size_t count) {
                return std::ranges::fold_left(std::views::indices(count), begun, [&](Digest total, std::size_t index) { return self(total, *part, rows.subspan(index * part->size, part->size)); });
            };
            const auto numbers = [&] {
                const bool draws = (parameter.flags & material_parameter_flags_seed) != 0U;
                const auto words = draws ? 0UZ : std::size_t{std::max(1U, parameter.count)} * parameter.lanes;
                return std::ranges::fold_left(std::views::indices(words), sum, [&](Digest total, std::size_t index) {
                    return add(total, with_scalar(parameter.scalar, [&]<typename Number> {
                        const auto value = static_cast<double>(got<Number>(own.subspan(index * sizeof(Number))));
                        return std::floating_point<Number> ? rounded(value) : value;
                    }));
                });
            };
            const auto rows = [&] {
                const auto list = got<field_knot_rows>(own);
                const void* const first = list.first;
                return entries(add(sum, list.count), viewed(static_cast<const std::byte*>(first), list.count * part->size), list.count);
            };
            switch (parameter.kind) {
            case material_parameter_kind_number:
            case material_parameter_kind_color:
            case material_parameter_kind_choice:
            case material_parameter_kind_entry:
            case material_parameter_kind_surface:
                return numbers();
            case material_parameter_kind_word:
            case material_parameter_kind_picture:
                return sum;
            case material_parameter_kind_part:
                return entries(sum, own, std::max(1U, parameter.count));
            case material_parameter_kind_rows:
                return rows();
            case material_parameter_kind_guide:
                return answered_by(sum, got<material_guide>(own).response);
            case material_parameter_kind_response:
                return answered_by(sum, got<field_response>(own));
            }
            __builtin_verbose_trap("material_parameter_kind", "the kind is no enumerator");
        });
    };
    const auto begun = stated(add(Digest{}, std::ilogb(texel)), *catalog.record(node.stage), node.made.record);
    return std::ranges::fold_left(node.made.controls, begun, [&](Digest held, const field_control& control) {
        return answered_by(std::ranges::fold_left(std::array{control.offset, control.lanes, control.rows, control.row}, held, add), control.response);
    }).value();
}

auto span_of(const Definition& of, std::span<const std::byte> record) -> float {
    const auto film = [&] {
        const auto stated = got<material_film>(record);
        return stated.thickness > 0.0F ? std::max(stated.leveling, stated.filling) : 0.0F;
    };
    const auto inside = [&] {
        return std::ranges::fold_left(std::views::zip(of.parameters, of.parts), 0.0F, [&](float widest, const auto& row) {
            const auto& [parameter, part] = row;
            const auto own = record.subspan(parameter.offset);
            const bool listed = parameter.kind == material_parameter_kind_rows;
            const auto list = listed ? got<field_knot_rows>(own) : field_knot_rows{};
            const void* const first = list.first;
            const auto count = part == nullptr ? 0UZ : listed ? std::size_t{list.count} : parameter.kind == material_parameter_kind_part ? std::size_t{std::max(1U, parameter.count)} : 0UZ;
            const auto rows = listed && count > 0U ? viewed(static_cast<const std::byte*>(first), count * part->size) : own;
            return std::ranges::fold_left(
                std::views::indices(count), widest, [&](float held, std::size_t index) { return std::max(held, span_of(*part, rows.subspan(index * part->size, part->size))); });
        });
    };
    return of.name == film_record ? film() : inside();
}

}

// --- [TILES] ---------------------------------------------------------------------------

struct Stages::Tile_run {
    Stages& stages;
    const Tile& tile;
    metal_grid_origin continued;
    std::size_t count;
    Kept_tile held{};
    const Forming_plan& plan{stages.plans_[count]};
    const Library& library{*stages.program->library};
    Recorder& recorder{stages.recorder};
    std::vector<std::size_t> scoped{};
    std::map<std::size_t, std::vector<std::size_t>> evaluated{};

    // --- [STORAGE]

    auto scratch(const char* name, std::size_t entries, std::size_t size) const -> id<MTLBuffer> _Nullable {
        return entries != 0U ? stages.scratch_buffer(name, entries * size * stages.tile_texels()) : nil;
    }

    auto state(std::size_t value) const -> id<MTLBuffer> {
        const auto kept = held.states.find(value);
        const auto shared = [&] {
            return stages.scratch_buffer("state " + std::to_string(continued.x + 2U * continued.y) + ' ' + std::to_string(plan.slots[value]), library.state_size * stages.tile_texels());
        };
        return kept != held.states.end() ? kept->second : shared();
    }

    auto known(std::size_t value) const -> id<MTLBuffer> _Nullable { return value != 0U ? state(value) : nil; }

    auto depths() const -> id<MTLBuffer> _Nullable { return held.depths != nil ? held.depths : scratch("depths", stages.most(&Forming_plan::depths), depth_size); }

    auto places() const -> id<MTLBuffer> _Nullable { return held.places != nil ? held.places : scratch("places", stages.most(&Forming_plan::places), stages.place_size_); }

    auto losses() const -> id<MTLBuffer> _Nullable { return held.losses != nil ? held.losses : scratch("losses", stages.most(&Forming_plan::losses), sizeof(Stored_loss)); }

    auto worn() const -> id<MTLBuffer> _Nullable { return scratch("worn", stages.most(&Forming_plan::rows), depth_size); }

    auto reached() const -> id<MTLBuffer> _Nullable { return scratch("reached", stages.most(&Forming_plan::rows) != 0U ? 1U : 0U, 1U); }

    auto risen() const -> id<MTLBuffer> _Nullable { return scratch("risen", stages.depths_ != nil ? plan.rows : 0U, sizeof(float)); }

    auto range(id<MTLBuffer> _Nullable buffer, std::size_t entry, std::size_t size) const -> std::optional<Range> {
        return filled(entry != 0U ? buffer : nil).transform([&](id<MTLBuffer> found) { return Range{.buffer = found, .offset = (entry - 1U) * size * stages.tile_texels()}; });
    }

    auto address(id<MTLBuffer> _Nullable buffer, std::size_t entry, std::size_t size) const -> std::uint64_t {
        return range(buffer, entry, size).transform([](const Range& found) static { return found.buffer.gpuAddress + found.offset; }).value_or(0U);
    }

    static auto bind(Pass& pass, std::size_t slot, std::optional<Range> found) -> void {
        std::ranges::for_each(found, [&](const Range& range) { pass.arguments.push_back({.slot = slot, .value = range}); });
    }

    auto region() const -> Material_region { return recorder.domain.region(tile, stages.side, continued); }

    auto standing(const Forming_step& step, std::size_t place, Material_region settings) const -> Material_region {
        settings.moved = stages.points || (place + step.span != 0U && recorder.domain.bounds.positions == nullptr) ? 1U : 0U;
        settings.spanned = step.span != 0U ? stages.spans_[step.span - 1U] : 0.0F;
        return settings;
    }

    auto around_points(Pass pass) const -> Pass {
        std::ranges::for_each(stages.points, [&](const Stage_points& points) {
            pass.kernel.constants.push_back({.index = material_points_constant, .value = 1U, .type = scheduling_constant_type_bool});
            pass.arguments.append_range(points.around);
        });
        return pass;
    }

    // --- [HISTORY]

    auto remember(Pass& pass, const Material_history& history) const -> void {
        std::ranges::for_each(stages.losing_ ? std::optional{history} : std::nullopt, [&](const Material_history& stated) {
            pass.arguments.push_back({.slot = material_history_slot, .value = bytes(stated)});
            const auto reach = [](std::vector<id<MTLAllocation>>& into, id<MTLBuffer> _Nullable buffer) static {
                std::ranges::for_each(filled(buffer), [&](id<MTLBuffer> found) { into.push_back(found); });
            };
            const bool shows = history.worn != 0U;
            reach(history.kept != 0U ? pass.written : pass.reached, (history.kept | history.top) != 0U ? depths() : nil);
            reach(pass.reached, history.taken != 0U ? losses() : nil);
            reach(pass.written, history.risen != 0U ? risen() : nil);
            reach(pass.reached, shows ? worn() : nil);
            reach(pass.reached, shows ? reached() : nil);
        });
    }

    auto below(const Forming_step& step) const -> Material_history {
        return {
            .kept = 0U,
            .top = 0U,
            .base = 0U,
            .worn = address(worn(), step.worn, depth_size),
            .taken = 0U,
            .found = 0U,
            .reached = address(reached(), step.worn != 0U ? 1U : 0U, 1U),
            .risen = 0U,
            .level = 0U,
            .sunk = step.worn == 0U ? stages.sunk_[step.node] : 0.0F,
            .spanned = 0.0F
        };
    }

    // --- [SURROUNDINGS]

    auto surveyed(std::optional<std::size_t> Stage_surveys::* part, std::size_t surface) const -> std::optional<const Relief_survey&> {
        const auto& surveys = stages.surveys;
        return surveys.measured
                   ? surveys.at(surveys.sites[surface].*part).and_then([](const Relief_survey& survey) static { return survey.around ? std::optional<const Relief_survey&>{survey} : std::nullopt; })
                   : std::nullopt;
    }

    auto surround(const Forming_step& step, std::optional<const Relief_survey&> survey, id<MTLBuffer> _Nullable before, id<MTLBuffer> after) const -> void {
        std::ranges::for_each(survey, [&](const Relief_survey& found) {
            const auto& maps = *found.around;
            auto settings = standing(step, step.stands, stages.region_within(tile, continued, found));
            settings.finest = maps.finest;
            settings.lane = maps.lane;
            settings.windowed = maps.windowed;
            recorder.enqueue(around_points(Recorder::pass({.name = "material_surrounded"},
                tile,
                {maps.sky, maps.curvature, maps.ground, maps.runoff, maps.regions, maps.heights, maps.washed, borrowed(stages.environment.given.mesh), maps.soil, maps.unworn},
                {{3U, before}, {4U, after}, {5U, step.worn != 0U ? reached() : nil}},
                settings)));
        });
    }

    auto exposes(const Forming_step& step) const -> bool { return surveyed(&Stage_surveys::input, step.node + 1U).has_value(); }

    auto ground_of(const Forming_step& step) -> id<MTLBuffer> {
        const std::vector wanted{step.node, step.before, step.worn};
        const auto exposed = [&] {
            const id<MTLBuffer> buffer = stages.scratch_buffer("exposure input", library.state_size * stages.tile_texels());
            surround(step, std::exchange(scoped, wanted) != wanted ? surveyed(&Stage_surveys::input, step.node + 1U) : std::nullopt, state(step.before), buffer);
            return buffer;
        };
        return exposes(step) ? exposed() : state(step.before);
    }

    // --- [FIELDS]

    auto evaluate(const Forming_step& step, id<MTLBuffer> ground, std::size_t evaluation) -> void {
        auto& evaluations = stages.evaluations;
        const auto& stated = evaluations.plan.evaluations[evaluation];
        const auto& named = stages.inputs_[step.node].named;
        const auto before = std::size_t{stages.program->surfaces.nodes[step.node].before};
        const auto value = [&](std::size_t surface) { return surface == before ? step.met() : step.named[static_cast<std::size_t>(std::ranges::find(named, surface) - named.begin())]; };
        const bool follows = stated.before == before;
        const bool sinks = step.worn == 0U && stages.sunk_[step.node] > 0.0F;
        std::vector wanted{value(stated.before), follows ? step.worn : 0U, follows && (sinks || exposes(step)) ? step.node + 1U : 0U};
        wanted.append_range(stated.surfaces | std::views::transform(value));
        const auto run = [&](std::size_t) {
            const auto survey = stages.surveys.behind(evaluation);
            auto settings = standing(step, step.stands, survey ? stages.region_within(tile, continued, *survey) : region());
            settings.windowed = survey ? 1U : 0U;
            evaluations.supply(evaluation, stages.surveys.maps_of(evaluation));
            const auto [kernel, workload] = stages.evaluating(step, evaluation);
            auto pass = evaluations.evaluating(kernel, tile, settings, evaluation, [&](std::size_t surface) { return surface == before && step.found == 0U ? ground : state(value(surface)); });
            pass.workload = workload;
            remember(pass, below(step));
            recorder.enqueue(around_points(std::move(pass)));
        };
        std::ranges::for_each(std::exchange(evaluated[evaluation], wanted) != wanted ? std::optional{evaluation} : std::nullopt, run);
    }

    // --- [STEPS]

    auto called(const Forming_step& step, id<MTLBuffer> ground, const std::map<std::size_t, id<MTLBuffer> _Nullable>& buffers) -> Pass {
        std::ranges::for_each(stages.evaluations.needed(step.node), [&](std::size_t evaluation) { evaluate(step, ground, evaluation); });
        const auto [kernel, workload] = stages.forming(step);
        auto pass = Recorder::pass(kernel, tile, {}, buffers, region());
        stages.evaluations.bind(pass, step.node);
        pass.workload = workload;
        return pass;
    }

    auto start(const Forming_step& step) const -> void {
        const auto settings = standing(step, step.place, region());
        const auto over_domain = [&] {
            const auto& bounds = recorder.domain.bounds;
            const auto maps = stages.placement.value_or(Placement_maps{});
            return Recorder::pass({.name = "material_placed"},
                tile,
                {borrowed(bounds.positions), borrowed(bounds.charts), maps.relief, maps.distances, maps.units, borrowed(stages.environment.given.mesh)},
                {{3U, maps.stock}, {4U, state(step.after)}, {5U, maps.rows}, {6U, maps.outlines}},
                settings);
        };
        const auto at_points = [&](const Stage_points& points) {
            auto pass = Recorder::pass({.name = points.kernel}, tile, points.textures, {{4U, state(step.after)}}, settings);
            pass.arguments.append_range(points.arguments);
            return pass;
        };
        auto placing = stages.points ? at_points(*stages.points) : over_domain();
        bind(placing, 7U, range(places(), step.place, stages.place_size_));
        recorder.enqueue(placing);
        surround(step, surveyed(&Stage_surveys::output, 0U), nil, state(step.after));
    }

    auto lose(const Forming_step& step) -> void {
        const id<MTLBuffer> ground = ground_of(step);
        auto losing = called(step, ground, {{3U, ground}});
        bind(losing, 4U, range(losses(), step.taken, sizeof(Stored_loss)));
        bind(losing, 5U, range(places(), step.moved, stages.place_size_));
        recorder.enqueue(losing);
    }

    auto form(const Forming_step& step) -> void {
        const id<MTLBuffer> ground = ground_of(step);
        const id<MTLBuffer> after = state(step.after);
        const id<MTLBuffer> _Nullable found = known(step.found);
        const id<MTLBuffer> _Nullable level = known(step.level);
        auto forming = called(step, ground, {{4U, after}, {5U, known(step.second)}});
        auto history = below(step);
        history.kept = address(depths(), step.kept, depth_size);
        history.top = address(depths(), step.top, depth_size);
        history.base = address(depths(), step.base, depth_size);
        history.taken = address(losses(), step.taken, sizeof(Stored_loss));
        history.found = address(found, 1U, 1U);
        history.risen = address(risen(), step.worn, sizeof(float));
        history.level = address(level, 1U, 1U);
        history.spanned = step.level != 0U ? stages.spans_[stages.inputs_[step.node].span - 1U] : 0.0F;
        std::ranges::for_each(std::array{filled(found), filled(level)} | std::views::join, [&](id<MTLBuffer> read) { forming.reached.push_back(read); });
        remember(forming, history);
        std::ranges::for_each(ground != after ? std::optional{ground} : std::nullopt,
            [&](id<MTLBuffer> before) { recorder.enqueue(Recorder::pass({.name = "material_copied"}, tile, {}, {{3U, before}, {4U, after}, {5U, step.worn != 0U ? reached() : nil}}, region())); });
        recorder.enqueue(forming);
        surround(step, surveyed(&Stage_surveys::output, step.node + 1U), nil, after);
    }

    auto sunk_in(const Forming_step& depths) const -> std::vector<float> {
        std::vector<float> sunk(depths.count);
        std::ranges::for_each(
            plan.steps | std::views::filter([](const Forming_step& step) static { return step.worn != 0U; }), [&](const Forming_step& step) { sunk[step.worn - 1U] = stages.sunk_[step.node]; });
        return sunk;
    }

    auto read_depths(const Forming_step& step) const -> void {
        auto reading = Recorder::pass({.name = "material_depths"}, tile, {}, {{3U, depths()}, {4U, worn()}, {5U, reached()}, {6U, losses()}}, region());
        bind(reading, 0U, filled(stages.readings_[count]).transform([&](id<MTLBuffer> found) { return Range{.buffer = found, .offset = step.first * sizeof(Material_reading)}; }));
        const auto sunk = sunk_in(step);
        reading.arguments.push_back({.slot = 1U, .value = bytes(static_cast<std::uint32_t>(step.count))});
        reading.arguments.push_back({.slot = 7U, .value = std::as_bytes(std::span{sunk}) | std::ranges::to<std::vector>()});
        recorder.enqueue(reading);
    }

    auto read_sample(id<MTLBuffer> into) const -> void {
        auto reading = Recorder::pass({.name = "material_sampled"}, tile, {}, {{4U, worn()}, {5U, reached()}, {6U, risen()}, {7U, into}}, region());
        reading.arguments.push_back({.slot = 1U, .value = bytes(static_cast<std::uint32_t>(plan.rows))});
        recorder.enqueue(reading);
    }

    auto run(const Forming_step& step) -> void {
        switch (step.work) {
        case Forming_work::start:
            return start(step);
        case Forming_work::loss:
            return lose(step);
        case Forming_work::stage:
            return form(step);
        case Forming_work::depths:
            return read_depths(step);
        }
    }
};

// --- [STORAGE]

auto Stages::open(std::shared_ptr<const Program> stated) -> void {
    program = std::move(stated);
    scratch_.clear();
    fresh_.clear();
    sampled_ = false;
    evaluations.open(program);
    const auto& library = *program->library;
    const auto& catalog = *library.catalog;
    const auto& [nodes, fields] = std::tie(program->surfaces.nodes, program->surfaces.fields);
    const auto texel = recorder.domain.texel();
    const auto repeats = [&](const Node& node) {
        auto earlier = node.before > 0U ? nodes[node.before - 1U] : Node{};
        earlier.before = node.before;
        return alike(earlier, node);
    };
    const auto input = [&](const auto& numbered) {
        const auto& [index, node] = numbered;
        const auto loss = library.loss_of(node.stage);
        const bool meets = loss != material_loss_none && node.stage != weathering_stage && !repeats(node);
        const auto span = span_of(*catalog.record(node.stage), node.made.record);
        const bool evens = span > 2.0F * texel;
        const auto place = static_cast<std::size_t>(std::ranges::find_if(spans_, [=](float known) { return std::is_eq(known <=> span); }) - spans_.begin());
        spans_.insert(spans_.end(), evens && place == spans_.size() ? 1U : 0U, span);
        Stage_inputs made{.before = node.before, .second = node.second, .loss = loss, .meets = meets, .span = evens ? place + 1U : 0U};
        std::ranges::for_each(evaluations.needed(static_cast<std::size_t>(index)), [&](std::size_t evaluation) {
            const auto& read = evaluations.plan.evaluations[evaluation];
            std::ranges::for_each(std::views::concat(std::views::single(read.before), read.surfaces),
                [&](std::uint32_t surface) { made.named.insert(made.named.end(), surface == node.before || std::ranges::contains(made.named, surface) ? 0U : 1U, surface); });
        });
        return made;
    };
    const auto evaluated = [&](const Field_evaluation& evaluation) {
        return std::ranges::fold_left(evaluation.results, Digest{}, [&](Digest held, std::uint32_t field) { return held.add(workload_of(catalog, fields[field - 1U], texel)); }).value();
    };
    spans_.clear();
    inputs_.assign_range(std::views::enumerate(nodes) | std::views::transform(input));
    losing_ = std::ranges::any_of(nodes, [&](const Node& node) { return library.remembers(node.stage); });
    plans_.assign_range(std::views::indices(nodes.size() + 1U) | std::views::transform([this](std::size_t surface) { return plan_formings(inputs_, surface); }));
    readings_.assign_range(plans_ | std::views::transform([this](const Forming_plan& plan)->id<MTLBuffer> _Nullable { return plan.readings.empty() ? nil : recorder.storing.copy(plan.readings); }));
    place_size_ = most(&Forming_plan::places) != 0U ? library.stride("material_placed", 7U) : 0U;
    workloads.assign_range(nodes | std::views::transform([&](const Node& node) { return workload_of(catalog, node, texel); }));
    field_workloads_.assign_range(evaluations.plan.evaluations | std::views::transform(evaluated));
    sunk_.resize(nodes.size());
    evaluations.resize(side);
}

auto Stages::resize(std::uint32_t across) -> void {
    side = across;
    scratch_.clear();
    kept_.clear();
    fresh_.clear();
    evaluations.resize(across);
}

auto Stages::most(std::size_t Forming_plan::* part) const -> std::size_t {
    return std::ranges::max(plans_ | std::views::transform([part](const Forming_plan& plan) { return plan.*part; }));
}

auto Stages::tile_bytes() const -> std::size_t {
    const auto& library = *program->library;
    const auto copies = recorder.domain.bounds.overlap > 0.0F ? 4U : 1U;
    const auto exposure = std::ranges::contains(program->surfaces.nodes, weathering_stage, &Node::stage) ? library.state_size : 0U;
    const auto history = most(&Forming_plan::rows) * depth_size + most(&Forming_plan::depths) * depth_size + most(&Forming_plan::losses) * sizeof(Stored_loss)
                         + most(&Forming_plan::places) * place_size_ + (losing_ ? 1U : 0U);
    const auto samples =
        std::ranges::fold_left(std::views::indices(evaluations.plan.evaluations.size()) | std::views::transform([this](std::size_t each) { return evaluations.texel_bytes(each); }), 0UZ, std::plus{});
    return std::max(copies * most(&Forming_plan::states) * library.state_size + exposure + history + samples, 1UZ);
}

auto Stages::scratch_buffer(const std::string& name, std::size_t size) -> id<MTLBuffer> {
    const auto found = scratch_.find(name);
    return found != scratch_.end() ? found->second : scratch_.emplace(name, recorder.storing.room<std::byte>(size)).first->second;
}

auto Stages::forget() -> void {
    kept_.clear();
    fresh_.clear();
    scratch_.clear();
    placement.reset();
    evaluations.forget();
    keeping = false;
}

// --- [KEPT_SURFACES]

auto Stages::keep(const Window& source, std::uint32_t reduction, double room) -> void {
    const std::array place{source.first.x, source.first.y, source.size.x, source.size.y, std::int64_t{reduction}};
    const auto& plan = plans_.back();
    const auto bytes_of = [&](const Surface_cut& cut) {
        const auto history = cut.begun.size() < plan.steps.size() ? plan.depths * depth_size + plan.losses * sizeof(Stored_loss) + plan.places * place_size_ : 0U;
        return static_cast<double>(plan.live_at(cut.begun.size()).size() * program->library->state_size + history) * source.texels();
    };
    const bool moved = std::exchange(kept_place_, place) != place;
    std::ranges::for_each(kept_ | std::views::filter([=](const Surface_cut&) { return moved; }), [](Surface_cut& cut) static { cut.tiles.clear(); });
    const bool finished = recorder.domain.bounds.overlap > 0.0F || (!kept_.empty() && kept_.back().begun.size() == plan.steps.size());
    kept_.insert(kept_.end(), finished ? 0U : 1U, Surface_cut{.begun = plan.steps});
    auto stated = std::ranges::fold_left(kept_, std::pair{std::vector<Surface_cut>{}, 0.0}, [&](std::pair<std::vector<Surface_cut>, double> held, const Surface_cut& cut) {
        const auto size = bytes_of(cut);
        const bool fits = held.second + size <= room;
        held.first.insert(held.first.end(), fits ? 1U : 0U, cut);
        held.second += fits ? size : 0.0;
        return held;
    });
    kept_ = std::move(stated.first);
}

auto Stages::keep_before(std::size_t unchanged) -> void {
    const auto& plan = plans_.back();
    const auto at = plan.before(unchanged);
    std::erase_if(kept_, [&](const Surface_cut& cut) { return cut.begun.size() > at || !std::ranges::equal(cut.begun, plan.steps | std::views::take(cut.begun.size())); });
    const bool fresh = at < plan.steps.size() && (kept_.empty() || kept_.back().begun.size() < at);
    kept_.insert(kept_.end(), fresh ? 1U : 0U, Surface_cut{.begun = plan.steps | std::views::take(at) | std::ranges::to<std::vector>()});
    inherit(sunk_, unchanged);
}

auto Stages::inherit(std::vector<float> depths, std::size_t unchanged) -> void {
    const bool lost = !plans_.back().shows_once() && std::ranges::any_of(depths, [](float depth) static { return depth > 0.0F; });
    std::ranges::for_each(kept_ | std::views::filter([=](const Surface_cut&) { return lost; }), [](Surface_cut& cut) static { cut.tiles.clear(); });
    std::ranges::fill(sunk_, 0.0F);
    std::ranges::copy(depths | std::views::take(lost ? 0U : std::min({unchanged, depths.size(), sunk_.size()})), sunk_.begin());
    sampled_ = sampled_ || std::ranges::any_of(kept_, [](const Surface_cut& cut) static { return !cut.tiles.empty(); });
}

auto Stages::follow(const Stages& first, std::size_t unchanged) -> void {
    const auto& plan = plans_.back();
    const auto shared = [&](const Surface_cut& cut) {
        return side == first.side && cut.begun.size() <= plan.before(unchanged) && std::ranges::equal(cut.begun, plan.steps | std::views::take(cut.begun.size()));
    };
    kept_.assign_range(first.kept_ | std::views::filter(shared));
    kept_place_ = first.kept_place_;
    inherit(first.sunk_, unchanged);
}

// --- [EVEN_DEPTHS]

auto Stages::samples() const -> bool {
    constexpr auto worth = 16.0;
    return !sampled_ && !points && plans_.back().shows_once() && recorder.domain.all().texels() >= worth * Window{.size = sample_size}.texels();
}

auto Stages::sample() -> void {
    const auto& plan = plans_.back();
    const auto& extent = recorder.domain.extent;
    const auto across = static_cast<std::uint32_t>(std::min({sample_size.x, std::int64_t{side}, extent.x, extent.y}));
    const Tile middle{.first = {.x = (static_cast<std::uint32_t>(extent.x) - across) / 2U, .y = (static_cast<std::uint32_t>(extent.y) - across) / 2U}, .width = across, .height = across};
    std::ranges::fill(sunk_, 0.0F);
    const id<MTLBuffer> found = recorder.storing.copy(std::vector(plan.rows, Sampled_depth{.least = std::numeric_limits<float>::infinity()}));
    depths_ = found;
    form(middle, {}, plans_.size() - 1U);
    Tile_run{.stages = *this, .tile = middle, .continued = {}, .count = plans_.size() - 1U}.read_sample(found);
}

auto Stages::learn() -> void {
    const auto& plan = plans_.back();
    const auto shown = plan.steps | std::views::filter([](const Forming_step& step) static { return step.worn != 0U; }) | std::ranges::to<std::vector>();
    const std::span found{static_cast<const Sampled_depth*>(depths_.contents), plan.rows};
    const auto strays = [&](const Forming_step& step) {
        const auto& own = found[step.worn - 1U];
        const auto differs = [&](const Forming_step& other) { return other.node == step.node && std::is_neq(found[other.worn - 1U].least <=> own.least); };
        return own.least > 0.0F && (own.risen > own.least / static_cast<float>(material_evenness) || std::ranges::any_of(shown, differs));
    };
    const bool even = std::ranges::none_of(shown, strays);
    std::ranges::for_each(shown | std::views::take(even ? shown.size() : 0U), [&](const Forming_step& step) { sunk_[step.node] = found[step.worn - 1U].least; });
    scratch_.erase("risen");
    depths_ = nil;
    sampled_ = true;
}

auto Stages::finish_keeping() -> void {
    const auto whole = plans_.back().steps.size();
    const auto latest = std::ranges::find_last_if(kept_, [=](const Surface_cut& cut) { return cut.begun.size() < whole; });
    const auto held = latest.empty() ? whole : latest.front().begun.size();
    std::erase_if(kept_, [=](const Surface_cut& cut) { return cut.begun.size() < held; });
    settle();
}

auto Stages::revert() -> void {
    std::ranges::for_each(std::exchange(fresh_, {}), [this](const auto& entry) {
        const auto& [at, key] = entry;
        std::ranges::for_each(kept_ | std::views::filter([&](const Surface_cut& cut) { return cut.begun.size() == at; }), [&](Surface_cut& cut) { cut.tiles.erase(key); });
    });
}

// --- [FORMING]

auto Stages::region_within(const Tile& tile, metal_grid_origin continued, const Relief_survey& survey) const -> Material_region {
    const auto& domain = recorder.domain;
    auto settings = domain.region(tile, side, continued);
    const auto place = [&](int axis, std::uint32_t first) { return survey.mapped.spans(axis, domain.extent) ? first : static_cast<std::uint32_t>(tile.lattice[axis] - survey.mapped.first[axis]); };
    settings.mapped = {.x = place(0, tile.first.x), .y = place(1, tile.first.y)};
    settings.measured = domain.over(survey.mapped);
    return settings;
}

auto Stages::evaluating(const Forming_step& step, std::size_t evaluation) const -> Dispatch {
    const auto workload = field_workloads_[evaluation];
    return {.kernel = stage_kernel("material_fields", false, losing_), .workload = step.worn != 0U ? ~workload : workload};
}

auto Stages::forming(const Forming_step& step) const -> Dispatch {
    const auto stage = [&] {
        const auto& name = program->surfaces.nodes[step.node].stage;
        const auto workload = workloads[step.node];
        return Dispatch{
            .kernel = stage_kernel(step.work == Forming_work::loss ? lost_kernel(name) : name, !evaluations.plan.stages[step.node].controls.empty(), losing_, program->absent[step.node]),
            .workload = step.worn != 0U ? ~workload : workload
        };
    };
    return step.work == Forming_work::start ? Dispatch{.kernel = {.name = "material_placed"}} : step.work == Forming_work::depths ? Dispatch{.kernel = {.name = "material_depths"}} : stage();
}

auto Stages::dispatches_of(const Forming_plan& plan, const Forming_step& step) const -> std::vector<Dispatch> {
    const bool forms = step.work == Forming_work::loss || (step.work == Forming_work::stage && (step.taken == 0U || step.worn != 0U));
    auto made = (forms ? evaluations.needed(step.node) : std::vector<std::size_t>{})
                | std::views::transform([&](std::size_t evaluation) { return evaluating(step, evaluation); })
                | std::ranges::to<std::vector>();
    made.insert(made.end(), plan.copies(step) ? 1U : 0U, Dispatch{.kernel = {.name = "material_copied"}});
    made.push_back(forming(step));
    return made;
}

auto Stages::form(const Tile& tile, metal_grid_origin continued, std::size_t count) -> id<MTLBuffer> {
    const auto& plan = plans_[count];
    const std::array key{tile.first.x, tile.first.y, tile.width, tile.height, continued.x, continued.y};
    const bool finishes = keeping && count + 1U == plans_.size();
    const auto texels = std::size_t{side} * tile.height;
    const std::array history{plan.depths * depth_size * tile_texels(), plan.losses * sizeof(Stored_loss) * tile_texels(), plan.places * place_size_ * tile_texels()};
    const auto resumes = [&](const Surface_cut& cut) {
        const auto found = cut.tiles.find(key);
        const auto fits = [&](const Kept_tile& kept) {
            return std::ranges::all_of(plan.live_at(cut.begun.size()), [&](std::size_t value) { return kept.states.contains(value); })
                   && (cut.begun.size() == plan.steps.size() || std::ranges::equal(std::array{kept.depths.length, kept.losses.length, kept.places.length}, history, std::greater_equal{}));
        };
        return finishes && found != cut.tiles.end() && fits(found->second);
    };
    const auto resumed = std::ranges::find_last_if(kept_, resumes);
    const auto begun = resumed.empty() ? 0UZ : resumed.front().begun.size();
    Tile_run run{.stages = *this, .tile = tile, .continued = continued, .count = count, .held = resumed.empty() ? Kept_tile{} : resumed.front().tiles.at(key)};
    auto taking = kept_ | std::views::filter([&](const Surface_cut& cut) { return finishes && cut.begun.size() > begun; });
    const auto owned = [&](id<MTLBuffer> _Nullable held, std::size_t size) { return held == nil && size > 0U ? recorder.storing.room<std::byte>(size) : held; };
    std::ranges::for_each(taking, [&](const Surface_cut& cut) {
        std::ranges::for_each(plan.live_at(cut.begun.size()), [&](std::size_t value) {
            const auto [kept, fresh] = run.held.states.try_emplace(value, nil);
            kept->second = fresh ? recorder.storing.room<std::byte>(program->library->state_size * texels) : kept->second;
        });
        const bool ends = cut.begun.size() == plan.steps.size();
        run.held.depths = owned(run.held.depths, ends ? 0U : history[0]);
        run.held.losses = owned(run.held.losses, ends ? 0U : history[1]);
        run.held.places = owned(run.held.places, ends ? 0U : history[2]);
    });
    std::ranges::for_each(plan.steps | std::views::drop(begun), [&](const Forming_step& step) { run.run(step); });
    std::ranges::for_each(taking, [&](Surface_cut& cut) {
        const auto at = cut.begun.size();
        const bool ends = at == plan.steps.size();
        auto states = plan.live_at(at) | std::views::transform([&](std::size_t value) { return std::pair{value, run.held.states.at(value)}; });
        cut.tiles[key] = {
            .states = states | std::ranges::to<std::map<std::size_t, id<MTLBuffer>>>(),
            .depths = ends ? nil : run.held.depths,
            .losses = ends ? nil : run.held.losses,
            .places = ends ? nil : run.held.places
        };
        fresh_.emplace_back(at, key);
    });
    return run.state(plan.end);
}

}
