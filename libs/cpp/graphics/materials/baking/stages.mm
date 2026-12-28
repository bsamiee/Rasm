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
#include "graphics/materials/loss.h"
#include "graphics/materials/sampling/pages.h"
#include "graphics/scheduling/plan.hpp"

using graphics::scheduling::bytes;
using graphics::scheduling::Digest;
using graphics::scheduling::filled;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;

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
        return std::ranges::fold_left(data::outcomes::borrowed(response.knots.first, response.knots.count), add(held, response.knots.count), [&](Digest sum, const field_knot& knot) {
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
                return entries(add(sum, list.count), data::outcomes::borrowed(static_cast<const std::byte*>(first), list.count * part->size), list.count);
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

}

// --- [TILES]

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
            const auto copy = continued.x + 2U * continued.y;
            return stages.scratch_buffer("state " + std::to_string(copy) + ' ' + std::to_string(plan.slots[value]), library.state_size * stages.tile_texels() / (copy != 0U ? stages.parts : 1U));
        };
        return kept != held.states.end() ? kept->second : shared();
    }

    auto known(std::size_t value) const -> id<MTLBuffer> _Nullable { return value != 0U ? state(value) : nil; }

    auto depths() const -> id<MTLBuffer> _Nullable { return held.depths != nil ? held.depths : scratch("depths", stages.most(&Forming_plan::depths), depth_size); }

    auto places() const -> id<MTLBuffer> _Nullable { return held.places != nil ? held.places : scratch("places", stages.most(&Forming_plan::places), stages.place_size_); }

    auto losses() const -> id<MTLBuffer> _Nullable { return held.losses != nil ? held.losses : scratch("losses", stages.most(&Forming_plan::losses), sizeof(Stored_loss)); }

    auto worn() const -> id<MTLBuffer> _Nullable { return scratch("worn", stages.most(&Forming_plan::rows), depth_size); }

    auto reached() const -> id<MTLBuffer> _Nullable { return scratch("reached", stages.most(&Forming_plan::rows) != 0U ? 1U : 0U, sizeof(float)); }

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

    auto standing(const Forming_step& step, Material_region settings) const -> Material_region {
        settings.moved = stages.points || ((step.place != 0U || step.spanned > 0.0F) && recorder.domain.bounds.positions == nullptr) ? 1U : 0U;
        settings.spanned = step.spanned;
        return settings;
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

    auto sunk(const Forming_step& step) const -> float { return step.worn == 0U && plan.shown != 0U ? stages.sunk_[step.node] : 0.0F; }

    auto below(const Forming_step& step) const -> Material_history {
        return {
            .kept = 0U,
            .top = 0U,
            .base = 0U,
            .worn = address(worn(), step.worn, depth_size),
            .taken = 0U,
            .found = 0U,
            .reached = address(reached(), step.worn != 0U ? 1U : 0U, sizeof(float)),
            .risen = 0U,
            .level = 0U,
            .second_level = 0U,
            .sunk = sunk(step),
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
            auto settings = standing(step, stages.region_within(tile, continued, found));
            settings.finest = maps.finest;
            settings.lane = maps.lane;
            recorder.enqueue(stages.supplied(stages.at_points(Recorder::pass({.name = "material_surrounded"},
                tile,
                {maps.sky, maps.ground, maps.runoff, maps.regions, maps.heights, maps.washed, maps.soil, maps.unworn},
                {{3U, before}, {4U, after}, {5U, step.worn != 0U ? reached() : nil}},
                settings))));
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
        std::vector wanted{value(stated.before), follows ? step.worn : 0U, follows ? step.mark : 0U, follows && (sunk(step) > 0.0F || exposes(step)) ? step.node + 1U : 0U};
        wanted.append_range(stated.surfaces | std::views::transform(value));
        const auto run = [&](std::size_t) {
            const auto survey = stages.surveys.behind(evaluation);
            auto settings = standing(step, survey ? stages.region_within(tile, continued, *survey) : region());
            settings.windowed = survey ? 1U : 0U;
            evaluations.supply(evaluation, stages.surveys.maps_of(evaluation));
            const auto [kernel, workload] = stages.evaluating(step, evaluation);
            auto pass = evaluations.evaluating(kernel, tile, settings, evaluation, [&](std::size_t surface) { return surface == before && step.found == 0U ? ground : state(value(surface)); });
            pass.workload = workload;
            remember(pass, follows ? below(step) : Material_history{});
            pass = stages.at_points(std::move(pass));
            recorder.enqueue(stated.measured.empty() ? pass : stages.supplied(pass));
        };
        std::ranges::for_each(std::exchange(evaluated[evaluation], wanted) != wanted ? std::optional{evaluation} : std::nullopt, run);
    }

    // --- [STEPS]

    auto copy(id<MTLBuffer> _Nullable before, id<MTLBuffer> after, id<MTLBuffer> _Nullable within) const -> void {
        std::ranges::for_each(filled(before != after ? before : nil),
            [&](id<MTLBuffer> found) { recorder.enqueue(Recorder::pass({.name = "material_copied"}, tile, {}, {{3U, found}, {4U, after}, {5U, within}}, region())); });
    }

    auto called(const Forming_step& step, id<MTLBuffer> ground, const std::map<std::size_t, id<MTLBuffer> _Nullable>& buffers) -> Pass {
        std::ranges::for_each(stages.evaluations.needed(step.node), [&](std::size_t evaluation) { evaluate(step, ground, evaluation); });
        const auto [kernel, workload] = stages.forming(step);
        auto pass = Recorder::pass(kernel, tile, {}, buffers, region());
        stages.evaluations.bind(pass, step.node);
        pass.workload = workload;
        return pass;
    }

    auto start(const Forming_step& step) const -> void {
        const auto& bounds = recorder.domain.bounds;
        const auto maps = stages.placement.value_or(Placement_maps{});
        auto settings = standing(step, region());
        settings.finest = stages.surveys.finest();
        auto placing = stages.supplied(stages.at_points(Recorder::pass({.name = "material_placed"},
            tile,
            {borrowed(bounds.positions), borrowed(bounds.charts), maps.distances, maps.units},
            {{3U, maps.stock}, {4U, state(step.after)}, {5U, maps.rows}, {6U, maps.outlines}},
            settings)));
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
        const std::array read{known(step.found), known(step.level), known(step.second_level)};
        auto forming = called(step, ground, {{4U, after}, {5U, known(step.second)}});
        auto history = below(step);
        history.kept = address(depths(), step.kept, depth_size);
        history.top = address(depths(), step.top, depth_size);
        history.base = address(depths(), step.base, depth_size);
        history.taken = address(losses(), step.taken, sizeof(Stored_loss));
        history.found = address(read[0], 1U, 1U);
        history.risen = address(risen(), step.worn, sizeof(float));
        history.level = address(read[1], 1U, 1U);
        history.second_level = address(read[2], 1U, 1U);
        history.spanned = step.level != 0U ? stages.inputs_[step.node].spanned : 0.0F;
        forming.reached.append_range(read | std::views::transform([](id<MTLBuffer> _Nullable held) static { return filled(held); }) | std::views::join);
        remember(forming, history);
        copy(ground, after, step.worn != 0U ? reached() : nil);
        recorder.enqueue(forming);
        std::ranges::for_each(stages.restates(step) ? std::optional{after} : std::nullopt, [&](id<MTLBuffer> formed) {
            auto finishing = stages.supplied(Recorder::pass(stage_kernel("material_finished", false, stages.losing_), tile, {}, {{4U, formed}}, standing(step, region())));
            Material_history kept{};
            kept.kept = history.kept;
            remember(finishing, kept);
            recorder.enqueue(finishing);
        });
        surround(step, surveyed(&Stage_surveys::output, step.node + 1U), nil, after);
    }

    auto read_depths(const Forming_step& step) const -> void {
        auto reading = Recorder::pass({.name = "material_depths"}, tile, {}, {{3U, depths()}, {4U, worn()}, {5U, reached()}, {6U, losses()}}, region());
        bind(reading, 0U, filled(stages.readings_[count]).transform([&](id<MTLBuffer> found) { return Range{.buffer = found, .offset = step.first * sizeof(Material_reading)}; }));
        reading.arguments.push_back({.slot = 1U, .value = bytes(static_cast<std::uint32_t>(step.count))});
        reading.arguments.push_back({.slot = 7U, .value = std::as_bytes(std::span{stages.sunk_}) | std::ranges::to<std::vector>()});
        reading.arguments.push_back({.slot = 8U, .value = bytes(static_cast<std::uint32_t>(step.mark))});
        recorder.enqueue(reading);
    }

    auto merge(const Forming_step& step) const -> void {
        const id<MTLBuffer> after = state(step.after);
        copy(known(step.replaced), after, nil);
        auto merging = Recorder::pass({.name = "material_merged"}, tile, {}, {{3U, state(step.before)}, {4U, after}, {5U, reached()}}, region());
        bind(merging, 6U, range(depths(), step.kept, depth_size));
        recorder.enqueue(merging);
    }

    auto read_sample(id<MTLBuffer> into) const -> void {
        auto reading = Recorder::pass({.name = "material_sampled"}, tile, {}, {{4U, worn()}, {6U, risen()}, {7U, into}}, region());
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
        case Forming_work::merge:
            return merge(step);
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
    const auto texel = recorder.domain.bounds.placement.texel;
    const auto repeats = [&](const Node& node) {
        auto earlier = node.before > 0U ? nodes[node.before - 1U] : Node{};
        earlier.before = node.before;
        return alike(earlier, node);
    };
    const auto input = [&](const auto& numbered) {
        const auto& [index, node] = numbered;
        const auto loss = library.loss_of(node.stage);
        const bool meets = loss == material_loss_none || (node.stage != weathering_stage && !repeats(node));
        const auto spanned = library.spanned_by(node);
        Stage_inputs made{.before = node.before, .second = node.second, .loss = loss, .meets = meets, .spanned = spanned > 2.0F * texel ? spanned : 0.0F};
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
    inputs_.assign_range(std::views::enumerate(nodes) | std::views::transform(input));
    losing_ = std::ranges::any_of(nodes, [&](const Node& node) { return library.remembers(node); });
    plans_.assign_range(std::views::indices(nodes.size() + 1U) | std::views::transform([this](std::size_t surface) { return plan_formings(inputs_, surface); }));
    readings_.assign_range(plans_ | std::views::transform([this](const Forming_plan& plan)->id<MTLBuffer> _Nullable { return plan.readings.empty() ? nil : recorder.storing.copy(plan.readings); }));
    place_size_ = most(&Forming_plan::places) != 0U ? library.stride("material_placed", 7U) : 0U;
    workloads.assign_range(nodes | std::views::transform([&](const Node& node) { return workload_of(catalog, node, texel); }));
    field_workloads_.assign_range(evaluations.plan.evaluations | std::views::transform(evaluated));
    sunk_.resize(nodes.size());
    evaluations.resize(side);
}

auto Stages::at_points(Pass pass) const -> Pass {
    std::ranges::for_each(points, [&](const Stage_points& listed) {
        pass.kernel.constants.push_back({.index = material_points_constant, .value = 1U, .type = scheduling_constant_type_bool});
        pass.arguments.append_range(listed.arguments);
    });
    return pass;
}

auto Stages::supplied(Pass pass) const -> Pass { return environment.supply(std::move(pass), placement.value_or(Placement_maps{}).relief); }

auto Stages::restates(const Forming_step& step) const -> bool { return step.work == Forming_work::stage && step.node + 1U == program->surfaces.formed && environment.restates(); }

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
    const auto states = most(&Forming_plan::states) * library.state_size;
    const auto copies = recorder.domain.bounds.overlap > 0.0F ? 3U * states / parts : 0U;
    const auto exposure = std::ranges::contains(program->surfaces.nodes, weathering_stage, &Node::stage) ? library.state_size : 0U;
    const auto history = (most(&Forming_plan::rows) + most(&Forming_plan::depths)) * depth_size + most(&Forming_plan::losses) * sizeof(Stored_loss) + most(&Forming_plan::places) * place_size_
                         + (losing_ ? sizeof(float) : 0U);
    const auto samples =
        std::ranges::fold_left(std::views::indices(evaluations.plan.evaluations.size()) | std::views::transform([this](std::size_t each) { return evaluations.texel_bytes(each); }), 0UZ, std::plus{});
    return std::max(states + copies + exposure + history + samples, 1UZ);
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

auto Stages::holds(const Kept_tile& kept, std::size_t begun) const -> bool {
    const auto& plan = plans_.back();
    const std::array history{plan.depths * depth_size, plan.losses * sizeof(Stored_loss), plan.places * place_size_};
    const std::array lengths{kept.depths.length, kept.losses.length, kept.places.length};
    return std::ranges::all_of(plan.live_at(begun), [&](std::size_t value) { return kept.states.contains(value); })
           && (begun == plan.steps.size() || std::ranges::equal(lengths, history, [this](std::size_t length, std::size_t size) { return length >= size * tile_texels(); }));
}

auto Stages::shorten(std::size_t unchanged) -> void {
    const auto& plan = plans_.back();
    const auto at = plan.before(unchanged);
    const auto shared = [&](const Surface_cut& cut) { return std::min(at, static_cast<std::size_t>(std::ranges::mismatch(cut.begun, plan.steps).in1 - cut.begun.begin())); };
    std::erase_if(kept_, [&](const Surface_cut& cut) {
        const auto left = shared(cut);
        return left == 0U || (left < cut.begun.size() && std::ranges::none_of(cut.tiles | std::views::values, [&](const Kept_tile& kept) { return holds(kept, left); }));
    });
    std::ranges::for_each(kept_, [&](Surface_cut& cut) { cut.begun.resize(shared(cut)); });
    const auto twice = std::ranges::unique(kept_, {}, [](const Surface_cut& cut) static { return cut.begun.size(); });
    kept_.erase(twice.begin(), twice.end());
}

auto Stages::sheltered(std::size_t surface) const -> bool {
    const auto wears = [this](std::size_t node) {
        const auto definition = program->library->catalog->record(program->surfaces.nodes[node].stage);
        return !definition || definition->role == material_role_wear;
    };
    return surveys.measured_before(surface) || std::ranges::any_of(plans_[surface].nodes(), wears);
}

auto Stages::keep_before(std::size_t unchanged) -> void {
    const auto& plan = plans_.back();
    const auto at = plan.before(unchanged);
    shorten(unchanged);
    const bool fresh = at < plan.steps.size() && (kept_.empty() || kept_.back().begun.size() < at);
    kept_.insert(kept_.end(), fresh ? 1U : 0U, Surface_cut{.begun = plan.steps | std::views::take(at) | std::ranges::to<std::vector>()});
    inherit(sunk_, unchanged);
}

auto Stages::inherit(std::vector<float> depths, std::size_t unchanged) -> void {
    const bool lost = plans_.back().shown == 0U && std::ranges::any_of(depths, [](float depth) static { return depth > 0.0F; });
    std::ranges::for_each(kept_ | std::views::filter([=](const Surface_cut&) { return lost; }), [](Surface_cut& cut) static { cut.tiles.clear(); });
    std::ranges::fill(sunk_, 0.0F);
    std::ranges::copy(depths | std::views::take(lost ? 0U : std::min({unchanged, depths.size(), sunk_.size()})), sunk_.begin());
    sampled_ = sampled_ || std::ranges::any_of(kept_, [](const Surface_cut& cut) static { return !cut.tiles.empty(); });
}

auto Stages::follow(const Stages& first, std::size_t unchanged) -> void {
    kept_ = side == first.side ? first.kept_ : std::vector<Surface_cut>{};
    kept_place_ = first.kept_place_;
    shorten(unchanged);
    inherit(first.sunk_, unchanged);
}

// --- [EVEN_DEPTHS]

auto Stages::samples() const -> bool {
    constexpr auto worth = 16.0;
    return !sampled_ && !points && plans_.back().shown != 0U && recorder.domain.all().texels() >= worth * Window{.size = sample_size}.texels();
}

auto Stages::sample() -> void {
    const auto shown = plans_.back().shown;
    const auto& extent = recorder.domain.extent;
    const auto across = static_cast<std::uint32_t>(std::min({sample_size.x, std::int64_t{side}, extent.x, extent.y}));
    const Tile middle{.first = {.x = (static_cast<std::uint32_t>(extent.x) - across) / 2U, .y = (static_cast<std::uint32_t>(extent.y) - across) / 2U}, .width = across, .height = across};
    std::ranges::fill(sunk_, 0.0F);
    const id<MTLBuffer> found = recorder.storing.copy(std::vector(plans_[shown].rows, Sampled_depth{.least = std::numeric_limits<float>::infinity()}));
    depths_ = found;
    form(middle, {}, shown);
    Tile_run{.stages = *this, .tile = middle, .continued = {}, .count = shown}.read_sample(found);
}

auto Stages::learn() -> void {
    const auto& readings = plans_[plans_.back().shown].readings;
    const auto found = std::views::zip(readings, std::span{static_cast<const Sampled_depth*>(depths_.contents), readings.size()});
    const auto strays = [&](const auto& row) {
        const auto& [surface, own] = row;
        const auto differs = [&](const auto& other) { return std::get<0>(other).node == surface.node && std::is_neq(std::get<1>(other).least <=> own.least); };
        return own.least > 0.0F && (own.risen > own.least / static_cast<float>(material_evenness) || std::ranges::any_of(found, differs));
    };
    const bool even = std::ranges::none_of(found, strays);
    std::ranges::for_each(found | std::views::take(even ? readings.size() : 0U), [this](const auto& row) { sunk_[std::get<0>(row).node] = std::get<1>(row).least; });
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
    return step.work == Forming_work::start    ? Dispatch{.kernel = environment.supply(scheduling::Kernel{.name = "material_placed"})}
           : step.work == Forming_work::depths ? Dispatch{.kernel = {.name = "material_depths"}}
           : step.work == Forming_work::merge  ? Dispatch{.kernel = {.name = "material_merged"}}
                                               : stage();
}

auto Stages::dispatches_of(const Forming_plan& plan, const Forming_step& step) const -> std::vector<Dispatch> {
    const bool forms = step.work == Forming_work::loss || (step.work == Forming_work::stage && (step.taken == 0U || step.worn != 0U));
    auto made = (forms ? evaluations.needed(step.node) : std::vector<std::size_t>{}) | std::views::transform([&](std::size_t evaluation) {
        auto own = evaluating(step, evaluation);
        own.kernel = evaluations.plan.evaluations[evaluation].measured.empty() ? own.kernel : environment.supply(own.kernel);
        return own;
    }) | std::ranges::to<std::vector>();
    made.insert(made.end(), plan.copies(step), Dispatch{.kernel = {.name = "material_copied"}});
    made.push_back(forming(step));
    made.insert(made.end(), restates(step) ? 1U : 0U, Dispatch{.kernel = environment.supply(stage_kernel("material_finished", false, losing_))});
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
        return finishes && found != cut.tiles.end() && holds(found->second, cut.begun.size());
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
